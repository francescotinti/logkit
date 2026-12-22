(* The appender that sends each event to another machine: tried against listeners of this program. *)
unit logkit.socket.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Generics.Collections, DateUtils, Net.Sockets,
  logkit.event, logkit.layout, logkit.appender, logkit.socket, logkit.logger, logkit.config;

type
  TLogkitSocketTests = class(TTestCase)
  private
    function NewEvent(Level: TLogLevel; const Message: string): TLogEvent;
    function NewAppender(Port: Int; Udp: Boolean): TSocketAppender;
    function Problem(const Text: string): string;
  published
    procedure TestTheLinesArrive;
    procedure TestNobodyListening;
    procedure TestTheCollectorComesBack;
    procedure TestACollectorThatDoesNotRead;
    procedure TestDatagrams;
    procedure TestSocketFromAConfiguration;
  end;

implementation

function TLogkitSocketTests.NewEvent(Level: TLogLevel; const Message: string): TLogEvent;
begin
  Result := TLogEvent.Create();
  Result.Level := Level;
  Result.LoggerName := 'shop';
  Result.Message := Message;
  Result.Moment := MakeInstantUnixMillis(Int64(1797937509) * 1000 + 102);
  Result.ErrorClass := '';
  Result.ErrorMessage := '';
  Result.ContextKeys := nil;
  Result.ContextValues := nil;
end;

function TLogkitSocketTests.NewAppender(Port: Int; Udp: Boolean): TSocketAppender;
begin
  Result := TSocketAppender.Create('remote', '127.0.0.1', Port, Udp, TPatternLayout.Create('%p %m%n'));
end;

function TLogkitSocketTests.Problem(const Text: string): string;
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

procedure TLogkitSocketTests.TestTheLinesArrive;
var
  Listener, Accepted: Int;
  Port: UInt16;
  Remote: TSocketAppender;
begin
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  AssertTrue(Listener >= 0);
  Remote := NewAppender(Port, False);
  { creating it does not connect }
  AssertFalse(Remote.Connected());
  AssertEquals(0, Int(Remote.Attempts));
  Remote.Append(NewEvent(llInfo, 'one'));
  Remote.Append(NewEvent(llWarn, 'two'));
  AssertTrue(Remote.Connected());
  Accepted := AcceptConn(Listener);
  AssertEquals('INFO one' + #10 + 'WARN two' + #10, RecvString(Accepted, 1000));
  AssertEquals(2, Int(Remote.Written));
  AssertEquals(0, Int(Remote.Failures));
  AssertEquals(1, Int(Remote.Connections));
  { Reopen (the program was told to open its files again) starts a new connection }
  Remote.Reopen();
  AssertFalse(Remote.Connected());
  Remote.Append(NewEvent(llInfo, 'three'));
  CloseSocket(Accepted);
  Accepted := AcceptConn(Listener);
  AssertEquals('INFO three' + #10, RecvString(Accepted, 1000));
  AssertEquals(2, Int(Remote.Connections));
  Remote.Close();
  AssertFalse(Remote.Connected());
  { the other side sees the end }
  AssertEquals('', RecvString(Accepted, 1000));
  CloseSocket(Accepted);
  CloseSocket(Listener);
end;

procedure TLogkitSocketTests.TestNobodyListening;
var
  Listener: Int;
  Port: UInt16;
  Remote: TSocketAppender;
begin
  { a port that was free a moment ago }
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  CloseSocket(Listener);
  Remote := NewAppender(Port, False);
  Remote.Append(NewEvent(llInfo, 'one'));
  AssertEquals(1, Int(Remote.Failures));
  AssertEquals(1, Int(Remote.Attempts));
  { for five seconds the others fail without trying }
  Remote.Append(NewEvent(llInfo, 'two'));
  Remote.Append(NewEvent(llInfo, 'three'));
  AssertEquals(3, Int(Remote.Failures));
  AssertEquals(1, Int(Remote.Attempts));
  AssertEquals(0, Int(Remote.Written));
  { with no delay, each one tries }
  Remote.ReconnectDelayMs := 0;
  Remote.Reopen();
  Remote.Append(NewEvent(llInfo, 'four'));
  Remote.Append(NewEvent(llInfo, 'five'));
  AssertEquals(3, Int(Remote.Attempts));
  AssertEquals(5, Int(Remote.Failures));
  { a name that is of nobody }
  Remote := TSocketAppender.Create('remote', 'no-such-host.invalid', 514, False, nil);
  Remote.Append(NewEvent(llInfo, 'one'));
  AssertEquals(1, Int(Remote.Failures));
  Remote.Close();
end;

procedure TLogkitSocketTests.TestTheCollectorComesBack;
var
  Listener, Accepted: Int;
  Port: UInt16;
  Remote: TSocketAppender;
begin
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  Remote := NewAppender(Port, False);
  Remote.ReconnectDelayMs := 0;
  Remote.Append(NewEvent(llInfo, 'one'));
  Accepted := AcceptConn(Listener);
  AssertEquals('INFO one' + #10, RecvString(Accepted, 1000));
  { the collector stops }
  CloseSocket(Accepted);
  CloseSocket(Listener);
  Sleep(50);
  Remote.Append(NewEvent(llInfo, 'two'));
  { noticed at the first event after it, not at the second }
  AssertEquals(1, Int(Remote.Failures));
  AssertFalse(Remote.Connected());
  { and starts again on the same port }
  Listener := TcpListen(INADDR_LOOPBACK, Port, 8);
  AssertTrue(Listener >= 0);
  Remote.Append(NewEvent(llInfo, 'three'));
  Accepted := AcceptConn(Listener);
  AssertEquals('INFO three' + #10, RecvString(Accepted, 1000));
  AssertEquals(2, Int(Remote.Written));
  AssertEquals(1, Int(Remote.Failures));
  AssertEquals(2, Int(Remote.Connections));
  Remote.Close();
  CloseSocket(Accepted);
  CloseSocket(Listener);
end;

procedure TLogkitSocketTests.TestACollectorThatDoesNotRead;
var
  Listener, Index: Int;
  Port: UInt16;
  Remote: TSocketAppender;
  Long: TStringBuilder;
  Started, Took: Int64;
begin
  { it accepts (the system does, for it) and never reads: the buffers fill, then sending waits }
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  Remote := NewAppender(Port, False);
  Remote.WriteTimeoutMs := 200;
  Long := TStringBuilder.Create();
  for Index := 1 to 20000 do
    Long.Append('0123456789');
  Started := InstantNow().ToUnixMillis();
  Index := 0;
  while (Remote.Failures = 0) and (Index < 200) do
  begin
    Remote.Append(NewEvent(llInfo, Long.ToString()));
    Index := Index + 1;
  end;
  Took := InstantNow().ToUnixMillis() - Started;
  AssertEquals(1, Int(Remote.Failures));
  AssertTrue(Remote.Written > 0);
  AssertTrue(Took >= 200);
  AssertTrue(Took < 5000);
  AssertFalse(Remote.Connected());
  { and for a while nothing waits again }
  Started := InstantNow().ToUnixMillis();
  Remote.Append(NewEvent(llInfo, 'after'));
  AssertEquals(2, Int(Remote.Failures));
  AssertTrue(InstantNow().ToUnixMillis() - Started < 100);
  Remote.Close();
  CloseSocket(Listener);
end;

procedure TLogkitSocketTests.TestDatagrams;
var
  Receiver: Int;
  Address: TSockAddrIn;
  AddressLength: Int32;
  Remote: TSocketAppender;
  Long: TStringBuilder;
  Index: Int;
  Arrived: string;
begin
  Receiver := Socket(AF_INET, 2, 0);
  AssertTrue(Receiver >= 0);
  FillSockAddr(Address, INADDR_LOOPBACK, 0);
  AssertEquals(0, Bind(Receiver, @Address, 16));
  AddressLength := 16;
  AssertEquals(0, GetSockName(Receiver, @Address, @AddressLength));
  Remote := NewAppender(Ntohs(Address.sin_port), True);
  Remote.Append(NewEvent(llInfo, 'one'));
  Remote.Append(NewEvent(llError, 'two'));
  { one datagram for each event }
  AssertEquals('INFO one' + #10, RecvString(Receiver, 2000));
  AssertEquals('ERROR two' + #10, RecvString(Receiver, 2000));
  AssertEquals(2, Int(Remote.Written));
  { a text that does not fit a datagram }
  Long := TStringBuilder.Create();
  for Index := 1 to 7000 do
    Long.Append('0123456789');
  Remote.Append(NewEvent(llInfo, Long.ToString()));
  AssertEquals(1, Int(Remote.Failures));
  Remote.Append(NewEvent(llInfo, 'three'));
  AssertEquals('INFO three' + #10, RecvString(Receiver, 2000));
  Remote.Close();
  { a name with more than one address ("localhost": ::1 and 127.0.0.1), a receiver on one only:
    at most the first datagram goes to the address where nobody listens }
  Remote := TSocketAppender.Create('remote', 'localhost', Ntohs(Address.sin_port), True, TPatternLayout.Create('%m'));
  Remote.Append(NewEvent(llInfo, 'one'));
  Sleep(50);
  Remote.Append(NewEvent(llInfo, 'two'));
  Remote.Append(NewEvent(llInfo, 'three'));
  Arrived := RecvString(Receiver, 2000) + RecvString(Receiver, 2000);
  AssertTrue((Arrived = 'onetwo') or (Arrived = 'twothree'));
  Remote.Close();
  CloseSocket(Receiver);
end;

procedure TLogkitSocketTests.TestSocketFromAConfiguration;
const
  Start = 'appender.far.type = Socket' + #10;
var
  Listener, Accepted: Int;
  Port: UInt16;
  Repository: TLogRepository;
  Received: string;
begin
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    Start
    + 'appender.far.host = localhost' + #10
    + 'appender.far.port = ' + IntToStr(Port) + #10
    + 'appender.far.protocol = tcp' + #10
    + 'appender.far.connectTimeoutMillis = 500' + #10
    + 'appender.far.writeTimeoutMillis = 500' + #10
    + 'appender.far.reconnectionDelayMillis = 0' + #10
    + 'appender.far.layout.type = JsonLayout' + #10
    + 'rootLogger = info, far' + #10);
  Repository.GetLogger('shop.orders').Warn('the shelf is empty');
  Accepted := AcceptConn(Listener);
  Received := RecvString(Accepted, 2000);
  AssertTrue(Pos('"logger":"shop.orders"', Received) > 0);
  AssertTrue(Pos('"message":"the shelf is empty"', Received) > 0);
  AssertEquals(10, Int(Received[Length(Received) - 1]));
  Repository.CloseAll();
  CloseSocket(Accepted);
  CloseSocket(Listener);

  AssertEquals('accepted', Problem(Start + 'appender.far.host = logs.example.com' + #10 + 'appender.far.port = 514' + #10
    + 'appender.far.protocol = UDP' + #10 + 'rootLogger = info, far' + #10));
  AssertEquals('1 the Socket appender far has no host', Problem(Start + 'appender.far.port = 514' + #10));
  AssertEquals('1 the Socket appender far has no port', Problem(Start + 'appender.far.host = logs' + #10));
  AssertEquals('3 not a number from 1: zero', Problem(Start + 'appender.far.host = logs' + #10 + 'appender.far.port = zero' + #10));
  AssertEquals('3 a port is a number from 1 to 65535',
    Problem(Start + 'appender.far.host = logs' + #10 + 'appender.far.port = 70000' + #10));
  AssertEquals('4 the protocol is TCP or UDP: TLS is not there yet',
    Problem(Start + 'appender.far.host = logs' + #10 + 'appender.far.port = 6514' + #10 + 'appender.far.protocol = SSL' + #10));
  AssertEquals('4 the protocol is TCP or UDP',
    Problem(Start + 'appender.far.host = logs' + #10 + 'appender.far.port = 514' + #10 + 'appender.far.protocol = pigeon' + #10));
end;

initialization
  RegisterTest(TLogkitSocketTests);

end.
