{ Appenders: where the text of an event goes.

  An appender is not protected by itself: the repository of loggers (logkit.logger) calls every
  appender while holding its own lock, so lines from several threads never mix. Whoever calls
  Append directly, from several threads, takes care of that. }
unit logkit.appender;

interface

uses
  SysUtils, StrUtils, Generics.Collections, logkit.event, logkit.layout;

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
    { Writes the text of one event; false if it could not. The base class writes nowhere. }
    function Write(const Text: string): Boolean; virtual;
  public
    { Events under this level are not written by this appender (llTrace: all of them). }
    Threshold: TLogLevel;
    constructor Create(const AName: string; ALayout: TLogLayout);
    procedure Append(Event: TLogEvent);
    { For an appender on a file that another program rotates (logrotate): closes and opens
      again. Nothing to do for the others. }
    procedure Reopen; virtual;
    procedure Close; virtual;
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
  private
    FFileName: string;
    FHandle: Int32;
  protected
    function Write(const Text: string): Boolean; override;
    procedure OpenFile;
  public
    { An ELogFile if the file cannot be opened. }
    constructor Create(const AName, AFileName: string; ALayout: TLogLayout);
    procedure Reopen; override;
    procedure Close; override;
    property FileName: string read FFileName;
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
end;

function TLogAppender.Write(const Text: string): Boolean;
begin
  Result := True;
end;

procedure TLogAppender.Append(Event: TLogEvent);
var
  Done: Boolean;
begin
  if (Event.Level = llOff) or (Ord(Event.Level) < Ord(Threshold)) then
    Exit;
  { a log line that cannot be written must not stop the program that wanted to write it }
  Done := False;
  try
    Done := Write(FLayout.Format(Event));
  except
    on E: Exception do
      Done := False;
  end;
  if Done then
    FWritten := FWritten + 1
  else
    FFailures := FFailures + 1;
end;

procedure TLogAppender.Reopen;
begin
end;

procedure TLogAppender.Close;
begin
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

procedure TFileAppender.Reopen;
begin
  Close();
  FHandle := _FdOpenAppend(Pointer(FFileName));
end;

procedure TFileAppender.Close;
begin
  if FHandle >= 0 then
    _FdClose(FHandle);
  FHandle := -1;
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
  for Index := 0 to FLines.Count - 1 do
    Result.Add(FLines[Index]);
end;

function TMemoryAppender.Count: Int;
begin
  Result := FLines.Count;
end;

function TMemoryAppender.Text: string;
var
  Builder: TStringBuilder;
  Index: Int;
begin
  Builder := TStringBuilder.Create();
  for Index := 0 to FLines.Count - 1 do
    Builder.Append(FLines[Index]);
  Result := Builder.ToString();
end;

procedure TMemoryAppender.Clear;
begin
  FLines.Clear();
end;

end.
