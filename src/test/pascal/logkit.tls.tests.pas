(* The socket appender over TLS, against a TLS server of this program (the TLS 1.3 of Blaise on
   both sides) with the certificate of src/test/tls: made for these tests, its key is no secret. *)
unit logkit.tls.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Classes, Generics.Collections, DateUtils, Net.Sockets, Net.Tls.Provider, Net.Tls.Blaise,
  logkit.lock, logkit.event, logkit.layout, logkit.appender, logkit.socket, logkit.syslog, logkit.logger, logkit.config;

const
  TlsFolder = '../src/test/tls/';

type
  { Accepts connections one at a time, does the handshake and keeps what arrives. }
  TTlsCollector = class(TThread)
  private
    FLock: TLogLock;
    FReceived: TStringBuilder;
    FHandshakes: Int;
    FProvider: TBlaiseTlsProvider;
  protected
    procedure Execute; override;
  public
    Listener: Int;
    Port: UInt16;
    constructor Create;
    function Received: string;
    function Handshakes: Int;
    { Waits until Text has arrived, three seconds at most. }
    function WaitFor(const Text: string): Boolean;
    procedure Finish;
  end;

  TLogkitTlsTests = class(TTestCase)
  private
    FCollector: TTlsCollector;
    function NewEvent(const Message: string): TLogEvent;
    function NewAppender(const Host, CaFile, Name: string): TSocketAppender;
    function Problem(const Text: string): string;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestTheLinesArriveEncrypted;
    procedure TestACertificateNobodyVouchesFor;
    procedure TestACertificateOfAnotherName;
    procedure TestTlsFromAConfiguration;
    procedure TestWithoutOpenSsl;
  end;

implementation

constructor TTlsCollector.Create;
begin
  inherited Create(True);
  FLock := TLogLock.Create();
  FReceived := TStringBuilder.Create();
  FHandshakes := 0;
  FProvider := TBlaiseTlsProvider.Create();
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
end;

procedure TTlsCollector.Execute;
var
  Handle: Int;
  Context: TTlsContext;
  Secure: TTlsConn;
  Piece: string;
begin
  while True do
  begin
    Handle := AcceptConn(Listener);
    if Handle < 0 then
      Exit;
    MakeNonBlocking(Handle);
    Context := FProvider.CreateServerContext(TlsFolder + 'server.pem', TlsFolder + 'server.key');
    if Context <> nil then
    begin
      Secure := Context.NewConn(Handle, '');
      Secure.IoTimeoutMs := 3000;
      if Secure.Handshake() then
      begin
        FLock.Lock();
        FHandshakes := FHandshakes + 1;
        FLock.Unlock();
        repeat
          Piece := Secure.Read(4096);
          FLock.Lock();
          FReceived.Append(Piece);
          FLock.Unlock();
        until Piece = '';
      end;
      Secure.Close();
    end;
    CloseSocket(Handle);
  end;
end;

function TTlsCollector.Received: string;
begin
  FLock.Lock();
  try
    Result := FReceived.ToString();
  finally
    FLock.Unlock();
  end;
end;

function TTlsCollector.Handshakes: Int;
begin
  FLock.Lock();
  try
    Result := FHandshakes;
  finally
    FLock.Unlock();
  end;
end;

function TTlsCollector.WaitFor(const Text: string): Boolean;
var
  Turn: Int;
begin
  for Turn := 1 to 150 do
  begin
    if Pos(Text, Received()) >= 0 then
      Exit(True);
    Sleep(20);
  end;
  Result := False;
end;

procedure TTlsCollector.Finish;
begin
  { wakes the accept }
  Shutdown(Listener, SHUT_RDWR);
  inherited WaitFor();
  CloseSocket(Listener);
end;

procedure TLogkitTlsTests.SetUp;
begin
  FCollector := TTlsCollector.Create();
  FCollector.Start();
end;

procedure TLogkitTlsTests.TearDown;
begin
  FCollector.Finish();
end;

function TLogkitTlsTests.NewEvent(const Message: string): TLogEvent;
begin
  Result := TLogEvent.Create();
  Result.Level := llInfo;
  Result.LoggerName := 'shop';
  Result.Message := Message;
  Result.Moment := MakeInstantUnixMillis(Int64(1797937509) * 1000 + 102);
  Result.ErrorClass := '';
  Result.ErrorMessage := '';
  Result.ContextKeys := nil;
  Result.ContextValues := nil;
end;

function TLogkitTlsTests.NewAppender(const Host, CaFile, Name: string): TSocketAppender;
begin
  Result := TSocketAppender.Create('remote', Host, FCollector.Port, False, TPatternLayout.Create('%p %m%n'));
  Result.UseTls(CaFile, Name);
  Result.ReconnectDelayMs := 0;
end;

function TLogkitTlsTests.Problem(const Text: string): string;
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

procedure TLogkitTlsTests.TestTheLinesArriveEncrypted;
var
  Remote: TSocketAppender;
begin
  Remote := NewAppender('localhost', TlsFolder + 'ca.pem', '');
  AssertTrue(Remote.Tls());
  Remote.Append(NewEvent('one'));
  AssertEquals('', Remote.LastError);
  Remote.Append(NewEvent('two'));
  AssertEquals(2, Int(Remote.Written));
  AssertEquals(0, Int(Remote.Failures));
  AssertEquals(1, Int(Remote.Connections));
  AssertTrue(FCollector.WaitFor('INFO one' + #10 + 'INFO two' + #10));
  { a new connection, a new handshake }
  Remote.Reopen();
  Remote.Append(NewEvent('three'));
  AssertTrue(FCollector.WaitFor('INFO three' + #10));
  AssertEquals(2, FCollector.Handshakes());
  Remote.Close();
  { the address in numbers, the name the certificate is for said apart }
  Remote := NewAppender('127.0.0.1', TlsFolder + 'ca.pem', 'localhost');
  Remote.Append(NewEvent('four'));
  AssertEquals(1, Int(Remote.Written));
  AssertTrue(FCollector.WaitFor('INFO four' + #10));
  Remote.Close();
end;

procedure TLogkitTlsTests.TestACertificateNobodyVouchesFor;
var
  Remote: TSocketAppender;
begin
  { only the certificates of the system: none of them signed this one }
  Remote := NewAppender('localhost', '', '');
  Remote.Append(NewEvent('one'));
  AssertEquals(1, Int(Remote.Failures));
  AssertEquals(0, Int(Remote.Written));
  AssertFalse(Remote.Connected());
  AssertTrue(Remote.LastError <> '');
  Remote.Close();
  { someone else's }
  Remote := NewAppender('localhost', TlsFolder + 'other-ca.pem', '');
  Remote.Append(NewEvent('two'));
  AssertEquals(1, Int(Remote.Failures));
  AssertTrue(Remote.LastError <> '');
  Remote.Close();
  { a file that holds no certificate }
  Remote := NewAppender('localhost', TlsFolder + 'server.key', '');
  Remote.Append(NewEvent('three'));
  AssertEquals(1, Int(Remote.Failures));
  AssertEquals('TLS: no certificate could be read from ' + TlsFolder + 'server.key', Remote.LastError);
  Remote.Close();
  Sleep(100);
  AssertEquals('', FCollector.Received());
  AssertEquals(0, FCollector.Handshakes());
end;

procedure TLogkitTlsTests.TestACertificateOfAnotherName;
var
  Remote: TSocketAppender;
begin
  Remote := NewAppender('127.0.0.1', TlsFolder + 'ca.pem', 'logs.example.com');
  Remote.Append(NewEvent('one'));
  AssertEquals(1, Int(Remote.Failures));
  AssertTrue(Remote.LastError <> '');
  AssertFalse(Remote.Connected());
  Remote.Close();
  Sleep(100);
  AssertEquals('', FCollector.Received());
end;

procedure TLogkitTlsTests.TestTlsFromAConfiguration;
const
  Start = 'appender.far.type = Socket' + #10 + 'appender.far.host = localhost' + #10;
var
  Repository: TLogRepository;
begin
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    'appender.sys.type = Syslog' + #10
    + 'appender.sys.host = 127.0.0.1' + #10
    + 'appender.sys.port = ' + IntToStr(FCollector.Port) + #10
    + 'appender.sys.protocol = SSL' + #10
    + 'appender.sys.ssl.trustStore.location = ' + TlsFolder + 'ca.pem' + #10
    + 'appender.sys.ssl.hostName = localhost' + #10
    + 'appender.sys.appName = shop' + #10
    + 'appender.sys.includeLogger = false' + #10
    + 'rootLogger = info, sys' + #10);
  Repository.GetLogger('shop.orders').Warn('the shelf is empty');
  { over TLS as over TCP: an end of line after each message }
  AssertTrue(FCollector.WaitFor(' - - the shelf is empty' + #10));
  AssertEquals('<132>1 ', Copy(FCollector.Received(), 0, 7));
  Repository.CloseAll();

  AssertEquals('accepted', Problem(Start + 'appender.far.port = 6514' + #10 + 'appender.far.protocol = tls' + #10
    + 'rootLogger = info, far' + #10));
  AssertEquals('5 no such file: /nowhere/ca.pem', Problem(Start + 'appender.far.port = 6514' + #10
    + 'appender.far.protocol = SSL' + #10 + 'appender.far.ssl.trustStore.location = /nowhere/ca.pem' + #10));
  AssertEquals('5 the certificate is always verified: for one of your own, ssl.trustStore.location = the PEM file of who signed it',
    Problem(Start + 'appender.far.port = 6514' + #10 + 'appender.far.protocol = SSL' + #10
    + 'appender.far.ssl.verifyHostName = false' + #10));
  { the keys of TLS mean nothing without it }
  AssertTrue(Pos('ssl.hostName', Problem(Start + 'appender.far.port = 514' + #10 + 'appender.far.protocol = UDP' + #10
    + 'appender.far.ssl.hostName = logs' + #10 + 'rootLogger = info, far' + #10)) > 0);
end;

procedure TLogkitTlsTests.TestWithoutOpenSsl;
var
  Remote: TSocketAppender;
begin
  { the TLS of Blaise, as on a machine without OpenSSL }
  LogTlsUse(TBlaiseTlsProvider.Create());
  try
    AssertEquals('the program''s', LogTlsInUse());
    Remote := NewAppender('localhost', TlsFolder + 'ca.pem', '');
    Remote.Append(NewEvent('one'));
    AssertEquals('', Remote.LastError);
    AssertEquals(1, Int(Remote.Written));
    AssertTrue(FCollector.WaitFor('INFO one' + #10));
    Remote.Close();
    Remote := NewAppender('localhost', '', '');
    Remote.Append(NewEvent('two'));
    AssertEquals(1, Int(Remote.Failures));
    AssertTrue(Remote.LastError <> '');
    Remote.Close();
    Remote := NewAppender('127.0.0.1', TlsFolder + 'ca.pem', 'logs.example.com');
    Remote.Append(NewEvent('three'));
    AssertEquals(1, Int(Remote.Failures));
    Remote.Close();
  finally
    LogTlsUse(nil);
  end;
end;

initialization
  RegisterTest(TLogkitTlsTests);

end.
