(* The layout of syslog messages, and the Syslog appender of a configuration. *)
unit logkit.syslog.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Generics.Collections, DateUtils, Net.Sockets,
  logkit.event, logkit.layout, logkit.appender, logkit.socket, logkit.syslog, logkit.logger, logkit.config;

type
  TLogkitSyslogTests = class(TTestCase)
  private
    function NewEvent(Level: TLogLevel; const Message: string): TLogEvent;
    function NewLayout(Rfc5424: Boolean): TSyslogLayout;
    function Problem(const Text: string): string;
  published
    procedure TestRfc5424;
    procedure TestTheContextAsStructuredData;
    procedure TestBsd;
    procedure TestFacilitiesAndSeverities;
    procedure TestSyslogFromAConfiguration;
  end;

implementation

{ 2026-12-22 11:05:09.102 UTC }
function TLogkitSyslogTests.NewEvent(Level: TLogLevel; const Message: string): TLogEvent;
begin
  Result := TLogEvent.Create();
  Result.Level := Level;
  Result.LoggerName := 'shop.orders';
  Result.Message := Message;
  Result.Moment := MakeInstantUnixMillis(Int64(1797937509) * 1000 + 102);
  Result.ErrorClass := '';
  Result.ErrorMessage := '';
  Result.ContextKeys := nil;
  Result.ContextValues := nil;
end;

function TLogkitSyslogTests.NewLayout(Rfc5424: Boolean): TSyslogLayout;
begin
  Result := TSyslogLayout.Create(Rfc5424);
  Result.LocalTime := False;
  Result.Offset := MakeOffset(0, 0);
  Result.HostName := 'web1';
  Result.AppName := 'shop';
  Result.ProcessId := '4242';
  Result.IncludeLogger := False;
end;

function TLogkitSyslogTests.Problem(const Text: string): string;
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

procedure TLogkitSyslogTests.TestRfc5424;
var
  Layout: TSyslogLayout;
  Event: TLogEvent;
begin
  Layout := NewLayout(True);
  { LOCAL0 is 16: 16 * 8 + 6 for INFO }
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - - paid', Layout.Format(NewEvent(llInfo, 'paid')));
  AssertEquals('<131>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - - no', Layout.Format(NewEvent(llError, 'no')));
  { the time of another place }
  Layout.Offset := MakeOffset(1, 0);
  AssertEquals('<134>1 2026-12-22T12:05:09.102+01:00 web1 shop 4242 - - paid', Layout.Format(NewEvent(llInfo, 'paid')));
  Layout.Offset := MakeOffset(0, 0);
  { what is not known is a dash; a header field is visible ASCII, without spaces }
  Layout.AppName := '';
  Layout.ProcessId := '';
  Layout.HostName := 'my web';
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 my_web - - - - paid', Layout.Format(NewEvent(llInfo, 'paid')));
  Layout := NewLayout(True);
  { always one line; the exception follows the message }
  Event := NewEvent(llError, 'first' + #13 + #10 + 'second' + #9 + 'third');
  Event.ErrorClass := 'EDbError';
  Event.ErrorMessage := 'database is' + #10 + 'locked';
  AssertEquals('<131>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - - first  second third EDbError: database is locked',
    Layout.Format(Event));
  { over TCP: an end of line after each message }
  Layout.NewLine := True;
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - - paid' + #10, Layout.Format(NewEvent(llInfo, 'paid')));
  { the machine and the process are filled in by themselves }
  Layout := TSyslogLayout.Create(True);
  AssertTrue(Layout.HostName <> '');
  AssertEquals(IntToStr(GetProcessID()), Layout.ProcessId);
  AssertEquals(LogHostName(), Layout.HostName);
end;

procedure TLogkitSyslogTests.TestTheContextAsStructuredData;
var
  Layout: TSyslogLayout;
  Event: TLogEvent;
begin
  Layout := NewLayout(True);
  Event := NewEvent(llInfo, 'paid');
  Event.ContextKeys := TList<String>.Create();
  Event.ContextValues := TList<String>.Create();
  Event.ContextKeys.Add('request');
  Event.ContextValues.Add('7f3a');
  Event.ContextKeys.Add('who is="it"]');
  Event.ContextValues.Add('ann "the boss" [x] c:\dir' + #10 + 'next');
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - '
    + '[mdc@32473 request="7f3a" who_is__it__="ann \"the boss\" [x\] c:\\dir next"] paid', Layout.Format(Event));
  Layout.ContextId := 'ctx';
  Layout.EnterpriseNumber := 99999;
  Event.ContextKeys.Delete(1);
  Event.ContextValues.Delete(1);
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - [ctx@99999 request="7f3a"] paid', Layout.Format(Event));
  { the logger's name comes first, also when there is no context or it is not wanted }
  Layout.IncludeLogger := True;
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - [ctx@99999 logger="shop.orders" request="7f3a"] paid',
    Layout.Format(Event));
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - [ctx@99999 logger="shop.orders"] paid',
    Layout.Format(NewEvent(llInfo, 'paid')));
  Layout.IncludeContext := False;
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - [ctx@99999 logger="shop.orders"] paid', Layout.Format(Event));
  Layout.IncludeLogger := False;
  AssertEquals('<134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - - paid', Layout.Format(Event));
  { as it is made: with the logger }
  AssertTrue(TSyslogLayout.Create(True).IncludeLogger);
end;

procedure TLogkitSyslogTests.TestBsd;
var
  Layout: TSyslogLayout;
  Event: TLogEvent;
begin
  Layout := NewLayout(False);
  AssertEquals('<134>Dec 22 11:05:09 web1 shop[4242]: paid', Layout.Format(NewEvent(llInfo, 'paid')));
  { a day of one digit has a space in front: twenty days before }
  Event := NewEvent(llWarn, 'low');
  Event.Moment := MakeInstantUnixMillis((Int64(1797937509) - 20 * 24 * 3600) * 1000);
  AssertEquals('<132>Dec  2 11:05:09 web1 shop[4242]: low', Layout.Format(Event));
  { no context in this format; the exception is there }
  Event := NewEvent(llFatal, 'down');
  Event.ContextKeys := TList<String>.Create();
  Event.ContextValues := TList<String>.Create();
  Event.ContextKeys.Add('request');
  Event.ContextValues.Add('7f3a');
  Event.ErrorClass := 'EOut';
  Event.ErrorMessage := 'of memory';
  Layout.Facility := 3;
  AssertEquals('<26>Dec 22 11:05:09 web1 shop[4242]: down EOut: of memory', Layout.Format(Event));
  Layout.ProcessId := '';
  AssertEquals('<30>Dec 22 11:05:09 web1 shop: paid', Layout.Format(NewEvent(llInfo, 'paid')));
  Layout.AppName := '';
  AssertEquals('<30>Dec 22 11:05:09 web1 paid', Layout.Format(NewEvent(llInfo, 'paid')));
  { the logger's name in front of the message }
  Layout := NewLayout(False);
  Layout.IncludeLogger := True;
  AssertEquals('<134>Dec 22 11:05:09 web1 shop[4242]: shop.orders - paid', Layout.Format(NewEvent(llInfo, 'paid')));
end;

procedure TLogkitSyslogTests.TestFacilitiesAndSeverities;
var
  Facility: Int;
begin
  AssertTrue(LogSyslogFacility('kern', Facility));
  AssertEquals(0, Facility);
  AssertTrue(LogSyslogFacility('USER', Facility));
  AssertEquals(1, Facility);
  AssertTrue(LogSyslogFacility(' Daemon ', Facility));
  AssertEquals(3, Facility);
  AssertTrue(LogSyslogFacility('authpriv', Facility));
  AssertEquals(10, Facility);
  AssertTrue(LogSyslogFacility('local0', Facility));
  AssertEquals(16, Facility);
  AssertTrue(LogSyslogFacility('LOCAL7', Facility));
  AssertEquals(23, Facility);
  AssertFalse(LogSyslogFacility('LOCAL8', Facility));
  AssertFalse(LogSyslogFacility('', Facility));
  AssertFalse(LogSyslogFacility('USER MAIL', Facility));
  AssertEquals(7, LogSyslogSeverity(llTrace));
  AssertEquals(7, LogSyslogSeverity(llDebug));
  AssertEquals(6, LogSyslogSeverity(llInfo));
  AssertEquals(4, LogSyslogSeverity(llWarn));
  AssertEquals(3, LogSyslogSeverity(llError));
  AssertEquals(2, LogSyslogSeverity(llFatal));
end;

procedure TLogkitSyslogTests.TestSyslogFromAConfiguration;
const
  Start = 'appender.sys.type = Syslog' + #10 + 'appender.sys.host = 127.0.0.1' + #10;
var
  Receiver, Listener, Accepted: Int;
  Address: TSockAddrIn;
  AddressLength: Int32;
  Port: UInt16;
  Repository: TLogRepository;
  Received: string;
begin
  { a datagram for each message, nothing after it }
  Receiver := Socket(AF_INET, 2, 0);
  FillSockAddr(Address, INADDR_LOOPBACK, 0);
  AssertEquals(0, Bind(Receiver, @Address, 16));
  AddressLength := 16;
  AssertEquals(0, GetSockName(Receiver, @Address, @AddressLength));
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    Start
    + 'appender.sys.port = ' + IntToStr(Ntohs(Address.sin_port)) + #10
    + 'appender.sys.protocol = UDP' + #10
    + 'appender.sys.facility = local3' + #10
    + 'appender.sys.appName = shop' + #10
    + 'appender.sys.hostName = web1' + #10
    + 'appender.sys.mdcId = psp' + #10
    + 'appender.sys.enterpriseNumber = 12345' + #10
    + 'rootLogger = info, sys' + #10);
  Repository.GetLogger('shop.orders').Warn('the shelf is empty');
  Received := RecvString(Receiver, 2000);
  { LOCAL3 is 19: 19 * 8 + 4 }
  AssertEquals('<156>1 ', Copy(Received, 0, 7));
  AssertTrue(EndsStr(' web1 shop ' + IntToStr(GetProcessID()) + ' - [psp@12345 logger="shop.orders"] the shelf is empty', Received));
  Repository.CloseAll();
  CloseSocket(Receiver);

  { over TCP an end of line after each; the old format, without the logger }
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    Start
    + 'appender.sys.port = ' + IntToStr(Port) + #10
    + 'appender.sys.appName = shop' + #10
    + 'appender.sys.hostName = web1' + #10
    + 'appender.sys.format = bsd' + #10
    + 'appender.sys.includeLogger = false' + #10
    + 'rootLogger = info, sys' + #10);
  Repository.GetLogger('shop.orders').Error('one');
  Repository.GetLogger('shop.orders').Info('two');
  Accepted := AcceptConn(Listener);
  Received := RecvString(Accepted, 2000);
  AssertEquals('<131>', Copy(Received, 0, 5));
  AssertTrue(Pos(' web1 shop[' + IntToStr(GetProcessID()) + ']: one' + #10 + '<134>', Received) > 0);
  AssertTrue(EndsStr(']: two' + #10, Received));
  Repository.CloseAll();
  CloseSocket(Accepted);
  CloseSocket(Listener);

  AssertEquals('accepted', Problem(Start + 'appender.sys.port = 514' + #10 + 'appender.sys.protocol = UDP' + #10
    + 'appender.sys.newLine = true' + #10 + 'appender.sys.includeMDC = false' + #10 + 'rootLogger = info, sys' + #10));
  AssertEquals('1 the Syslog appender sys has no port', Problem(Start));
  AssertEquals('4 the format is RFC5424 or BSD', Problem(Start + 'appender.sys.port = 514' + #10 + 'appender.sys.format = RFC3164' + #10));
  AssertEquals('4 not a facility (LOCAL0 to LOCAL7, USER, DAEMON, AUTH…)',
    Problem(Start + 'appender.sys.port = 514' + #10 + 'appender.sys.facility = LOCAL9' + #10));
  AssertEquals('4 true or false, not: yes', Problem(Start + 'appender.sys.port = 514' + #10 + 'appender.sys.newLine = yes' + #10));
  AssertEquals('4 a Syslog appender has its layout: format, facility, appName, not layout.…',
    Problem(Start + 'appender.sys.port = 514' + #10 + 'appender.sys.layout.pattern = %m%n' + #10));
  AssertEquals('4 the protocol is TCP or UDP: TLS is not there yet',
    Problem(Start + 'appender.sys.port = 6514' + #10 + 'appender.sys.protocol = SSL' + #10));
  { a Socket appender does not know the keys of syslog }
  AssertTrue(Pos('facility', Problem('appender.far.type = Socket' + #10 + 'appender.far.host = logs' + #10
    + 'appender.far.port = 514' + #10 + 'appender.far.facility = USER' + #10 + 'rootLogger = info, far' + #10)) > 0);
end;

initialization
  RegisterTest(TLogkitSyslogTests);

end.
