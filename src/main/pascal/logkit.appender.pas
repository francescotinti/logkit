{ Appenders: where the text of an event goes.

  Each appender has a lock of its own: the text of an event is composed by the thread that
  logs, outside it, and only the write happens inside, so lines from several threads never
  mix and threads that log to different appenders do not wait for each other. }
unit logkit.appender;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, IO.Files, logkit.lock, logkit.event, logkit.layout, logkit.gzip;

type
  { A log file that cannot be opened. }
  ELogFile = class(Exception)
  public
    FileName: string;
    constructor CreateFor(const AFileName: string);
  end;

  TLogAppender = class
  private
    FName: string;
    FLayout: TLogLayout;
  protected
    FWritten, FFailures: Int64;
    { Each appender has its lock: the text of an event is composed outside it, by the thread
      that logs; only writing it (and rolling, reopening, closing) happens inside. What the
      methods below do is always done with the lock held. }
    FLock: TLogLock;
    { Writes the text of one event; false if it could not. The base class writes nowhere. }
    function Write(const Text: string): Boolean; virtual;
    { Called before Write, with the event and its text: for an appender that must do something
      first (roll a file). }
    procedure Prepare(Event: TLogEvent; const Text: string); virtual;
    procedure DoReopen; virtual;
    procedure DoClose; virtual;
  public
    { Events under this level are not written by this appender (llTrace: all of them). }
    Threshold: TLogLevel;
    constructor Create(const AName: string; ALayout: TLogLayout);
    procedure Append(Event: TLogEvent); virtual;
    { For an appender on a file that another program rotates (logrotate): closes and opens
      again. Nothing to do for the others. }
    procedure Reopen;
    procedure Close;
    { For an appender that keeps something to do later (events waiting to leave together):
      called now and then, once a second is enough, by the thread of the TAsyncAppender it is
      behind, or by the program. Nothing to do for the others. }
    procedure Idle(Moment: TInstant); virtual;
    property Name: string read FName;
    property Layout: TLogLayout read FLayout;
    { How many events were written, and how many could not be. }
    property Written: Int64 read FWritten;
    property Failures: Int64 read FFailures;
  end;

  { Standard error (the default) or standard output. }
  TConsoleAppender = class(TLogAppender)
  private
    FToStdOut: Boolean;
  protected
    function Write(const Text: string): Boolean; override;
  public
    constructor Create(const AName: string; ALayout: TLogLayout; ToStdOut: Boolean = False);
  end;

  { A file, always added to at the end and created if missing. Each event is one write: nothing
    waits in memory, and another program can read or rotate the file at any time. }
  TFileAppender = class(TLogAppender)
  protected
    FFileName: string;
    FHandle: Int32;
    function Write(const Text: string): Boolean; override;
    procedure OpenFile;
    procedure DoReopen; override;
    procedure DoClose; override;
  public
    { An ELogFile if the file cannot be opened. }
    constructor Create(const AName, AFileName: string; ALayout: TLogLayout);
    destructor Destroy; override;
    property FileName: string read FFileName;
  end;

  (* A file that is put aside when it grows beyond MaxBytes, when the period changes (Daily), or
    both; MaxFiles says how many of those put aside are kept (0: all).

    Without a pattern the period is the day and the names are these. By size only, those of
    logrotate: site.log.1 is the newest, site.log.2 the one before, and so on. With Daily the
    file put aside takes the day of what it holds, site.log.2026-12-21, and a number after it
    when there is more than one for that day (site.log.2026-12-21.2 is newer than
    site.log.2026-12-21).

    UsePattern says where the files put aside go and what they are called, as log4j2's
    filePattern does: 'archive/site.%d{yyyy-MM-dd}.%i.log'. %d{format} is the moment of what
    the file holds (yyyy MM dd HH mm ss; %d alone is %d{yyyy-MM-dd}) and also says what a
    period is: with HH in it the file is put aside every hour, with only yyyy-MM every month.
    %i is a number from 1, the highest being the newest of that period (once only, and in the
    name, not in a folder); without %i a second file of the same period takes a number at the
    end. The name wants some fixed text at its start or at its end, so that the files put
    aside can be told from others in the same folder. Folders that are missing are created.
    A relative pattern is relative to the working directory, like the file name.

    The oldest files beyond MaxFiles, by time of last change, are deleted: only those in the
    folder where the last one went whose whole name is one the pattern can give (the fixed
    text where it is, digits where the date and the number go); any other file is left alone.
    In the date of a pattern only yyyy MM dd HH mm ss mean something. The moments are in the
    time of the place, or of Offset if LocalTime is false. A file found at the start with
    something in it counts for the period it was last written in. If a file cannot be put
    aside (RollFailures) writing goes on in the same file: no line is lost for that.

    A pattern that ends in .gz compresses each file after it was put aside, in a thread of
    its own (logkit.gzip): writing does not wait for it. The file is moved under the name
    without .gz, and loses it when its compressed copy is whole; one found there at the next
    turn (the program was stopped meanwhile) is compressed then. Close does not wait either:
    WaitForCompression does. *)
  TRollingFileAppender = class(TFileAppender)
  private
    FSize: Int64;
    { after a file could not be put aside: no new attempt by size before this many bytes }
    FHold: Int64;
    FDay: string;
    { the moment of the first line of the file being written }
    FMoment: TInstant;
    FFilePattern: string;
    { the pattern in pieces: 0 a literal, 1 a date format, 2 the number }
    FPieceKinds: TList<Int>;
    FPieceTexts: TList<String>;
    FHasDate, FHasIndex: Boolean;
    { the shape of the names of the files put aside, for MaxFiles: the fixed bytes as they
      are, byte 1 where a digit goes, byte 2 where the number of %i goes }
    FNameShape: string;
    { the pattern ended in .gz: the files put aside are compressed, by FCompressor }
    FCompress: Boolean;
    FCompressor: TLogCompressor;
    { the last number given to a file put aside, and for which names (what comes before and
      after the number) }
    FNumberedFor: string;
    FLastNumber: Int;
    procedure QueueCompression(const Folder: string);
    function ZoneOffset: TTimeZoneOffset;
    function PeriodOf(Moment: TInstant): string;
    function Expand(Moment: TInstant; Number: Int): string;
    procedure Roll;
    procedure Shift;
    procedure Prune(const Folder, Shape: string; NumberAtTheEnd: Boolean);
    procedure PutAside;
  protected
    procedure Prepare(Event: TLogEvent; const Text: string); override;
    function Write(const Text: string): Boolean; override;
    procedure DoReopen; override;
  public
    MaxBytes: Int64;
    MaxFiles: Int;
    Daily: Boolean;
    LocalTime: Boolean;
    Offset: TTimeZoneOffset;
    constructor Create(const AName, AFileName: string; ALayout: TLogLayout);
    { An ELogPattern if the pattern cannot be read, has neither %d nor %i, or ends in .zip,
      .bz2 or .xz. A pattern that ends in .gz compresses the files put aside (above). '' goes
      back to the names without a pattern. }
    procedure UsePattern(const Pattern: string);
    property FilePattern: string read FFilePattern;
    property Compressed: Boolean read FCompress;
    { Returns when no file put aside is waiting to be compressed. Close does not wait. }
    procedure WaitForCompression;
    { How many files were compressed, and how many could not be (they stay as they are). }
    function CompressedFiles: Int;
    function CompressFailures: Int;
    { How many times the file was put aside, and how many times it could not be. }
    Rolls: Int;
    RollFailures: Int;
  end;

  { The last events in memory, as their text: for tests, and for a page that shows the latest
    lines. Beyond MaxLines the oldest go. }
  TMemoryAppender = class(TLogAppender)
  private
    FLines: TList<String>;
  protected
    function Write(const Text: string): Boolean; override;
  public
    MaxLines: Int;
    constructor Create(const AName: string; ALayout: TLogLayout);
    { A copy: it can be read while other threads log. }
    function Lines: TList<String>;
    function Count: Int;
    { All the lines one after the other. }
    function Text: string;
    procedure Clear;
  end;

implementation

function _FdOpenAppend(Path: Pointer): Int32; external name '_FdOpenAppend';
function _FdWrite(Fd: Int32; Buf: Pointer; Count: Int): Int; external name '_FdWrite';
procedure _FdClose(Fd: Int32); external name '_FdClose';

constructor ELogFile.CreateFor(const AFileName: string);
begin
  inherited Create('the log file cannot be opened: ' + AFileName);
  FileName := AFileName;
end;

{ All of the text, also when the system takes it in pieces. }
function WriteAll(Handle: Int32; const Text: string): Boolean;
var
  Done, Step: Int;
  Rest: string;
begin
  Step := _FdWrite(Handle, Pointer(Text), Length(Text));
  if Step = Length(Text) then
    Exit(True);
  if Step < 0 then
    Exit(False);
  Done := Step;
  while Done < Length(Text) do
  begin
    Rest := Copy(Text, Done, Length(Text) - Done);
    Step := _FdWrite(Handle, Pointer(Rest), Length(Rest));
    if Step <= 0 then
      Exit(False);
    Done := Done + Step;
  end;
  Result := True;
end;

constructor TLogAppender.Create(const AName: string; ALayout: TLogLayout);
begin
  inherited Create();
  FName := AName;
  FLayout := ALayout;
  if FLayout = nil then
    FLayout := TPatternLayout.Create(LogDefaultPattern);
  Threshold := llTrace;
  FWritten := 0;
  FFailures := 0;
  FLock := TLogLock.Create();
end;

function TLogAppender.Write(const Text: string): Boolean;
begin
  Result := True;
end;

procedure TLogAppender.Prepare(Event: TLogEvent; const Text: string);
begin
end;

procedure TLogAppender.Append(Event: TLogEvent);
var
  Done: Boolean;
  Text: string;
begin
  if (Event.Level = llOff) or (Ord(Event.Level) < Ord(Threshold)) then
    Exit;
  { a log line that cannot be written must not stop the program that wanted to write it }
  Done := False;
  Text := '';
  try
    { composed by the thread that logs, outside the lock: only the write waits its turn }
    Text := FLayout.Format(Event);
  except
    on E: Exception do
      Text := '';
  end;
  FLock.Lock();
  try
    try
      if Text <> '' then
      begin
        Prepare(Event, Text);
        Done := Write(Text);
      end;
    except
      on E: Exception do
        Done := False;
    end;
    if Done then
      FWritten := FWritten + 1
    else
      FFailures := FFailures + 1;
  finally
    FLock.Unlock();
  end;
end;

procedure TLogAppender.DoReopen;
begin
end;

procedure TLogAppender.Idle(Moment: TInstant);
begin
end;

procedure TLogAppender.DoClose;
begin
end;

procedure TLogAppender.Reopen;
begin
  FLock.Lock();
  try
    DoReopen();
  finally
    FLock.Unlock();
  end;
end;

procedure TLogAppender.Close;
begin
  FLock.Lock();
  try
    DoClose();
  finally
    FLock.Unlock();
  end;
end;

constructor TConsoleAppender.Create(const AName: string; ALayout: TLogLayout; ToStdOut: Boolean = False);
begin
  inherited Create(AName, ALayout);
  FToStdOut := ToStdOut;
end;

function TConsoleAppender.Write(const Text: string): Boolean;
begin
  if FToStdOut then
    Result := WriteAll(1, Text)
  else
    Result := WriteAll(2, Text);
end;

constructor TFileAppender.Create(const AName, AFileName: string; ALayout: TLogLayout);
begin
  inherited Create(AName, ALayout);
  FFileName := AFileName;
  FHandle := -1;
  OpenFile();
end;

procedure TFileAppender.OpenFile;
begin
  FHandle := _FdOpenAppend(Pointer(FFileName));
  if FHandle < 0 then
    raise ELogFile.CreateFor(FFileName);
end;

function TFileAppender.Write(const Text: string): Boolean;
begin
  { closed, or a Reopen that failed: try again, the folder may be back }
  if FHandle < 0 then
    FHandle := _FdOpenAppend(Pointer(FFileName));
  if FHandle < 0 then
    Exit(False);
  Result := WriteAll(FHandle, Text);
end;

procedure TFileAppender.DoReopen;
begin
  DoClose();
  FHandle := _FdOpenAppend(Pointer(FFileName));
end;

procedure TFileAppender.DoClose;
begin
  if FHandle >= 0 then
    _FdClose(FHandle);
  FHandle := -1;
end;

{ An appender nobody holds any more does not keep its file open. }
destructor TFileAppender.Destroy;
begin
  if FHandle >= 0 then
    _FdClose(FHandle);
  FHandle := -1;
  inherited Destroy();
end;

function c_unlink(Path: Pointer): Int32; external name 'unlink';

constructor TRollingFileAppender.Create(const AName, AFileName: string; ALayout: TLogLayout);
begin
  inherited Create(AName, AFileName, ALayout);
  MaxBytes := 0;
  MaxFiles := 0;
  Daily := False;
  LocalTime := True;
  Offset.TotalSeconds := 0;
  Rolls := 0;
  RollFailures := 0;
  FDay := '';
  FSize := -1;
  FHold := 0;
  FFilePattern := '';
  FPieceKinds := TList<Int>.Create();
  FPieceTexts := TList<String>.Create();
  FHasDate := False;
  FHasIndex := False;
  FNameShape := '';
  FCompress := False;
  FCompressor := nil;
  FNumberedFor := '';
  FLastNumber := 0;
end;

function AllDigits(const Text: string): Boolean;
var
  Index: Int;
begin
  Result := Text <> '';
  for Index := 0 to Length(Text) - 1 do
    if (Text[Index] < 48) or (Text[Index] > 57) then
      Exit(False);
end;

{ The shape of a date written with Format: byte 1 for every digit, the rest as it is. ''
  if a letter of the dates is there in a way a file name cannot use (a year of two digits,
  the milliseconds, the offset). }
function DateShape(const Format: string): string;
var
  Position, Code, Run, Wanted: Int;
begin
  Result := '';
  Position := 0;
  while Position < Length(Format) do
  begin
    Code := Format[Position];
    if (Code = 121) or (Code = 77) or (Code = 100) or (Code = 72) or (Code = 109) or (Code = 115) then
    begin
      Wanted := 2;
      if Code = 121 then
        Wanted := 4;
      Run := 1;
      while (Position + Run < Length(Format)) and (Format[Position + Run] = Code) do
        Run := Run + 1;
      if Run <> Wanted then
        Exit('');
      for Run := 1 to Wanted do
        Result := Result + #1;
      Position := Position + Wanted;
    end
    else if (Code = 83) or (Code = 88) then
      Exit('')
    else
    begin
      Result := Result + Copy(Format, Position, 1);
      Position := Position + 1;
    end;
  end;
end;

{ True if Name is made as Shape says: byte 1 a digit, byte 2 a number, the rest equal. }
function FitsShape(const Name, Shape: string): Boolean;
var
  Mark, Index, TailLength: Int;
  function Same(NameAt, ShapeAt, Count: Int): Boolean;
  var
    Step: Int;
  begin
    Result := True;
    for Step := 0 to Count - 1 do
      if Shape[ShapeAt + Step] = 1 then
      begin
        if (Name[NameAt + Step] < 48) or (Name[NameAt + Step] > 57) then
          Exit(False);
      end
      else if Shape[ShapeAt + Step] <> Name[NameAt + Step] then
        Exit(False);
  end;
begin
  Mark := -1;
  for Index := 0 to Length(Shape) - 1 do
    if Shape[Index] = 2 then
      Mark := Index;
  if Mark < 0 then
    Exit((Length(Name) = Length(Shape)) and Same(0, 0, Length(Shape)));
  TailLength := Length(Shape) - Mark - 1;
  if Length(Name) < Length(Shape) then
    Exit(False);
  Result := Same(0, 0, Mark) and Same(Length(Name) - TailLength, Mark + 1, TailLength)
    and AllDigits(Copy(Name, Mark, Length(Name) - TailLength - Mark));
end;

procedure TRollingFileAppender.UsePattern(const Pattern: string);
var
  Kinds: TList<Int>;
  Texts: TList<String>;
  Literal: TStringBuilder;
  Position, Closing, Index, Slash, LastSlashPiece: Int;
  Format, Lower, Tail, NamePrefix, NameSuffix, NameShape, Body: string;
  HasDate, HasIndex, Zip: Boolean;
begin
  { .gz at the end is not part of the names: it says that the files are compressed }
  Body := Pattern;
  Lower := LowerCase(Pattern);
  Zip := EndsStr('.gz', Lower);
  if Zip then
    Body := Copy(Pattern, 0, Length(Pattern) - 3);
  if EndsStr('.zip', Lower) or EndsStr('.bz2', Lower) or EndsStr('.xz', Lower) then
    raise ELogPattern.CreateAt('of the compressed endings only .gz is there', Length(Pattern) - 1);
  if Zip and (Body = '') then
    raise ELogPattern.CreateAt('a file pattern needs %d{format}, %i or both', 0);
  Kinds := TList<Int>.Create();
  Texts := TList<String>.Create();
  HasDate := False;
  HasIndex := False;
  Literal := TStringBuilder.Create();
  Position := 0;
  while Position < Length(Body) do
  begin
    if Body[Position] <> 37 then
    begin
      if Body[Position] < 32 then
        raise ELogPattern.CreateAt('a control character', Position);
      Literal.AppendByte(Body[Position]);
      Position := Position + 1;
      Continue;
    end;
    if Position + 1 >= Length(Body) then
      raise ELogPattern.CreateAt('a % at the end', Position);
    if Body[Position + 1] = 37 then
    begin
      Literal.AppendByte(37);
      Position := Position + 2;
      Continue;
    end;
    if Literal.Length > 0 then
    begin
      Kinds.Add(0);
      Texts.Add(Literal.ToString());
      Literal := TStringBuilder.Create();
    end;
    if Body[Position + 1] = 105 then
    begin
      if HasIndex then
        raise ELogPattern.CreateAt('%i can be there once only', Position);
      Kinds.Add(2);
      Texts.Add('');
      HasIndex := True;
      Position := Position + 2;
    end
    else if Body[Position + 1] = 100 then
    begin
      Format := 'yyyy-MM-dd';
      Closing := Position + 2;
      if (Closing < Length(Body)) and (Body[Closing] = 123) then
      begin
        while (Closing < Length(Body)) and (Body[Closing] <> 125) do
          Closing := Closing + 1;
        if Closing >= Length(Body) then
          raise ELogPattern.CreateAt('a %d{ that is not closed', Position);
        Format := Copy(Body, Position + 3, Closing - Position - 3);
        Closing := Closing + 1;
      end;
      if Format = '' then
        raise ELogPattern.CreateAt('an empty date format', Position);
      for Index := 0 to Length(Format) - 1 do
        if (Format[Index] = 47) or (Format[Index] < 33) then
          raise ELogPattern.CreateAt('a date format in a file name cannot hold a slash or a space: put the slash outside the braces', Position);
      if DateShape(Format) = '' then
        raise ELogPattern.CreateAt('the date of a file pattern is made of yyyy MM dd HH mm ss', Position);
      Kinds.Add(1);
      Texts.Add(Format);
      HasDate := True;
      Position := Closing;
    end
    else
      raise ELogPattern.CreateAt('in a file pattern only %d{format}, %i and %% mean something', Position);
  end;
  if Literal.Length > 0 then
  begin
    Kinds.Add(0);
    Texts.Add(Literal.ToString());
  end;
  if Body <> '' then
  begin
    if not HasDate and not HasIndex then
      raise ELogPattern.CreateAt('a file pattern needs %d{format}, %i or both', 0);
  end;
  { the shape of the name: what follows the last slash }
  NameShape := '';
  NamePrefix := '';
  NameSuffix := '';
  LastSlashPiece := -1;
  for Index := 0 to Kinds.Count - 1 do
    if (Kinds[Index] = 0) and (Pos('/', Texts[Index]) >= 0) then
      LastSlashPiece := Index;
  for Index := 0 to LastSlashPiece - 1 do
    if Kinds[Index] = 2 then
      raise ELogPattern.CreateAt('%i goes in the name of the file, not in a folder', 0);
  if LastSlashPiece >= 0 then
  begin
    Tail := Texts[LastSlashPiece];
    Slash := Length(Tail) - 1;
    while Tail[Slash] <> 47 do
      Slash := Slash - 1;
    NamePrefix := Copy(Tail, Slash + 1, Length(Tail) - Slash - 1);
    NameShape := NamePrefix;
  end
  else if (Kinds.Count > 0) and (Kinds[0] = 0) then
    NamePrefix := Texts[0];
  for Index := LastSlashPiece + 1 to Kinds.Count - 1 do
    if Kinds[Index] = 0 then
      NameShape := NameShape + Texts[Index]
    else if Kinds[Index] = 1 then
      NameShape := NameShape + DateShape(Texts[Index])
    else
      NameShape := NameShape + #2;
  if (Kinds.Count > 0) and (Kinds[Kinds.Count - 1] = 0) and (Kinds.Count - 1 > LastSlashPiece) then
    NameSuffix := Texts[Kinds.Count - 1];
  if Body <> '' then
  begin
    if LastSlashPiece = Kinds.Count - 1 then
      raise ELogPattern.CreateAt('the name of the file, after the last slash, needs %d{format} or %i', Length(Body) - 1);
    if (NamePrefix = '') and (NameSuffix = '') then
      raise ELogPattern.CreateAt('the name of the file wants some fixed text at its start or at its end', Length(Body) - 1);
  end;
  FLock.Lock();
  try
    FFilePattern := Pattern;
    FCompress := Zip;
    FNameShape := NameShape;
    FPieceKinds := Kinds;
    FPieceTexts := Texts;
    FHasDate := HasDate;
    FHasIndex := HasIndex;
    { the period may be another one now: look again at what the file holds }
    FSize := -1;
  finally
    FLock.Unlock();
  end;
end;

function TRollingFileAppender.ZoneOffset: TTimeZoneOffset;
begin
  if LocalTime then
    Result := SystemOffset()
  else
    Result := Offset;
end;

{ What changes when a period ends: the day, or the dates of the pattern. }
function TRollingFileAppender.PeriodOf(Moment: TInstant): string;
var
  Index: Int;
  Zone: TTimeZoneOffset;
begin
  Zone := ZoneOffset();
  if not FHasDate then
    Exit(LogFormatMoment('yyyy-MM-dd', Moment, Zone));
  Result := '';
  for Index := 0 to FPieceKinds.Count - 1 do
    if FPieceKinds[Index] = 1 then
      Result := Result + LogFormatMoment(FPieceTexts[Index], Moment, Zone) + '|';
end;

function TRollingFileAppender.Expand(Moment: TInstant; Number: Int): string;
var
  Builder: TStringBuilder;
  Index: Int;
  Zone: TTimeZoneOffset;
begin
  Zone := ZoneOffset();
  Builder := TStringBuilder.Create();
  for Index := 0 to FPieceKinds.Count - 1 do
    if FPieceKinds[Index] = 0 then
      Builder.Append(FPieceTexts[Index])
    else if FPieceKinds[Index] = 1 then
      Builder.Append(LogFormatMoment(FPieceTexts[Index], Moment, Zone))
    else
      Builder.Append(IntToStr(Number));
  Result := Builder.ToString();
end;

procedure TRollingFileAppender.DoReopen;
begin
  inherited DoReopen();
  { someone else may have moved the file: measure again }
  FSize := -1;
end;

function TRollingFileAppender.Write(const Text: string): Boolean;
begin
  Result := inherited Write(Text);
  if Result and (FSize >= 0) then
    FSize := FSize + Length(Text);
end;

{ site.log.(N-1) becomes site.log.N, from the oldest, and the file becomes site.log.1 }
procedure TRollingFileAppender.Shift;
var
  Number, Last: Int;
begin
  Last := 1;
  while GetFileKind(FFileName + '.' + IntToStr(Last)) = fkFile do
    Last := Last + 1;
  { Last is the first free number }
  if (MaxFiles > 0) and (Last > MaxFiles) then
  begin
    for Number := MaxFiles to Last - 1 do
      c_unlink(Pointer(FFileName + '.' + IntToStr(Number)));
    Last := MaxFiles;
  end;
  for Number := Last - 1 downto 1 do
    MovePath(FFileName + '.' + IntToStr(Number), FFileName + '.' + IntToStr(Number + 1), True);
  MovePath(FFileName, FFileName + '.1', True);
end;

{ The folder of a path and its name; '.' when there is no slash. }
procedure SplitPath(const Path: string; out Folder, Name: string);
var
  Index, Slash: Int;
begin
  Slash := -1;
  for Index := 0 to Length(Path) - 1 do
    if Path[Index] = 47 then
      Slash := Index;
  if Slash < 0 then
  begin
    Folder := '.';
    Name := Path;
  end
  else
  begin
    Folder := Copy(Path, 0, Slash);
    if Folder = '' then
      Folder := '/';
    Name := Copy(Path, Slash + 1, Length(Path) - Slash - 1);
  end;
end;

{ Of the files of Folder whose whole name fits Shape (with NumberAtTheEnd also followed by
  '.7'), the oldest beyond MaxFiles are deleted. The file being written is never one of them. }
procedure TRollingFileAppender.Prune(const Folder, Shape: string; NumberAtTheEnd: Boolean);
var
  OwnFolder, OwnName, Name: string;
  Entries: TList<TDirEntry>;
  Names: TList<String>;
  Times: TList<Int64>;
  Index, Oldest: Int;
  Mine: Boolean;
begin
  if (MaxFiles <= 0) or (Shape = '') then
    Exit;
  SplitPath(FFileName, OwnFolder, OwnName);
  Entries := ListDirectory(Folder);
  Names := TList<String>.Create();
  Times := TList<Int64>.Create();
  for Index := 0 to Entries.Count - 1 do
  begin
    Name := Entries[Index].Name;
    if (Entries[Index].Kind <> fkFile) or ((Name = OwnName) and (Folder = OwnFolder)) then
      Continue;
    Mine := FitsShape(Name, Shape) or (FCompress and FitsShape(Name, Shape + '.gz'));
    if not Mine and NumberAtTheEnd then
      Mine := FitsShape(Name, Shape + '.' + #2) or (FCompress and FitsShape(Name, Shape + '.' + #2 + '.gz'));
    if Mine then
    begin
      Names.Add(Name);
      Times.Add(Entries[Index].ModifiedMillis);
    end;
  end;
  while Names.Count > MaxFiles do
  begin
    Oldest := 0;
    for Index := 1 to Names.Count - 1 do
      if (Times[Index] < Times[Oldest]) or ((Times[Index] = Times[Oldest]) and (Names[Index] < Names[Oldest])) then
        Oldest := Index;
    if Folder = '/' then
      c_unlink(Pointer('/' + Names[Oldest]))
    else
      c_unlink(Pointer(Folder + '/' + Names[Oldest]));
    Names.Delete(Oldest);
    Times.Delete(Oldest);
  end;
end;

{ The highest number among the files of Folder called Before, a number, After; 0 if none. }
function HighestNumber(const Folder, Before, After: string): Int;
var
  Entries: TList<TDirEntry>;
  Index: Int;
  Name, Middle: string;
begin
  Result := 0;
  if GetFileKind(Folder) <> fkDirectory then
    Exit;
  Entries := ListDirectory(Folder);
  for Index := 0 to Entries.Count - 1 do
  begin
    Name := Entries[Index].Name;
    if (Length(Name) > Length(Before) + Length(After)) and (Copy(Name, 0, Length(Before)) = Before)
      and EndsStr(After, Name) then
    begin
      Middle := Copy(Name, Length(Before), Length(Name) - Length(Before) - Length(After));
      if AllDigits(Middle) and (Length(Middle) < 10) and (StrToInt(Middle) > Result) then
        Result := StrToInt(Middle);
    end;
  end;
end;

{ Where a file called Base goes when others of its period are already there: Base, then
  Base.2, Base.3…, always one more than the highest, so that the highest is the newest even
  after the oldest were deleted. }
function NumberedAtTheEnd(const Base: string; Zipped: Boolean): string;
var
  Folder, Name: string;
  Highest, Other: Int;
begin
  SplitPath(Base, Folder, Name);
  Highest := HighestNumber(Folder, Name + '.', '');
  if Zipped then
  begin
    { the ones before are there compressed: Base.gz, Base.2.gz }
    Other := HighestNumber(Folder, Name + '.', '.gz');
    if Other > Highest then
      Highest := Other;
  end;
  if (Highest = 0) and (GetFileKind(Base) = fkNone) and not (Zipped and (GetFileKind(Base + '.gz') <> fkNone)) then
    Exit(Base);
  if Highest < 1 then
    Highest := 1;
  Result := Base + '.' + IntToStr(Highest + 1);
  { never the name of a file that exists, whatever the listing said }
  while (GetFileKind(Result) <> fkNone) or (Zipped and (GetFileKind(Result + '.gz') <> fkNone)) do
  begin
    Highest := Highest + 1;
    Result := Base + '.' + IntToStr(Highest + 1);
  end;
end;

{ Every file of Folder with a name of the pattern and not yet compressed goes to the
  compressor: the one just put aside, and any left by a program that was stopped. }
procedure TRollingFileAppender.QueueCompression(const Folder: string);
var
  OwnFolder, OwnName, Name: string;
  Entries: TList<TDirEntry>;
  Index: Int;
begin
  if FCompressor = nil then
    FCompressor := TLogCompressor.Create();
  SplitPath(FFileName, OwnFolder, OwnName);
  Entries := ListDirectory(Folder);
  for Index := 0 to Entries.Count - 1 do
  begin
    Name := Entries[Index].Name;
    if (Entries[Index].Kind <> fkFile) or ((Name = OwnName) and (Folder = OwnFolder)) then
      Continue;
    if FitsShape(Name, FNameShape) or (not FHasIndex and FitsShape(Name, FNameShape + '.' + #2)) then
    begin
      if Folder = '/' then
        FCompressor.Add('/' + Name)
      else
        FCompressor.Add(Folder + '/' + Name);
    end;
  end;
end;

procedure TRollingFileAppender.WaitForCompression;
var
  Compressor: TLogCompressor;
begin
  FLock.Lock();
  try
    Compressor := FCompressor;
  finally
    FLock.Unlock();
  end;
  if Compressor <> nil then
    Compressor.Wait();
end;

function TRollingFileAppender.CompressedFiles: Int;
begin
  Result := 0;
  if FCompressor <> nil then
    Result := FCompressor.Done();
end;

function TRollingFileAppender.CompressFailures: Int;
begin
  Result := 0;
  if FCompressor <> nil then
    Result := FCompressor.Failures();
end;

{ The file goes where the pattern, or the names without a pattern, say. }
procedure TRollingFileAppender.PutAside;
var
  Target, Folder, Name, Before, After, Piece: string;
  Index, Highest, Other: Int;
  Seen: Boolean;
  Zone: TTimeZoneOffset;
begin
  if FFilePattern <> '' then
  begin
    if FHasIndex then
    begin
      { what the name has before and after its number }
      Zone := ZoneOffset();
      Before := '';
      After := '';
      Seen := False;
      for Index := 0 to FPieceKinds.Count - 1 do
        if FPieceKinds[Index] = 2 then
          Seen := True
        else
        begin
          if FPieceKinds[Index] = 0 then
            Piece := FPieceTexts[Index]
          else
            Piece := LogFormatMoment(FPieceTexts[Index], FMoment, Zone);
          if Seen then
            After := After + Piece
          else
            Before := Before + Piece;
        end;
      SplitPath(Before, Folder, Name);
      Highest := HighestNumber(Folder, Name, After);
      if FCompress then
      begin
        Other := HighestNumber(Folder, Name, After + '.gz');
        if Other > Highest then
          Highest := Other;
      end;
      { A listing made while the compressor renames and deletes in the same folder has been
        seen to miss a file that was there: the number is never lower than the last one given
        for these names, and never the one of a file that exists. }
      if (FNumberedFor = Before + #0 + After) and (FLastNumber > Highest) then
        Highest := FLastNumber;
      Target := Expand(FMoment, Highest + 1);
      while (GetFileKind(Target) <> fkNone) or (FCompress and (GetFileKind(Target + '.gz') <> fkNone)) do
      begin
        Highest := Highest + 1;
        Target := Expand(FMoment, Highest + 1);
      end;
      Seen := True;
    end
    else
      Target := NumberedAtTheEnd(Expand(FMoment, 0), FCompress);
    SplitPath(Target, Folder, Name);
    if GetFileKind(Folder) = fkNone then
      ForceDirectories(Folder);
    MovePath(FFileName, Target, False);
    if FHasIndex then
    begin
      { only once the file has gone there }
      FNumberedFor := Before + #0 + After;
      FLastNumber := Highest + 1;
    end;
    Prune(Folder, FNameShape, not FHasIndex);
    if FCompress then
      QueueCompression(Folder);
  end
  else if Daily then
  begin
    MovePath(FFileName, NumberedAtTheEnd(FFileName + '.' + FDay, False), False);
    SplitPath(FFileName, Folder, Name);
    Prune(Folder, Name + '.' + DateShape('yyyy-MM-dd'), True);
  end
  else
    Shift();
end;

procedure TRollingFileAppender.Roll;
begin
  DoClose();
  if GetFileKind(FFileName) = fkFile then
    try
      PutAside();
      Rolls := Rolls + 1;
      FHold := 0;
    except
      on E: Exception do
      begin
        { the folder cannot be made, the place is full: the lines stay in the file, and by
          size it is tried again only when as much again has been written }
        RollFailures := RollFailures + 1;
        FHold := -1;
      end;
    end
  else
    Rolls := Rolls + 1;
  FHandle := _FdOpenAppend(Pointer(FFileName));
  FSize := 0;
  if GetFileKind(FFileName) = fkFile then
    FSize := FileSize(FFileName);
  if FHold < 0 then
    FHold := FSize + MaxBytes;
end;

procedure TRollingFileAppender.Prepare(Event: TLogEvent; const Text: string);
var
  Today: string;
begin
  if FSize < 0 then
  begin
    { the first event, or after a Reopen: what is there, and of which period }
    FSize := 0;
    FDay := '';
    if GetFileKind(FFileName) = fkFile then
    begin
      FSize := FileSize(FFileName);
      if FSize > 0 then
      begin
        FMoment := MakeInstantUnixMillis(GetModifiedMillis(FFileName));
        FDay := PeriodOf(FMoment);
      end;
    end;
  end;
  Today := PeriodOf(Event.Moment);
  if FDay = '' then
    FDay := Today;
  if Daily and (Today <> FDay) and (FSize > 0) then
    Roll()
  else if (MaxBytes > 0) and (FSize > 0) and (FSize + Length(Text) > MaxBytes)
    and (FSize + Length(Text) > FHold) then
    Roll();
  FDay := Today;
  if FSize = 0 then
    FMoment := Event.Moment;
end;

constructor TMemoryAppender.Create(const AName: string; ALayout: TLogLayout);
begin
  inherited Create(AName, ALayout);
  FLines := TList<String>.Create();
  MaxLines := 1000;
end;

function TMemoryAppender.Write(const Text: string): Boolean;
begin
  FLines.Add(Text);
  while (MaxLines > 0) and (FLines.Count > MaxLines) do
    FLines.Delete(0);
  Result := True;
end;

function TMemoryAppender.Lines: TList<String>;
var
  Index: Int;
begin
  Result := TList<String>.Create();
  FLock.Lock();
  try
    for Index := 0 to FLines.Count - 1 do
      Result.Add(FLines[Index]);
  finally
    FLock.Unlock();
  end;
end;

function TMemoryAppender.Count: Int;
begin
  FLock.Lock();
  try
    Result := FLines.Count;
  finally
    FLock.Unlock();
  end;
end;

function TMemoryAppender.Text: string;
var
  Builder: TStringBuilder;
  Index: Int;
begin
  Builder := TStringBuilder.Create();
  FLock.Lock();
  try
    for Index := 0 to FLines.Count - 1 do
      Builder.Append(FLines[Index]);
  finally
    FLock.Unlock();
  end;
  Result := Builder.ToString();
end;

procedure TMemoryAppender.Clear;
begin
  FLock.Lock();
  try
    FLines.Clear();
  finally
    FLock.Unlock();
  end;
end;

end.
