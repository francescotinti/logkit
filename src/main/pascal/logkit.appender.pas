{ Appenders: where the text of an event goes.

  An appender is not protected by itself: the repository of loggers (logkit.logger) calls every
  appender while holding its own lock, so lines from several threads never mix. Whoever calls
  Append directly, from several threads, takes care of that. }
unit logkit.appender;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, IO.Files, logkit.lock, logkit.event, logkit.layout;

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
    FWritten, FFailures: Int64;
  protected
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
    procedure Append(Event: TLogEvent);
    { For an appender on a file that another program rotates (logrotate): closes and opens
      again. Nothing to do for the others. }
    procedure Reopen;
    procedure Close;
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

  { A file that is put aside when it grows beyond MaxBytes, when the day changes (Daily), or
    both; MaxFiles says how many of those put aside are kept (0: all).

    By size only, the names are those of logrotate: site.log.1 is the newest, site.log.2 the one
    before, and so on. With Daily the file put aside takes the day of what it holds,
    site.log.2026-12-21, and a number after it when there is more than one for that day
    (site.log.2026-12-21.2 is newer than site.log.2026-12-21); the oldest, by time of last
    change, are deleted. The day is the one of the place, or of Offset if LocalTime is false.
    A file found at the start with something in it counts for the day it was last written. }
  TRollingFileAppender = class(TFileAppender)
  private
    FSize: Int64;
    FDay: string;
    function DayOf(Moment: TInstant): string;
    procedure Roll;
    procedure Shift;
    procedure Prune;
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
    { How many times the file was put aside. }
    Rolls: Int;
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
  FDay := '';
  FSize := -1;
end;

function TRollingFileAppender.DayOf(Moment: TInstant): string;
begin
  if LocalTime then
    Result := LogFormatMoment('yyyy-MM-dd', Moment, SystemOffset())
  else
    Result := LogFormatMoment('yyyy-MM-dd', Moment, Offset);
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

{ Of the files put aside (site.log.something), the oldest beyond MaxFiles are deleted. }
procedure TRollingFileAppender.Prune;
var
  Folder, Prefix: string;
  Entries: TList<TDirEntry>;
  Names: TList<String>;
  Times: TList<Int64>;
  Index, Oldest, Slash: Int;
begin
  if MaxFiles <= 0 then
    Exit;
  Slash := -1;
  for Index := 0 to Length(FFileName) - 1 do
    if FFileName[Index] = 47 then
      Slash := Index;
  if Slash < 0 then
  begin
    Folder := '.';
    Prefix := FFileName + '.';
  end
  else
  begin
    Folder := Copy(FFileName, 0, Slash);
    if Folder = '' then
      Folder := '/';
    Prefix := Copy(FFileName, Slash + 1, Length(FFileName) - Slash - 1) + '.';
  end;
  Entries := ListDirectory(Folder);
  Names := TList<String>.Create();
  Times := TList<Int64>.Create();
  for Index := 0 to Entries.Count - 1 do
    if (Entries[Index].Kind = fkFile) and (Copy(Entries[Index].Name, 0, Length(Prefix)) = Prefix)
      and (Length(Entries[Index].Name) > Length(Prefix)) then
    begin
      Names.Add(Entries[Index].Name);
      Times.Add(Entries[Index].ModifiedMillis);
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

procedure TRollingFileAppender.Roll;
var
  Target: string;
  Number: Int;
begin
  DoClose();
  if GetFileKind(FFileName) = fkFile then
  begin
    if Daily then
    begin
      Target := FFileName + '.' + FDay;
      Number := 1;
      while GetFileKind(Target) <> fkNone do
      begin
        Number := Number + 1;
        Target := FFileName + '.' + FDay + '.' + IntToStr(Number);
      end;
      MovePath(FFileName, Target, False);
      Prune();
    end
    else
      Shift();
  end;
  Rolls := Rolls + 1;
  FSize := 0;
  FHandle := _FdOpenAppend(Pointer(FFileName));
end;

procedure TRollingFileAppender.Prepare(Event: TLogEvent; const Text: string);
var
  Today: string;
begin
  if FSize < 0 then
  begin
    { the first event, or after a Reopen: what is there, and of which day }
    FSize := 0;
    FDay := '';
    if GetFileKind(FFileName) = fkFile then
    begin
      FSize := FileSize(FFileName);
      if FSize > 0 then
        FDay := DayOf(MakeInstantUnixMillis(GetModifiedMillis(FFileName)));
    end;
  end;
  Today := DayOf(Event.Moment);
  if FDay = '' then
    FDay := Today;
  if Daily and (Today <> FDay) and (FSize > 0) then
    Roll()
  else if (MaxBytes > 0) and (FSize > 0) and (FSize + Length(Text) > MaxBytes) then
    Roll();
  FDay := Today;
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
