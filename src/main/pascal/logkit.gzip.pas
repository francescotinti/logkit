(* The files put aside, compressed: gzip written with the Deflate of the Blaise library
   (Compression.Gzip), nothing of the system. A file is read and compressed a piece at a
   time, each piece a member of the gzip file: memory stays the same however large the file,
   and gzip, zcat and zgrep read the members as one text. *)
unit logkit.gzip;

interface

uses
  SysUtils, StrUtils, Classes, Generics.Collections, Streams, IO.Files, Compression.Gzip, logkit.lock;

const
  { how much of a file is compressed at a time }
  LogGzipPiece = 1048576;

{ Source compressed into Target, which keeps the time of last change of Source. Target is
  written under Target + '.tmp' and takes its name when it is whole. Source is left where it
  is. An exception if either file cannot be read or written. }
procedure LogGzipFile(const Source, Target: string);

type
  TLogCompressor = class;

  TLogCompressorThread = class(TThread)
  public
    Owner: TLogCompressor;
    procedure Execute; override;
  end;

  { Compresses files one after the other in a thread of its own, which lives while there is
    something to do: Add(Path) and Path becomes Path + '.gz'. A file that is gone when its turn
    comes is skipped; one that cannot be compressed stays as it is and is counted. }
  TLogCompressor = class
  private
    FLock: TLogLock;
    FIdle: TLogCondition;
    FPending: TList<String>;
    FCurrent: string;
    FWorker: TLogCompressorThread;
    FRunning: Boolean;
    FDone, FFailures: Int;
    procedure Work;
  public
    constructor Create;
    { Nothing happens if Path is already waiting or being compressed. }
    procedure Add(const Path: string);
    { Returns when nothing is waiting and nothing is being compressed. }
    procedure Wait;
    function Done: Int;
    function Failures: Int;
  end;

implementation

function c_unlink(Path: Pointer): Int32; external name 'unlink';

procedure LogGzipFile(const Source, Target: string);
var
  Input: TFileInputStream;
  Output: TFileOutputStream;
  Buffer: array[0..65535] of Byte;
  Builder: TStringBuilder;
  Count, Index: Int;
  Zipped: string;
  Written: Boolean;
begin
  Input := TFileInputStream.Create(Source);
  try
    Output := TFileOutputStream.Create(Target + '.tmp');
    try
      Builder := TStringBuilder.Create();
      Written := False;
      repeat
        Count := Input.Read(@Buffer[0], 65536);
        for Index := 0 to Count - 1 do
          Builder.AppendByte(Buffer[Index]);
        { a piece is full, or the file is over: an empty file is one empty member }
        if (Builder.Length >= LogGzipPiece) or ((Count <= 0) and ((Builder.Length > 0) or not Written)) then
        begin
          Zipped := GzipCompress(Builder.ToString());
          Output.Write(Pointer(Zipped), Length(Zipped));
          Builder := TStringBuilder.Create();
          Written := True;
        end;
      until Count <= 0;
    finally
      Output.Close();
    end;
  finally
    Input.Close();
  end;
  SetModifiedMillis(Target + '.tmp', GetModifiedMillis(Source));
  MovePath(Target + '.tmp', Target, True);
end;

procedure TLogCompressorThread.Execute;
begin
  Owner.Work();
  Owner := nil;
end;

constructor TLogCompressor.Create;
begin
  inherited Create();
  FLock := TLogLock.Create();
  FIdle := TLogCondition.Create(FLock);
  FPending := TList<String>.Create();
  FCurrent := '';
  FWorker := nil;
  FRunning := False;
  FDone := 0;
  FFailures := 0;
end;

procedure TLogCompressor.Add(const Path: string);
var
  Index: Int;
  Finished: TLogCompressorThread;
begin
  Finished := nil;
  FLock.Lock();
  try
    if Path = FCurrent then
      Exit;
    for Index := 0 to FPending.Count - 1 do
      if FPending[Index] = Path then
        Exit;
    FPending.Add(Path);
    if FRunning then
      Exit;
    Finished := FWorker;
    FRunning := True;
  finally
    FLock.Unlock();
  end;
  { the thread of the time before has ended: taken back before another starts }
  if Finished <> nil then
    Finished.WaitFor();
  FLock.Lock();
  try
    FWorker := TLogCompressorThread.Create(True);
    FWorker.Owner := Self;
    FWorker.Start();
  finally
    FLock.Unlock();
  end;
end;

procedure TLogCompressor.Work;
var
  Path: string;
  Good: Boolean;
begin
  while True do
  begin
    FLock.Lock();
    try
      FCurrent := '';
      if FPending.Count = 0 then
      begin
        FRunning := False;
        FIdle.Broadcast();
        Exit;
      end;
      Path := FPending[0];
      FPending.Delete(0);
      FCurrent := Path;
    finally
      FLock.Unlock();
    end;
    if GetFileKind(Path) <> fkFile then
      Continue;
    Good := True;
    try
      LogGzipFile(Path, Path + '.gz');
    except
      on Problem: Exception do
        Good := False;
    end;
    if Good and (GetFileKind(Path) <> fkFile) then
      { deleted meanwhile, as one file too many: its copy goes too }
      c_unlink(Pointer(Path + '.gz'))
    else if Good then
      c_unlink(Pointer(Path))
    else
      c_unlink(Pointer(Path + '.gz.tmp'));
    FLock.Lock();
    try
      if Good then
        FDone := FDone + 1
      else
        FFailures := FFailures + 1;
    finally
      FLock.Unlock();
    end;
  end;
end;

procedure TLogCompressor.Wait;
begin
  FLock.Lock();
  try
    while FRunning do
      FIdle.Wait();
  finally
    FLock.Unlock();
  end;
end;

function TLogCompressor.Done: Int;
begin
  FLock.Lock();
  try
    Result := FDone;
  finally
    FLock.Unlock();
  end;
end;

function TLogCompressor.Failures: Int;
begin
  FLock.Lock();
  try
    Result := FFailures;
  finally
    FLock.Unlock();
  end;
end;

end.
