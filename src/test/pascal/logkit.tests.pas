{ Levels, the hierarchy of loggers, appenders and the pattern layout. The moments are fixed and
  written with a fixed offset, so the texts are the same on every machine. }
unit logkit.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Generics.Collections, DateUtils, IO.Files,
  logkit.event, logkit.layout, logkit.appender, logkit.logger;

type
  TLogkitTests = class(TTestCase)
  private
    FFolder: string;
    function NewEvent(Level: TLogLevel; const LoggerName, Message: string): TLogEvent;
    function Shown(const Pattern: string; Event: TLogEvent): string;
    function PatternProblem(const Pattern: string): string;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestLevels;
    procedure TestPatternLayout;
    procedure TestMoments;
    procedure TestWidthsAndNames;
    procedure TestContextAndErrors;
    procedure TestSanitize;
    procedure TestBadPatterns;
    procedure TestHierarchy;
    procedure TestInheritedLevels;
    procedure TestAppendersAndAdditivity;
    procedure TestThreshold;
    procedure TestLoggingAnException;
    procedure TestFileAppender;
    procedure TestMemoryAppenderKeepsTheLast;
    procedure TestReset;
  end;

implementation

function ReadText(const FileName: string): string;
begin
  Result := ReadFile(FileName);
end;

procedure TLogkitTests.SetUp;
begin
  FFolder := ExcludeTrailingPathDelimiter(GetTempDir()) + '/logkit-' + IntToStr(GetProcessID());
  ForceDirectories(FFolder);
end;

procedure TLogkitTests.TearDown;
begin
  DeleteTree(FFolder);
end;

{ 2026-12-22 11:05:09.102 UTC }
function TLogkitTests.NewEvent(Level: TLogLevel; const LoggerName, Message: string): TLogEvent;
begin
  Result := TLogEvent.Create();
  Result.Level := Level;
  Result.LoggerName := LoggerName;
  Result.Message := Message;
  Result.Moment := MakeInstantUnixMillis(Int64(1797937509) * 1000 + 102);
  Result.ErrorClass := '';
  Result.ErrorMessage := '';
  Result.ContextKeys := nil;
  Result.ContextValues := nil;
end;

function TLogkitTests.Shown(const Pattern: string; Event: TLogEvent): string;
var
  Layout: TPatternLayout;
begin
  Layout := TPatternLayout.Create(Pattern);
  Layout.LocalTime := False;
  Layout.Offset := MakeOffset(1, 0);
  Result := Layout.Format(Event);
end;

function TLogkitTests.PatternProblem(const Pattern: string): string;
begin
  Result := 'accepted';
  try
    TPatternLayout.Create(Pattern);
  except
    on E: ELogPattern do
      Result := IntToStr(E.Position) + ' ' + E.Message;
  end;
end;

procedure TLogkitTests.TestLevels;
var
  Level: TLogLevel;
begin
  AssertEquals('TRACE DEBUG INFO WARN ERROR FATAL OFF', LogLevelName(llTrace) + ' ' + LogLevelName(llDebug) + ' '
    + LogLevelName(llInfo) + ' ' + LogLevelName(llWarn) + ' ' + LogLevelName(llError) + ' ' + LogLevelName(llFatal) + ' '
    + LogLevelName(llOff));
  AssertTrue(LogParseLevel(' debug ', Level));
  AssertEquals('DEBUG', LogLevelName(Level));
  AssertTrue(LogParseLevel('Warning', Level));
  AssertEquals('WARN', LogLevelName(Level));
  AssertTrue(LogParseLevel('ALL', Level));
  AssertEquals('TRACE', LogLevelName(Level));
  AssertTrue(LogParseLevel('off', Level));
  AssertEquals('OFF', LogLevelName(Level));
  AssertFalse(LogParseLevel('verbose', Level));
  AssertFalse(LogParseLevel('', Level));
  AssertTrue(Ord(llTrace) < Ord(llDebug));
  AssertTrue(Ord(llFatal) < Ord(llOff));
end;

procedure TLogkitTests.TestPatternLayout;
var
  Event: TLogEvent;
begin
  Event := NewEvent(llWarn, 'shop.orders', 'basket is empty');
  AssertEquals('2026-12-22 12:05:09,102 WARN  shop.orders - basket is empty' + #10, Shown(LogDefaultPattern, Event));
  AssertEquals('basket is empty', Shown('%m', Event));
  AssertEquals('[WARN] basket is empty (shop.orders)' + #10, Shown('[%level] %msg (%logger)%n', Event));
  AssertEquals('100% WARN', Shown('100%% %p', Event));
  AssertEquals('', Shown('', Event));
  AssertEquals('no conversions', Shown('no conversions', Event));
  { the base layout: the message and an end of line }
  AssertEquals('basket is empty' + #10, TLogLayout.Create().Format(Event));
end;

procedure TLogkitTests.TestMoments;
var
  Event: TLogEvent;
  Layout: TPatternLayout;
begin
  Event := NewEvent(llInfo, 'a', 'm');
  AssertEquals('2026-12-22 12:05:09,102', Shown('%d', Event));
  AssertEquals('2026-12-22 12:05:09,102', Shown('%d{DEFAULT}', Event));
  AssertEquals('2026-12-22T12:05:09,102', Shown('%d{ISO8601}', Event));
  AssertEquals('22/12/2026 12.05', Shown('%d{dd/MM/yyyy HH.mm}', Event));
  AssertEquals('2026-12-22T12:05:09.102+01:00', Shown('%d{yyyy-MM-ddTHH:mm:ss.SSSXXX}', Event));
  AssertEquals('12:05:09 and 12:05', Shown('%d{HH:mm:ss} and %date{HH:mm}', Event));
  { universal time, and an offset that changes the day }
  Layout := TPatternLayout.Create('%d{yyyy-MM-dd HH:mm:ssXXX}');
  Layout.LocalTime := False;
  AssertEquals('2026-12-22 11:05:09+00:00', Layout.Format(Event));
  Layout.Offset := MakeOffset(-12, 0);
  AssertEquals('2026-12-21 23:05:09-12:00', Layout.Format(Event));
  { the time of the place: whatever it is, it has this shape }
  Layout.LocalTime := True;
  AssertEquals(25, Length(Layout.Format(Event)));
  AssertEquals('2026-12-22 12:05:09,102', LogFormatMoment(LogDefaultDateFormat, Event.Moment, MakeOffset(1, 0)));
end;

procedure TLogkitTests.TestWidthsAndNames;
var
  Event: TLogEvent;
begin
  Event := NewEvent(llInfo, 'shop.orders.payment', 'paid');
  AssertEquals('[INFO ]', Shown('[%-5p]', Event));
  AssertEquals('[ INFO]', Shown('[%5p]', Event));
  AssertEquals('[INFO]', Shown('[%3p]', Event));
  { too long: the beginning goes, as in log4j }
  AssertEquals('[payment]', Shown('[%.7c]', Event));
  AssertEquals('[   aid]', Shown('[%6.3m]', Event));
  AssertEquals('[aid   ]', Shown('[%-6.3m]', Event));
  AssertEquals('payment', Shown('%c{1}', Event));
  AssertEquals('orders.payment', Shown('%c{2}', Event));
  AssertEquals('shop.orders.payment', Shown('%c{3}', Event));
  AssertEquals('shop.orders.payment', Shown('%c{9}', Event));
  AssertEquals('[payment   ]', Shown('[%-10logger{1}]', Event));
end;

procedure TLogkitTests.TestContextAndErrors;
var
  Event: TLogEvent;
begin
  Event := NewEvent(llError, 'shop', 'no stock');
  AssertEquals('[] no stock', Shown('[%X{request}] %m', Event));
  AssertEquals('[] no stock', Shown('[%X] %m', Event));
  AssertEquals('no stock|', Shown('%m|%ex', Event));
  Event.ContextKeys := TList<String>.Create();
  Event.ContextValues := TList<String>.Create();
  Event.ContextKeys.Add('request');
  Event.ContextValues.Add('7f3a');
  Event.ContextKeys.Add('user');
  Event.ContextValues.Add('ada');
  AssertEquals('7f3a', Event.ContextValue('request'));
  AssertEquals('', Event.ContextValue('Request'));
  AssertEquals('[7f3a] [ada] [] no stock', Shown('[%X{request}] [%X{user}] [%X{other}] %m', Event));
  AssertEquals('{request=7f3a, user=ada}', Shown('{%X}', Event));
  { the exception: where the pattern says, or at the end of the line when it does not say }
  Event.ErrorClass := 'EDbError';
  Event.ErrorMessage := 'database is locked';
  AssertTrue(Event.HasError());
  AssertEquals('no stock <EDbError: database is locked>', Shown('%m <%ex>', Event));
  AssertEquals('no stock <EDbError: database is locked>', Shown('%m <%throwable>', Event));
  AssertEquals('ERROR no stock EDbError: database is locked' + #10, Shown('%p %m%n', Event));
  AssertEquals('ERROR no stock EDbError: database is locked', Shown('%p %m', Event));
  Event.ErrorClass := '';
  AssertEquals('no stock database is locked', Shown('%m', Event));
  Event.ErrorClass := 'EDbError';
  Event.ErrorMessage := '';
  AssertEquals('no stock EDbError', Shown('%m', Event));
end;

procedure TLogkitTests.TestSanitize;
var
  Event: TLogEvent;
  Layout: TPatternLayout;
begin
  { what comes from outside cannot start a line of its own }
  Event := NewEvent(llInfo, 'access', 'GET /a' + #13 + #10 + '2026-12-22 00:00:00,000 FATAL forged' + #9 + 'x' + #127);
  Event.ErrorClass := 'E';
  Event.ErrorMessage := 'two' + #10 + 'lines';
  Event.ContextKeys := TList<String>.Create();
  Event.ContextValues := TList<String>.Create();
  Event.ContextKeys.Add('agent');
  Event.ContextValues.Add('curl' + #10 + 'x');
  AssertEquals('GET /a??2026-12-22 00:00:00,000 FATAL forged?x? [curl?x] E: two?lines' + #10, Shown('%m [%X{agent}] %ex%n', Event));
  AssertEquals('GET /a??2026-12-22 00:00:00,000 FATAL forged?x? E: two?lines' + #10, Shown('%m%n', Event));
  AssertEquals('àè€', LogSanitize('àè€'));
  AssertEquals('', LogSanitize(''));
  Layout := TPatternLayout.Create('%ex');
  Layout.Sanitize := False;
  AssertEquals('E: two' + #10 + 'lines', Layout.Format(Event));
end;

procedure TLogkitTests.TestBadPatterns;
begin
  AssertEquals('accepted', PatternProblem('%d{HH:mm} %-5p %c{1} %X{a} %m %ex%n %%'));
  AssertEquals('3 pattern, position 3: a % with nothing after it', PatternProblem('%m %'));
  AssertEquals('0 pattern, position 0: unknown conversion %q', PatternProblem('%q'));
  AssertEquals('3 pattern, position 3: unknown conversion %thread', PatternProblem('%m %thread'));
  AssertEquals('2 pattern, position 2: a brace that is not closed', PatternProblem('%d{HH:mm'));
  AssertEquals('0 pattern, position 0: a % that is not followed by a name', PatternProblem('% m'));
  AssertEquals('0 pattern, position 0: a % that is not followed by a name', PatternProblem('%-5'));
  AssertEquals('0 pattern, position 0: %c{n} wants a number from 1', PatternProblem('%c{0}'));
  AssertEquals('0 pattern, position 0: %c{n} wants a number from 1', PatternProblem('%c{short}'));
  AssertEquals('0 pattern, position 0: a width out of range', PatternProblem('%5000m'));
end;

procedure TLogkitTests.TestHierarchy;
var
  Repository: TLogRepository;
  Payment, Orders, Shop, Other: TLogger;
begin
  Repository := TLogRepository.Create();
  AssertEquals('root', Repository.Root().Name);
  AssertTrue(Repository.GetLogger('') = Repository.Root());
  AssertTrue(Repository.GetLogger(' ROOT ') = Repository.Root());
  AssertTrue(Repository.Root().Parent() = nil);
  { the grandchild first: its parent is the root until someone closer is born }
  Payment := Repository.GetLogger('shop.orders.payment');
  AssertTrue(Payment.Parent() = Repository.Root());
  AssertTrue(Repository.GetLogger('shop.orders.payment') = Payment);
  AssertTrue(Repository.GetLogger(' shop.orders.payment ') = Payment);
  Shop := Repository.GetLogger('shop');
  AssertTrue(Payment.Parent() = Shop);
  AssertTrue(Shop.Parent() = Repository.Root());
  Orders := Repository.GetLogger('shop.orders');
  AssertTrue(Payment.Parent() = Orders);
  AssertTrue(Orders.Parent() = Shop);
  { a name that only begins the same way is not a relative; names keep their case }
  Other := Repository.GetLogger('shopping');
  AssertTrue(Other.Parent() = Repository.Root());
  AssertTrue(Repository.GetLogger('shop.ordersold').Parent() = Shop);
  AssertTrue(Repository.GetLogger('Shop') <> Shop);
  AssertEquals(6, Repository.LoggerNames().Count);
  AssertEquals('shop.orders.payment', Repository.LoggerNames()[0]);
  { the repository of the program is another one }
  AssertTrue(GetLogger('logkit.tests.hierarchy') <> Repository.GetLogger('logkit.tests.hierarchy'));
  AssertTrue(GetLogger('logkit.tests.hierarchy') = LogRepository().GetLogger('logkit.tests.hierarchy'));
  AssertTrue(RootLogger() = LogRepository().Root());
end;

procedure TLogkitTests.TestInheritedLevels;
var
  Repository: TLogRepository;
  Payment, Orders, Shop: TLogger;
begin
  Repository := TLogRepository.Create();
  Payment := Repository.GetLogger('shop.orders.payment');
  { the root starts at INFO }
  AssertEquals('INFO', LogLevelName(Payment.Level()));
  AssertFalse(Payment.HasOwnLevel());
  AssertFalse(Payment.IsDebugEnabled());
  AssertTrue(Payment.IsInfoEnabled());
  AssertTrue(Payment.IsEnabled(llFatal));
  AssertFalse(Payment.IsEnabled(llOff));
  Repository.Root().SetLevel(llError);
  AssertEquals('ERROR', LogLevelName(Payment.Level()));
  AssertFalse(Payment.IsInfoEnabled());
  { a level set on a logger born later, in between }
  Shop := Repository.GetLogger('shop');
  Shop.SetLevel(llDebug);
  AssertEquals('DEBUG', LogLevelName(Payment.Level()));
  AssertTrue(Payment.IsDebugEnabled());
  AssertFalse(Payment.IsTraceEnabled());
  Orders := Repository.GetLogger('shop.orders');
  AssertEquals('DEBUG', LogLevelName(Orders.Level()));
  Orders.SetLevel(llOff);
  AssertEquals('OFF', LogLevelName(Payment.Level()));
  AssertFalse(Payment.IsEnabled(llFatal));
  Payment.SetLevel(llTrace);
  AssertTrue(Payment.IsTraceEnabled());
  AssertTrue(Payment.HasOwnLevel());
  AssertEquals('DEBUG', LogLevelName(Shop.Level()));
  AssertEquals('ERROR', LogLevelName(Repository.GetLogger('elsewhere').Level()));
  Payment.InheritLevel();
  Orders.InheritLevel();
  AssertEquals('DEBUG', LogLevelName(Payment.Level()));
  Shop.InheritLevel();
  AssertEquals('ERROR', LogLevelName(Payment.Level()));
  Repository.Root().InheritLevel();
  AssertEquals('INFO', LogLevelName(Payment.Level()));
end;

procedure TLogkitTests.TestAppendersAndAdditivity;
var
  Repository: TLogRepository;
  Everything, OrdersOnly: TMemoryAppender;
  Orders, Payment, Mail: TLogger;
begin
  Repository := TLogRepository.Create();
  Everything := TMemoryAppender.Create('everything', TPatternLayout.Create('%p %c %m%n'));
  OrdersOnly := TMemoryAppender.Create('orders', TPatternLayout.Create('%c{1}: %m%n'));
  Orders := Repository.GetLogger('shop.orders');
  Payment := Repository.GetLogger('shop.orders.payment');
  Mail := Repository.GetLogger('shop.mail');
  { nothing configured: nothing written, nothing fails }
  Payment.Error('lost');
  Repository.Root().AddAppender(Everything);
  Repository.Root().AddAppender(Everything);
  Orders.AddAppender(OrdersOnly);
  Orders.AddAppender(nil);
  AssertEquals(1, Repository.Root().Appenders().Count);
  AssertEquals(1, Orders.Appenders().Count);
  Payment.Info('paid');
  Payment.Debug('not wanted');
  Mail.Warn('relay is slow');
  Orders.Log(llFatal, 'no stock');
  Orders.Log(llOff, 'never');
  AssertEquals('INFO shop.orders.payment paid' + #10 + 'WARN shop.mail relay is slow' + #10 + 'FATAL shop.orders no stock' + #10,
    Everything.Text());
  AssertEquals('payment: paid' + #10 + 'orders: no stock' + #10, OrdersOnly.Text());
  AssertEquals(3, Int(Everything.Written));
  AssertEquals(0, Int(Everything.Failures));
  { not additive: what is under shop.orders stays with its own appender }
  AssertTrue(Orders.Additive());
  Orders.SetAdditive(False);
  Everything.Clear();
  OrdersOnly.Clear();
  Payment.Trace('t');
  Payment.SetLevel(llTrace);
  Payment.Trace('step');
  Payment.Error('refused');
  Mail.Info('sent');
  AssertEquals('INFO shop.mail sent' + #10, Everything.Text());
  AssertEquals('payment: step' + #10 + 'payment: refused' + #10, OrdersOnly.Text());
  Orders.RemoveAppenders();
  Payment.Fatal('nowhere');
  AssertEquals(2, OrdersOnly.Count());
  AssertEquals(1, Everything.Count());
  { with values attached }
  Orders.SetAdditive(True);
  Everything.Clear();
  Payment.LogWith(llInfo, 'with context', nil, TList<String>.Create(), nil);
  AssertEquals('INFO shop.orders.payment with context' + #10, Everything.Text());
end;

procedure TLogkitTests.TestThreshold;
var
  Repository: TLogRepository;
  All, Serious: TMemoryAppender;
  Logger: TLogger;
begin
  Repository := TLogRepository.Create();
  All := TMemoryAppender.Create('all', TPatternLayout.Create('%p%n'));
  Serious := TMemoryAppender.Create('serious', TPatternLayout.Create('%p%n'));
  Serious.Threshold := llError;
  Repository.Root().AddAppender(All);
  Repository.Root().AddAppender(Serious);
  Repository.Root().SetLevel(llTrace);
  Logger := Repository.GetLogger('any');
  Logger.Trace('1');
  Logger.Debug('2');
  Logger.Info('3');
  Logger.Warn('4');
  Logger.Error('5');
  Logger.Fatal('6');
  AssertEquals('TRACE' + #10 + 'DEBUG' + #10 + 'INFO' + #10 + 'WARN' + #10 + 'ERROR' + #10 + 'FATAL' + #10, All.Text());
  AssertEquals('ERROR' + #10 + 'FATAL' + #10, Serious.Text());
  Serious.Threshold := llOff;
  Logger.Fatal('7');
  AssertEquals(2, Serious.Count());
  AssertEquals(7, All.Count());
end;

procedure TLogkitTests.TestLoggingAnException;
var
  Repository: TLogRepository;
  Memory: TMemoryAppender;
  Logger: TLogger;
  Keys, Values: TList<String>;
begin
  Repository := TLogRepository.Create();
  Memory := TMemoryAppender.Create('memory', TPatternLayout.Create('%p %m [%X{request}]%n'));
  Repository.Root().AddAppender(Memory);
  Logger := Repository.GetLogger('shop');
  Keys := TList<String>.Create();
  Values := TList<String>.Create();
  Keys.Add('request');
  Values.Add('7f3a');
  try
    raise ELogPattern.CreateAt('something broke', 4);
  except
    on E: Exception do
    begin
      Logger.LogError(llError, 'could not save', E);
      Logger.LogWith(llWarn, 'again', E, Keys, Values);
      Logger.LogError(llDebug, 'not wanted', E);
    end;
  end;
  Logger.LogError(llError, 'no exception', nil);
  AssertEquals('ERROR could not save [] ELogPattern: pattern, position 4: something broke' + #10
    + 'WARN again [7f3a] ELogPattern: pattern, position 4: something broke' + #10
    + 'ERROR no exception []' + #10, Memory.Text());
end;

procedure TLogkitTests.TestFileAppender;
var
  Repository: TLogRepository;
  Appender: TFileAppender;
  Logger: TLogger;
  FileName, Refused: string;
begin
  Repository := TLogRepository.Create();
  FileName := FFolder + '/site.log';
  Appender := TFileAppender.Create('file', FileName, TPatternLayout.Create('%p %m%n'));
  AssertEquals(FileName, Appender.FileName);
  AssertEquals('file', Appender.Name);
  Repository.Root().AddAppender(Appender);
  Logger := Repository.GetLogger('site');
  Logger.Info('one');
  Logger.Warn('two');
  { each event is on the disk as soon as it is logged }
  AssertEquals('INFO one' + #10 + 'WARN two' + #10, ReadText(FileName));
  { another program moves the file away (logrotate): what is written goes on to the old file
    until the appender is told to reopen }
  MovePath(FileName, FileName + '.1');
  Logger.Info('three');
  AssertEquals('INFO one' + #10 + 'WARN two' + #10 + 'INFO three' + #10, ReadText(FileName + '.1'));
  Repository.ReopenAll();
  Logger.Info('four');
  AssertEquals('INFO four' + #10, ReadText(FileName));
  { closed: the next event opens it again, and adds }
  Repository.CloseAll();
  Logger.Info('five');
  AssertEquals('INFO four' + #10 + 'INFO five' + #10, ReadText(FileName));
  AssertEquals(5, Int(Appender.Written));
  { a second appender on the same file adds to it too }
  TFileAppender.Create('again', FileName, TPatternLayout.Create('%m%n')).Append(NewEvent(llInfo, 'x', 'six'));
  AssertEquals('INFO four' + #10 + 'INFO five' + #10 + 'six' + #10, ReadText(FileName));
  { a file that cannot be opened is said at once, with its name }
  Refused := '';
  try
    TFileAppender.Create('nowhere', FFolder + '/missing/folder/site.log', nil);
  except
    on E: ELogFile do
      Refused := E.FileName;
  end;
  AssertEquals(FFolder + '/missing/folder/site.log', Refused);
  { a folder that disappears afterwards: the events are counted as lost, the program goes on }
  ForceDirectories(FFolder + '/going');
  Appender := TFileAppender.Create('going', FFolder + '/going/site.log', nil);
  Appender.Close();
  DeleteTree(FFolder + '/going');
  Appender.Append(NewEvent(llInfo, 'x', 'lost'));
  AssertEquals(1, Int(Appender.Failures));
  AssertEquals(0, Int(Appender.Written));
end;

procedure TLogkitTests.TestMemoryAppenderKeepsTheLast;
var
  Memory: TMemoryAppender;
  Index: Int;
  Copied: TList<String>;
begin
  Memory := TMemoryAppender.Create('memory', TPatternLayout.Create('%m'));
  Memory.MaxLines := 3;
  for Index := 1 to 5 do
    Memory.Append(NewEvent(llInfo, 'x', IntToStr(Index)));
  AssertEquals('345', Memory.Text());
  Copied := Memory.Lines();
  Memory.Clear();
  AssertEquals(3, Copied.Count);
  AssertEquals(0, Memory.Count());
  { no layout given: the default pattern }
  Memory := TMemoryAppender.Create('default', nil);
  Memory.Append(NewEvent(llInfo, 'x', 'hello'));
  AssertTrue(Memory.Text(), Pos(' INFO  x - hello' + #10, Memory.Text()) = 23);
end;

procedure TLogkitTests.TestReset;
var
  Repository: TLogRepository;
  Memory: TMemoryAppender;
  Appender: TFileAppender;
  Logger: TLogger;
begin
  Repository := TLogRepository.Create();
  Memory := TMemoryAppender.Create('memory', TPatternLayout.Create('%m%n'));
  Appender := TFileAppender.Create('file', FFolder + '/reset.log', TPatternLayout.Create('%m%n'));
  Logger := Repository.GetLogger('shop.orders');
  Logger.SetLevel(llTrace);
  Logger.SetAdditive(False);
  Logger.AddAppender(Memory);
  Repository.Root().AddAppender(Appender);
  Repository.Root().AddAppender(Memory);
  Repository.Root().SetLevel(llFatal);
  Repository.Reset();
  { whoever held the logger still has it, as it was at the start }
  AssertTrue(Repository.GetLogger('shop.orders') = Logger);
  AssertEquals('INFO', LogLevelName(Logger.Level()));
  AssertFalse(Logger.HasOwnLevel());
  AssertTrue(Logger.Additive());
  AssertEquals(0, Logger.Appenders().Count);
  AssertEquals(0, Repository.Root().Appenders().Count);
  Logger.Fatal('nowhere');
  AssertEquals(0, Memory.Count());
  AssertEquals(0, Int(FileSize(FFolder + '/reset.log')));
end;

initialization
  RegisterTest(TLogkitTests);

end.
