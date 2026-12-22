(* The appender with a queue and a thread of its own. *)
unit logkit.async.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Classes, Generics.Collections, IO.Files,
  logkit.lock, logkit.event, logkit.layout, logkit.appender, logkit.async, logkit.logger, logkit.config;

type
  { Keeps the lines it is given, and can be made to stand still: while the test holds Gate,
    whoever writes here waits. Entered says how many writes have begun. }
  TGateAppender = class(TLogAppender)
  private
    FSeen: TList<String>;
    FSeenLock: TLogLock;
  protected
    function Write(const Text: string): Boolean; override;
  public
    Gate: TLogLock;
    Entered: Int;
    constructor Create(const AName: string; ALayout: TLogLayout);
    function Seen: string;
    function SeenCount: Int;
  end;

  { Logs Count lines, "<Prefix>1", "<Prefix>2"… }
  TPusher = class(TThread)
  public
    Logger: TLogger;
    Prefix: string;
    Count: Int;
  protected
    procedure Execute; override;
  end;

  TLogkitAsyncTests = class(TTestCase)
  private
    FFolder: string;
    function Lines(const Name: string): TList<String>;
    function Problem(const Text: string): string;
    procedure WaitUntilEntered(Appender: TGateAppender; Wanted: Int);
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestTheQueueKeepsOrderAndContext;
    procedure TestAFullQueueThrowsAway;
    procedure TestAFullQueueMakesTheLoggerWait;
    procedure TestCloseWritesWhatWaits;
    procedure TestManyThreadsThroughTheQueue;
    procedure TestAsyncFromAConfiguration;
  end;

implementation

function usleep(Micros: UInt32): Int32; external name 'usleep';

constructor TGateAppender.Create(const AName: string; ALayout: TLogLayout);
begin
  inherited Create(AName, ALayout);
  FSeen := TList<String>.Create();
  FSeenLock := TLogLock.Create();
  Gate := TLogLock.Create();
  Entered := 0;
end;

function TGateAppender.Write(const Text: string): Boolean;
begin
  FSeenLock.Lock();
  Entered := Entered + 1;
  FSeenLock.Unlock();
  Gate.Lock();
  Gate.Unlock();
  FSeenLock.Lock();
  FSeen.Add(Text);
  FSeenLock.Unlock();
  Result := True;
end;

function TGateAppender.Seen: string;
var
  Index: Int;
begin
  Result := '';
  FSeenLock.Lock();
  for Index := 0 to FSeen.Count - 1 do
    Result := Result + FSeen[Index];
  FSeenLock.Unlock();
  Result := ReplaceAll(Result, #10, '|');
end;

function TGateAppender.SeenCount: Int;
begin
  FSeenLock.Lock();
  Result := FSeen.Count;
  FSeenLock.Unlock();
end;

procedure TPusher.Execute;
var
  Index: Int;
begin
  for Index := 1 to Count do
    Logger.Info(Prefix + IntToStr(Index));
end;

procedure TLogkitAsyncTests.SetUp;
begin
  FFolder := ExcludeTrailingPathDelimiter(GetTempDir()) + '/logkit-async-' + IntToStr(GetProcessID());
  ForceDirectories(FFolder);
end;

procedure TLogkitAsyncTests.TearDown;
begin
  DeleteTree(FFolder);
end;

function TLogkitAsyncTests.Lines(const Name: string): TList<String>;
var
  Text: string;
  Start, Index: Int;
begin
  Result := TList<String>.Create();
  if GetFileKind(FFolder + '/' + Name) <> fkFile then
    Exit;
  Text := ReadFile(FFolder + '/' + Name);
  Start := 0;
  for Index := 0 to Length(Text) - 1 do
    if Text[Index] = 10 then
    begin
      Result.Add(Copy(Text, Start, Index - Start));
      Start := Index + 1;
    end;
  if Start < Length(Text) then
    Result.Add('(not whole) ' + Copy(Text, Start, Length(Text) - Start));
end;

function TLogkitAsyncTests.Problem(const Text: string): string;
var
  Repository: TLogRepository;
begin
  Repository := TLogRepository.Create();
  Result := 'accepted';
  try
    LogConfigure(Repository, Text);
  except
    on E: ELogConfig do
      Result := IntToStr(E.Line) + ' ' + E.Problem;
  end;
  Repository.CloseAll();
end;

{ At most five seconds. }
procedure TLogkitAsyncTests.WaitUntilEntered(Appender: TGateAppender; Wanted: Int);
var
  Round: Int;
begin
  Round := 0;
  while (Appender.Entered < Wanted) and (Round < 5000) do
  begin
    usleep(1000);
    Round := Round + 1;
  end;
end;

procedure TLogkitAsyncTests.TestTheQueueKeepsOrderAndContext;
var
  Repository: TLogRepository;
  Behind: TGateAppender;
  Async: TAsyncAppender;
  Logger: TLogger;
  Keys, Values: TList<String>;
  Index: Int;
  Expected: string;
begin
  Repository := TLogRepository.Create();
  Behind := TGateAppender.Create('behind', TPatternLayout.Create('%p %m [%X{user}]%n'));
  Async := TAsyncAppender.Create('async', 512);
  Async.AddTarget(Behind);
  Logger := Repository.GetLogger('shop');
  Logger.AddAppender(Async);
  Keys := TList<String>.Create();
  Values := TList<String>.Create();
  Keys.Add('user');
  Values.Add('anna');
  { the thread stands still inside the first write: what follows waits in the queue }
  Behind.Gate.Lock();
  Logger.Info('zero');
  WaitUntilEntered(Behind, 1);
  AssertEquals(1, Behind.Entered);
  Logger.LogWith(llWarn, 'one', nil, Keys, Values);
  { the program goes on changing its context: the event keeps what it had }
  Values[0] := 'bruno';
  Logger.LogWith(llInfo, 'two', nil, Keys, Values);
  Logger.Debug('under the level of the logger');
  for Index := 1 to 200 do
    Logger.Info('n' + IntToStr(Index));
  AssertEquals(0, Behind.SeenCount());
  Behind.Gate.Unlock();
  Async.Flush();
  Expected := 'INFO zero []|WARN one [anna]|INFO two [bruno]|';
  for Index := 1 to 200 do
    Expected := Expected + 'INFO n' + IntToStr(Index) + ' []|';
  AssertEquals(Expected, Behind.Seen());
  AssertEquals(203, Int(Async.Written));
  AssertEquals(0, Int(Async.Discarded));
  AssertEquals(0, Int(Async.Waits));
  AssertEquals(202, Async.Highest);
  { a threshold of its own, as every appender }
  Async.Threshold := llError;
  Logger.Warn('not this');
  Logger.Error('this');
  Async.Flush();
  AssertEquals(204, Behind.SeenCount());
  Repository.CloseAll();
end;

procedure TLogkitAsyncTests.TestAFullQueueThrowsAway;
var
  Repository: TLogRepository;
  Behind: TGateAppender;
  Async: TAsyncAppender;
  Logger: TLogger;
  Index: Int;
begin
  Repository := TLogRepository.Create();
  Behind := TGateAppender.Create('behind', TPatternLayout.Create('%m%n'));
  Async := TAsyncAppender.Create('async', 4);
  Async.Blocking := False;
  Async.AddTarget(Behind);
  Logger := Repository.GetLogger('shop');
  Logger.AddAppender(Async);
  Behind.Gate.Lock();
  Logger.Info('zero');
  WaitUntilEntered(Behind, 1);
  { four have room, three do not; nobody waits }
  for Index := 1 to 7 do
    Logger.Info('n' + IntToStr(Index));
  AssertEquals(3, Int(Async.Discarded));
  AssertEquals(3, Int(LogAsyncDiscarded(Repository)));
  AssertEquals(0, Int(Async.Waits));
  Behind.Gate.Unlock();
  Async.Flush();
  AssertEquals('zero|n1|n2|n3|n4|', Behind.Seen());
  { with room again, nothing is thrown away }
  Logger.Info('later');
  Async.Flush();
  AssertEquals('zero|n1|n2|n3|n4|later|', Behind.Seen());
  AssertEquals(3, Int(Async.Discarded));
  Repository.CloseAll();
end;

procedure TLogkitAsyncTests.TestAFullQueueMakesTheLoggerWait;
var
  Repository: TLogRepository;
  Behind: TGateAppender;
  Async: TAsyncAppender;
  Logger: TLogger;
  Pusher: TPusher;
  Round: Int;
begin
  Repository := TLogRepository.Create();
  Behind := TGateAppender.Create('behind', TPatternLayout.Create('%m%n'));
  Async := TAsyncAppender.Create('async', 4);
  Async.AddTarget(Behind);
  Logger := Repository.GetLogger('shop');
  Logger.AddAppender(Async);
  Behind.Gate.Lock();
  Logger.Info('zero');
  WaitUntilEntered(Behind, 1);
  Pusher := TPusher.Create(True);
  Pusher.Logger := Logger;
  Pusher.Prefix := 'n';
  Pusher.Count := 6;
  Pusher.Start();
  { four enter the queue, at the fifth the thread that logs waits }
  Round := 0;
  while (Async.Waits < 1) and (Round < 5000) do
  begin
    usleep(1000);
    Round := Round + 1;
  end;
  AssertEquals(1, Int(Async.Waits));
  AssertEquals(0, Behind.SeenCount());
  Behind.Gate.Unlock();
  Pusher.WaitFor();
  Async.Flush();
  AssertEquals('zero|n1|n2|n3|n4|n5|n6|', Behind.Seen());
  AssertEquals(0, Int(Async.Discarded));
  Repository.CloseAll();
end;

procedure TLogkitAsyncTests.TestCloseWritesWhatWaits;
var
  Repository: TLogRepository;
  Files: TFileAppender;
  Async: TAsyncAppender;
  Logger: TLogger;
  Written: TList<String>;
  Index: Int;
begin
  Repository := TLogRepository.Create();
  Files := TFileAppender.Create('file', FFolder + '/close.log', TPatternLayout.Create('%m%n'));
  Async := TAsyncAppender.Create('async', 5000);
  Async.AddTarget(Files);
  Logger := Repository.GetLogger('shop');
  Logger.AddAppender(Async);
  for Index := 1 to 3000 do
    Logger.Info('line ' + IntToStr(Index));
  { at once: whatever is still in the queue is written before Close returns }
  Repository.CloseAll();
  Written := Lines('close.log');
  AssertEquals(3000, Written.Count);
  AssertEquals('line 1', Written[0]);
  AssertEquals('line 3000', Written[2999]);
  AssertEquals(3000, Int(Files.Written));
  { after Close there is no queue: the line goes straight to the file }
  Logger.Info('after');
  Written := Lines('close.log');
  AssertEquals(3001, Written.Count);
  AssertEquals('after', Written[3000]);
  { closing twice, flushing when closed, an appender never used: nothing happens }
  Async.Close();
  Async.Flush();
  Async := TAsyncAppender.Create('unused', 0);
  AssertEquals(1, Async.Capacity);
  Async.Flush();
  Async.Close();
  Files.Close();
end;

procedure TLogkitAsyncTests.TestManyThreadsThroughTheQueue;
const
  ThreadCount = 8;
  LinesEach = 500;
var
  Repository: TLogRepository;
  Files: TFileAppender;
  Async: TAsyncAppender;
  Pushers: TList<TPusher>;
  Pusher: TPusher;
  Written: TList<String>;
  Last: TList<Int>;
  Index, Colon, Thread, Number, OutOfOrder: Int;
begin
  Repository := TLogRepository.Create();
  Files := TFileAppender.Create('file', FFolder + '/threads.log', TPatternLayout.Create('%m%n'));
  Async := TAsyncAppender.Create('async', 64);
  Async.AddTarget(Files);
  Repository.GetLogger('load').AddAppender(Async);
  Pushers := TList<TPusher>.Create();
  for Index := 1 to ThreadCount do
  begin
    Pusher := TPusher.Create(True);
    Pusher.Logger := Repository.GetLogger('load.t' + IntToStr(Index));
    Pusher.Prefix := IntToStr(Index) + ':';
    Pusher.Count := LinesEach;
    Pushers.Add(Pusher);
  end;
  for Index := 0 to Pushers.Count - 1 do
    Pushers[Index].Start();
  for Index := 0 to Pushers.Count - 1 do
    Pushers[Index].WaitFor();
  Repository.CloseAll();
  Written := Lines('threads.log');
  AssertEquals(ThreadCount * LinesEach, Written.Count);
  { every line whole, and those of a thread in the order it logged them }
  Last := TList<Int>.Create();
  for Index := 0 to ThreadCount do
    Last.Add(0);
  OutOfOrder := 0;
  for Index := 0 to Written.Count - 1 do
  begin
    Colon := Pos(':', Written[Index]);
    Thread := StrToIntDef(Copy(Written[Index], 0, Colon), 0);
    Number := StrToIntDef(Copy(Written[Index], Colon + 1, Length(Written[Index]) - Colon - 1), 0);
    if (Thread < 1) or (Thread > ThreadCount) or (Number <> Last[Thread] + 1) then
      OutOfOrder := OutOfOrder + 1
    else
      Last[Thread] := Number;
  end;
  AssertEquals(0, OutOfOrder);
  AssertEquals(0, Int(Async.Discarded));
  AssertEquals(ThreadCount * LinesEach, Int(Async.Written));
  { the queue is smaller than what eight threads give it: someone waited, or the thread kept up }
  AssertTrue(Async.Highest <= 64);
end;

procedure TLogkitAsyncTests.TestAsyncFromAConfiguration;
const
  FileKeys = 'appender.file.type = File' + #10;
var
  Repository: TLogRepository;
  All, Behind: TList<TLogAppender>;
  Async: TAsyncAppender;
  Written: TList<String>;
  Named: string;
begin
  Named := FileKeys + 'appender.file.fileName = ' + FFolder + '/configured.log' + #10
    + 'appender.file.layout.pattern = %p %m%n' + #10;
  Repository := TLogRepository.Create();
  { the queue is declared before what it stands in front of: the order does not matter }
  LogConfigure(Repository,
    'appender.queue.type = Async' + #10
    + 'appender.queue.appenderRef.a.ref = file' + #10
    + 'appender.queue.bufferSize = 16' + #10
    + 'appender.queue.blocking = false' + #10
    + 'appender.queue.filter.threshold.level = warn' + #10
    + Named
    + 'rootLogger = info, queue' + #10);
  All := Repository.Root().Appenders();
  AssertEquals(1, All.Count);
  AssertTrue(All[0] is TAsyncAppender);
  Async := TAsyncAppender(All[0]);
  AssertEquals(16, Async.Capacity);
  AssertFalse(Async.Blocking);
  Behind := Async.Targets();
  AssertEquals(1, Behind.Count);
  AssertTrue(Behind[0] is TFileAppender);
  Repository.GetLogger('shop').Info('too low for the queue');
  Repository.GetLogger('shop').Warn('through the queue');
  { another configuration: the queue of before is closed, and with it what waited is written }
  LogConfigure(Repository, Named + 'rootLogger = info, file' + #10);
  Repository.GetLogger('shop').Info('straight');
  Repository.CloseAll();
  Written := Lines('configured.log');
  AssertEquals(2, Written.Count);
  AssertEquals('WARN through the queue', Written[0]);
  AssertEquals('INFO straight', Written[1]);
  { defaults, and what is refused }
  LogConfigure(Repository, 'appender.queue.type = Async' + #10 + 'appender.queue.appenderRef.a.ref = file' + #10
    + Named + 'rootLogger = info, queue' + #10);
  Async := TAsyncAppender(Repository.Root().Appenders()[0]);
  AssertEquals(1024, Async.Capacity);
  AssertTrue(Async.Blocking);
  Repository.CloseAll();
  AssertEquals('1 the Async appender q has nothing behind it (appender.q.appenderRef.a.ref = name of an appender)',
    Problem('appender.q.type = Async'));
  AssertEquals('2 behind an Async appender goes an appender that writes (Console, File, RollingFile, Memory, SMTP): there is none called nobody',
    Problem('appender.q.type = Async' + #10 + 'appender.q.appenderRef.a.ref = nobody'));
  AssertEquals('5 an Async appender cannot stand in front of another: first',
    Problem('appender.c.type = Console' + #10 + 'appender.first.type = Async' + #10 + 'appender.first.appenderRef.a.ref = c' + #10
      + 'appender.second.type = Async' + #10 + 'appender.second.appenderRef.a.ref = first'));
  AssertEquals('3 blocking is true or false',
    Problem('appender.c.type = Console' + #10 + 'appender.q.type = Async' + #10 + 'appender.q.blocking = maybe' + #10 + 'appender.q.appenderRef.a.ref = c'));
  AssertEquals('3 not a number from 1: 0',
    Problem('appender.c.type = Console' + #10 + 'appender.q.type = Async' + #10 + 'appender.q.bufferSize = 0' + #10 + 'appender.q.appenderRef.a.ref = c'));
  AssertEquals('4 unknown key: appender.q.layout.pattern',
    Problem('appender.c.type = Console' + #10 + 'appender.q.type = Async' + #10 + 'appender.q.appenderRef.a.ref = c' + #10 + 'appender.q.layout.pattern = %m%n'));
  AssertEquals('3 an appenderRef is written appender.q.appenderRef.a.ref = name of the appender',
    Problem('appender.c.type = Console' + #10 + 'appender.q.type = Async' + #10 + 'appender.q.appenderRef.a = c'));
end;

initialization
  RegisterTest(TLogkitAsyncTests);

end.
