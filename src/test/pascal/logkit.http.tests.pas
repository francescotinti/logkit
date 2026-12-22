(* The appender that sends the events over HTTP, against an HTTP server of this program: plain,
   and over TLS with the certificate of src/test/tls. *)
unit logkit.http.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Classes, Generics.Collections, DateUtils, Net.Sockets, Net.Tls.Provider, Net.Tls.Blaise,
  logkit.lock, logkit.event, logkit.layout, logkit.json, logkit.appender, logkit.async, logkit.socket, logkit.http,
  logkit.logger, logkit.config;

const
  HttpTlsFolder = '../src/test/tls/';
  Ending = #13 + #10;
  { how the server of the tests answers }
  AnswerAndKeep = 0;
  AnswerAndSayClose = 1;
  AnswerAndCloseSilently = 2;
  NeverAnswer = 3;
  AnswerWithoutLength = 4;
  { the second request of a connection gets no answer: the connection is closed }
  HangUpOnTheSecond = 5;

type
  THttpCollector = class(TThread)
  private
    FLock: TLogLock;
    FHeads, FBodies: TList<String>;
    FAccepted, FCurrent: Int;
    FProvider: TBlaiseTlsProvider;
    FSecure: TTlsConn;
    function ReadSome(Handle: Int): string;
    procedure WriteAll(Handle: Int; const Text: string);
    procedure Serve(Handle: Int);
  protected
    procedure Execute; override;
  public
    Listener: Int;
    Port: UInt16;
    Secure: Boolean;
    Status, Manner: Int;
    constructor Create(ASecure: Boolean);
    function Count: Int;
    function Head(Index: Int): string;
    function Body(Index: Int): string;
    function Accepted: Int;
    { Waits until that many requests have arrived, three seconds at most. }
    function WaitForCount(Expected: Int): Boolean;
    procedure Finish;
  end;

  TLogkitHttpTests = class(TTestCase)
  private
    FCollector: THttpCollector;
    function NewEvent(const Message: string): TLogEvent;
    function NewAppender(const Path: string): THttpAppender;
    function Problem(const Text: string): string;
    function Lines(const Text: string): Int;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestEachEventIsARequest;
    procedure TestEventsLeaveTogether;
    procedure TestAnAnswerThatSaysNo;
    procedure TestConnectionsThatEnd;
    procedure TestNoAnswer;
    procedure TestHttps;
    procedure TestHttpFromAConfiguration;
    procedure TestAddresses;
  end;

implementation

constructor THttpCollector.Create(ASecure: Boolean);
begin
  inherited Create(True);
  FLock := TLogLock.Create();
  FHeads := TList<String>.Create();
  FBodies := TList<String>.Create();
  FAccepted := 0;
  FCurrent := -1;
  FSecure := nil;
  FProvider := TBlaiseTlsProvider.Create();
  Secure := ASecure;
  Status := 200;
  Manner := AnswerAndKeep;
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
end;

function THttpCollector.ReadSome(Handle: Int): string;
begin
  if FSecure <> nil then
    Result := FSecure.Read(4096)
  else
    Result := RecvString(Handle, 4096);
end;

procedure THttpCollector.WriteAll(Handle: Int; const Text: string);
begin
  if FSecure <> nil then
    FSecure.Write(Text)
  else
    SendAll(Handle, Text);
end;

procedure THttpCollector.Serve(Handle: Int);
var
  Have, Piece, Head, Stated: string;
  HeadEnd, Needed, Place, Served, Index: Int;
  Open: Boolean;
begin
  Have := '';
  Open := True;
  Served := 0;
  while Open do
  begin
    HeadEnd := Pos(Ending + Ending, Have);
    while (HeadEnd < 0) and Open do
    begin
      Piece := ReadSome(Handle);
      if Piece = '' then
        Open := False
      else
      begin
        Have := Have + Piece;
        HeadEnd := Pos(Ending + Ending, Have);
      end;
    end;
    Needed := 0;
    if Open then
    begin
      Head := Copy(Have, 0, HeadEnd + 2);
      Place := Pos('Content-Length: ', Head);
      if Place >= 0 then
      begin
        Stated := Copy(Head, Place + 16, 12);
        for Index := 0 to Length(Stated) - 1 do
          if (Stated[Index] >= Ord('0')) and (Stated[Index] <= Ord('9')) then
            Needed := Needed * 10 + (Stated[Index] - Ord('0'))
          else
            Break;
      end;
      while Open and (Length(Have) - (HeadEnd + 4) < Needed) do
      begin
        Piece := ReadSome(Handle);
        if Piece = '' then
          Open := False
        else
          Have := Have + Piece;
      end;
    end;
    if Open then
    begin
      FLock.Lock();
      FHeads.Add(Head);
      FBodies.Add(Copy(Have, HeadEnd + 4, Needed));
      FLock.Unlock();
      Have := Copy(Have, HeadEnd + 4 + Needed, Length(Have));
      Served := Served + 1;
      if Manner = NeverAnswer then
        Head := ''
      else if (Manner = HangUpOnTheSecond) and (Served = 2) then
        Open := False
      else if Manner = AnswerWithoutLength then
      begin
        WriteAll(Handle, 'HTTP/1.1 200 OK' + Ending + Ending + 'taken, and this goes on until the end');
        Open := False;
      end
      else if Manner = AnswerAndSayClose then
      begin
        WriteAll(Handle, 'HTTP/1.1 ' + IntToStr(Status) + ' So' + Ending + 'Connection: close' + Ending
          + 'Content-Length: 3' + Ending + Ending + 'ok' + #10);
        Open := False;
      end
      else
      begin
        if Status = 204 then
          WriteAll(Handle, 'HTTP/1.1 204 No Content' + Ending + Ending)
        else
          WriteAll(Handle, 'HTTP/1.1 ' + IntToStr(Status) + ' So' + Ending + 'content-length: 3' + Ending + Ending + 'ok' + #10);
        if Manner = AnswerAndCloseSilently then
          Open := False;
      end;
    end;
  end;
end;

procedure THttpCollector.Execute;
var
  Handle: Int;
  Context: TTlsContext;
  Proceed: Boolean;
begin
  while True do
  begin
    Handle := AcceptConn(Listener);
    if Handle < 0 then
      Exit;
    FLock.Lock();
    FAccepted := FAccepted + 1;
    FCurrent := Handle;
    FLock.Unlock();
    FSecure := nil;
    Proceed := True;
    if Secure then
    begin
      MakeNonBlocking(Handle);
      Context := FProvider.CreateServerContext(HttpTlsFolder + 'server.pem', HttpTlsFolder + 'server.key');
      FSecure := Context.NewConn(Handle, '');
      FSecure.IoTimeoutMs := 3000;
      Proceed := FSecure.Handshake();
    end;
    if Proceed then
      Serve(Handle);
    if FSecure <> nil then
      FSecure.Close();
    FLock.Lock();
    FCurrent := -1;
    FLock.Unlock();
    CloseSocket(Handle);
  end;
end;

function THttpCollector.Count: Int;
begin
  FLock.Lock();
  Result := FHeads.Count;
  FLock.Unlock();
end;

function THttpCollector.Head(Index: Int): string;
begin
  FLock.Lock();
  Result := FHeads[Index];
  FLock.Unlock();
end;

function THttpCollector.Body(Index: Int): string;
begin
  FLock.Lock();
  Result := FBodies[Index];
  FLock.Unlock();
end;

function THttpCollector.Accepted: Int;
begin
  FLock.Lock();
  Result := FAccepted;
  FLock.Unlock();
end;

function THttpCollector.WaitForCount(Expected: Int): Boolean;
var
  Turn: Int;
begin
  for Turn := 1 to 150 do
  begin
    if Count() >= Expected then
      Exit(True);
    Sleep(20);
  end;
  Result := False;
end;

procedure THttpCollector.Finish;
begin
  { wakes the accept, and the read of a connection still open }
  Shutdown(Listener, SHUT_RDWR);
  FLock.Lock();
  if FCurrent >= 0 then
    Shutdown(FCurrent, SHUT_RDWR);
  FLock.Unlock();
  inherited WaitFor();
  CloseSocket(Listener);
end;

procedure TLogkitHttpTests.SetUp;
begin
  FCollector := THttpCollector.Create(False);
  FCollector.Start();
end;

procedure TLogkitHttpTests.TearDown;
begin
  FCollector.Finish();
end;

function TLogkitHttpTests.NewEvent(const Message: string): TLogEvent;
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

function TLogkitHttpTests.NewAppender(const Path: string): THttpAppender;
begin
  Result := THttpAppender.Create('web', 'http://127.0.0.1:' + IntToStr(FCollector.Port) + Path,
    TPatternLayout.Create('%p %m%n'));
end;

function TLogkitHttpTests.Problem(const Text: string): string;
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

function TLogkitHttpTests.Lines(const Text: string): Int;
var
  Index: Int;
begin
  Result := 0;
  for Index := 0 to Length(Text) - 1 do
    if Text[Index] = 10 then
      Result := Result + 1;
end;

procedure TLogkitHttpTests.TestEachEventIsARequest;
var
  Web: THttpAppender;
  Address: string;
begin
  Address := '127.0.0.1:' + IntToStr(FCollector.Port);
  Web := NewAppender('/ingest?source=shop');
  AssertTrue(Web.Header('X-Token', ' abc '));
  AssertFalse(Web.Header('Host', 'elsewhere'));
  AssertFalse(Web.Header('content-length', '1'));
  AssertFalse(Web.Header('Two Words', 'no'));
  AssertFalse(Web.Header('', 'no'));
  AssertFalse(Web.Header('X-Split', 'one' + #13 + #10 + 'Injected: yes'));
  { creating it does not connect }
  AssertFalse(Web.Connected());
  Web.Append(NewEvent('one'));
  AssertEquals('', Web.LastError);
  AssertEquals(1, Int(Web.Written));
  AssertEquals(1, FCollector.Count());
  AssertEquals('POST /ingest?source=shop HTTP/1.1' + Ending + 'Host: ' + Address + Ending + 'User-Agent: logkit' + Ending
    + 'Content-Type: text/plain; charset=utf-8' + Ending + 'Content-Length: 9' + Ending + 'X-Token: abc' + Ending,
    FCollector.Head(0));
  AssertEquals('INFO one' + #10, FCollector.Body(0));
  { the next on the same connection }
  Web.Append(NewEvent('two è'));
  AssertEquals('INFO two è' + #10, FCollector.Body(1));
  AssertTrue(Pos('Content-Length: 12' + Ending, FCollector.Head(1)) > 0);
  AssertEquals(2, Int(Web.Written));
  AssertEquals(2, Int(Web.Requests));
  AssertEquals(200, Web.LastStatus);
  AssertEquals(1, Int(Web.Connections));
  AssertEquals(1, FCollector.Accepted());
  AssertTrue(Web.Connected());
  Web.Method := 'put';
  Web.ContentType := 'application/x-shop';
  Web.Append(NewEvent('three'));
  AssertEquals('PUT /ingest?source=shop HTTP/1.1' + Ending, Copy(FCollector.Head(2), 0, 34));
  AssertTrue(Pos('Content-Type: application/x-shop' + Ending, FCollector.Head(2)) > 0);
  { an event under the threshold is not sent }
  Web.Threshold := llWarn;
  Web.Append(NewEvent('four'));
  AssertEquals(3, FCollector.Count());
  { Reopen starts a new connection }
  Web.Threshold := llTrace;
  Web.Reopen();
  AssertFalse(Web.Connected());
  Web.Append(NewEvent('five'));
  AssertEquals(2, Int(Web.Connections));
  AssertEquals(4, Int(Web.Written));
  AssertEquals(0, Int(Web.Failures));
  Web.Close();
  AssertFalse(Web.Connected());
end;

procedure TLogkitHttpTests.TestEventsLeaveTogether;
var
  Web: THttpAppender;
  Queue: TAsyncAppender;
  Later: TInstant;
begin
  Web := THttpAppender.Create('web', 'http://127.0.0.1:' + IntToStr(FCollector.Port) + '/lines', TJsonLayout.Create());
  Web.BatchSize := 3;
  Web.BatchMillis := 60000;
  Web.Append(NewEvent('one'));
  Web.Append(NewEvent('two'));
  { they wait: neither written nor failed }
  AssertEquals(0, FCollector.Count());
  AssertEquals(2, Web.Waiting);
  AssertEquals(0, Int(Web.Written));
  AssertEquals(0, Int(Web.Failures));
  Web.Append(NewEvent('three'));
  AssertEquals(1, FCollector.Count());
  AssertEquals(3, Lines(FCollector.Body(0)));
  AssertTrue(Pos('"message":"one"', FCollector.Body(0)) > 0);
  AssertTrue(Pos('"message":"three"', FCollector.Body(0)) > 0);
  AssertTrue(Pos('Content-Type: application/x-ndjson' + Ending, FCollector.Head(0)) > 0);
  AssertEquals(3, Int(Web.Written));
  AssertEquals(0, Web.Waiting);
  { one alone leaves when it has waited long enough }
  Web.Append(NewEvent('four'));
  Web.Idle(InstantNow());
  AssertEquals(1, FCollector.Count());
  Later := MakeInstantUnixMillis(InstantNow().ToUnixMillis() + 61000);
  Web.Idle(Later);
  AssertEquals(2, FCollector.Count());
  AssertEquals(1, Lines(FCollector.Body(1)));
  AssertEquals(4, Int(Web.Written));
  { or when the program says so, or at the end }
  Web.Append(NewEvent('five'));
  Web.Flush();
  AssertEquals(3, FCollector.Count());
  Web.Append(NewEvent('six'));
  Web.Append(NewEvent('seven'));
  Web.Close();
  AssertEquals(4, FCollector.Count());
  AssertEquals(2, Lines(FCollector.Body(3)));
  AssertEquals(7, Int(Web.Written));

  { behind a queue it is the thread of the queue that looks at the time }
  Web := THttpAppender.Create('web', 'http://127.0.0.1:' + IntToStr(FCollector.Port) + '/queued', TJsonLayout.Create());
  Web.BatchSize := 50;
  Web.BatchMillis := 100;
  Queue := TAsyncAppender.Create('queue');
  Queue.AddTarget(Web);
  Queue.Append(NewEvent('eight'));
  AssertTrue(FCollector.WaitForCount(5));
  AssertTrue(Pos('POST /queued ', FCollector.Head(4)) = 0);
  AssertTrue(Pos('"message":"eight"', FCollector.Body(4)) > 0);
  { one event at a time with this layout is a JSON document }
  Queue.Close();
  Web := THttpAppender.Create('web', 'http://127.0.0.1:' + IntToStr(FCollector.Port) + '/single', TJsonLayout.Create());
  Web.Append(NewEvent('nine'));
  AssertTrue(Pos('Content-Type: application/json' + Ending, FCollector.Head(5)) > 0);
  Web.Close();
end;

procedure TLogkitHttpTests.TestAnAnswerThatSaysNo;
var
  Web: THttpAppender;
begin
  Web := NewAppender('/in');
  FCollector.Status := 503;
  Web.Append(NewEvent('one'));
  AssertEquals(0, Int(Web.Written));
  AssertEquals(1, Int(Web.Failures));
  AssertEquals(503, Web.LastStatus);
  AssertEquals('HTTP 503', Web.LastError);
  AssertEquals(1, Int(Web.Requests));
  { it had arrived all the same: the collector decides what a refusal means }
  AssertEquals(1, FCollector.Count());
  FCollector.Status := 204;
  Web.Append(NewEvent('two'));
  AssertEquals(1, Int(Web.Written));
  AssertEquals('', Web.LastError);
  AssertEquals(204, Web.LastStatus);
  FCollector.Status := 301;
  Web.Append(NewEvent('three'));
  AssertEquals(2, Int(Web.Failures));
  AssertEquals('HTTP 301', Web.LastError);
  { always the same connection: an answer that says no is an answer }
  AssertEquals(1, FCollector.Accepted());
  { a group that is refused is refused whole }
  FCollector.Status := 500;
  Web.BatchSize := 2;
  Web.Append(NewEvent('four'));
  Web.Append(NewEvent('five'));
  AssertEquals(4, Int(Web.Failures));
  AssertEquals(1, Int(Web.Written));
  Web.Close();
end;

procedure TLogkitHttpTests.TestConnectionsThatEnd;
var
  Web: THttpAppender;
begin
  Web := NewAppender('/in');
  FCollector.Manner := AnswerAndSayClose;
  Web.Append(NewEvent('one'));
  AssertFalse(Web.Connected());
  Web.Append(NewEvent('two'));
  AssertEquals(2, Int(Web.Written));
  AssertEquals(2, FCollector.Accepted());
  { an answer whose length is not said ends with its connection }
  FCollector.Manner := AnswerWithoutLength;
  Web.Append(NewEvent('three'));
  AssertEquals(3, Int(Web.Written));
  AssertFalse(Web.Connected());
  { a collector that closes without saying it: found out before the next request }
  FCollector.Manner := AnswerAndCloseSilently;
  Web.Append(NewEvent('four'));
  AssertTrue(Web.Connected());
  Sleep(60);
  Web.Append(NewEvent('five'));
  AssertEquals(5, Int(Web.Written));
  AssertEquals(0, Int(Web.Failures));
  AssertEquals(5, FCollector.Count());
  { one that closes when the request is already on its way: sent again on a new connection,
    and the collector may have it twice }
  Web.Reopen();
  FCollector.Manner := HangUpOnTheSecond;
  Web.Append(NewEvent('six'));
  Web.Append(NewEvent('seven'));
  AssertEquals(7, Int(Web.Written));
  AssertEquals(0, Int(Web.Failures));
  AssertEquals(8, FCollector.Count());
  AssertEquals('INFO seven' + #10, FCollector.Body(6));
  AssertEquals('INFO seven' + #10, FCollector.Body(7));
  Web.Close();
end;

procedure TLogkitHttpTests.TestNoAnswer;
var
  Web: THttpAppender;
  Listener: Int;
  Port: UInt16;
  Started: Int64;
begin
  Web := NewAppender('/in');
  Web.ReadTimeoutMs := 150;
  Web.ReconnectDelayMs := 60000;
  FCollector.Manner := NeverAnswer;
  Started := InstantNow().ToUnixMillis();
  Web.Append(NewEvent('one'));
  AssertTrue(InstantNow().ToUnixMillis() - Started < 1500);
  AssertEquals(1, Int(Web.Failures));
  AssertEquals('no answer from 127.0.0.1:' + IntToStr(FCollector.Port), Web.LastError);
  AssertFalse(Web.Connected());
  { for a while nothing more is tried: the events that come do not each wait as long }
  Started := InstantNow().ToUnixMillis();
  Web.Append(NewEvent('two'));
  AssertTrue(InstantNow().ToUnixMillis() - Started < 100);
  AssertEquals(2, Int(Web.Failures));
  AssertEquals(1, FCollector.Accepted());
  Web.Close();
  { nobody there }
  Listener := TcpListenEphemeral(INADDR_LOOPBACK, 8, Port);
  CloseSocket(Listener);
  Web := THttpAppender.Create('web', 'http://127.0.0.1:' + IntToStr(Port) + '/in', TPatternLayout.Create('%m%n'));
  Web.Append(NewEvent('three'));
  AssertEquals(1, Int(Web.Failures));
  AssertEquals(0, Int(Web.Requests));
  AssertEquals('no connection to 127.0.0.1:' + IntToStr(Port), Web.LastError);
  Web.Close();
end;

procedure TLogkitHttpTests.TestHttps;
var
  Secure: THttpCollector;
  Web: THttpAppender;
begin
  Secure := THttpCollector.Create(True);
  Secure.Start();
  try
    Web := THttpAppender.Create('web', 'https://localhost:' + IntToStr(Secure.Port) + '/logs', TPatternLayout.Create('%p %m%n'));
    AssertTrue(Web.Tls());
    Web.UseTls(HttpTlsFolder + 'ca.pem', '');
    Web.Append(NewEvent('one'));
    AssertEquals('', Web.LastError);
    Web.Append(NewEvent('two'));
    AssertEquals(2, Int(Web.Written));
    AssertEquals(2, Secure.Count());
    AssertEquals('INFO two' + #10, Secure.Body(1));
    AssertTrue(Pos('Host: localhost:' + IntToStr(Secure.Port) + Ending, Secure.Head(0)) > 0);
    { the connection is kept over TLS too }
    AssertEquals(1, Secure.Accepted());
    Web.Close();
    { a certificate nobody vouches for: nothing leaves }
    Web := THttpAppender.Create('web', 'https://localhost:' + IntToStr(Secure.Port) + '/logs', TPatternLayout.Create('%p %m%n'));
    Web.UseTls(HttpTlsFolder + 'other-ca.pem', '');
    Web.Append(NewEvent('three'));
    AssertEquals(1, Int(Web.Failures));
    AssertEquals('no connection to localhost:' + IntToStr(Secure.Port) + ': ', Copy(Web.LastError, 0, 29 + Length(IntToStr(Secure.Port))));
    AssertTrue(Length(Web.LastError) > 31 + Length(IntToStr(Secure.Port)));
    Web.Close();
    { the address in numbers, the name of the certificate said apart }
    Web := THttpAppender.Create('web', 'https://127.0.0.1:' + IntToStr(Secure.Port) + '/logs', TPatternLayout.Create('%p %m%n'));
    Web.UseTls(HttpTlsFolder + 'ca.pem', 'localhost');
    Web.Append(NewEvent('four'));
    AssertEquals(1, Int(Web.Written));
    Web.Close();
    AssertEquals(3, Secure.Count());
  finally
    Secure.Finish();
  end;
end;

procedure TLogkitHttpTests.TestHttpFromAConfiguration;
const
  Start = 'appender.web.type = Http' + #10;
var
  Repository: TLogRepository;
  Address: string;
begin
  Address := 'http://127.0.0.1:' + IntToStr(FCollector.Port);
  Repository := TLogRepository.Create();
  LogConfigure(Repository, Start
    + 'appender.web.url = ' + Address + '/in' + #10
    + 'appender.web.method = put' + #10
    + 'appender.web.layout.type = JsonLayout' + #10
    + 'appender.web.headers.Authorization = Bearer abc' + #10
    + 'appender.web.headers.X-Shop = one' + #10
    + 'appender.web.batchSize = 2' + #10
    + 'appender.web.batchMillis = 1' + #10
    + 'appender.web.readTimeoutMillis = 3000' + #10
    + 'rootLogger = info, web' + #10);
  Repository.GetLogger('shop.orders').Info('one');
  Sleep(5);
  { without a queue it is the program that looks at the time }
  AssertEquals(0, FCollector.Count());
  LogHttpTick(Repository, InstantNow());
  AssertEquals(1, FCollector.Count());
  AssertEquals('PUT /in HTTP/1.1' + Ending, Copy(FCollector.Head(0), 0, 18));
  AssertTrue(Pos('Authorization: Bearer abc' + Ending, FCollector.Head(0)) > 0);
  AssertTrue(Pos('X-Shop: one' + Ending, FCollector.Head(0)) > 0);
  AssertTrue(Pos('Content-Type: application/x-ndjson' + Ending, FCollector.Head(0)) > 0);
  AssertTrue(Pos('"logger":"shop.orders"', FCollector.Body(0)) > 0);
  AssertEquals(1, LogHttpAppenders(Repository).Count);
  Repository.CloseAll();

  AssertEquals('accepted', Problem(Start + 'appender.web.url = https://logs.example.com/in' + #10
    + 'appender.web.ssl.hostName = collector' + #10 + 'appender.web.contentType = text/plain' + #10
    + 'appender.web.connectTimeoutMillis = 500' + #10 + 'appender.web.writeTimeoutMillis = 500' + #10
    + 'appender.web.reconnectionDelayMillis = 0' + #10 + 'rootLogger = info, web' + #10));
  AssertEquals('1 the Http appender web has no url', Problem(Start));
  AssertEquals('2 not an address of HTTP (http://host:port/path or https://…, no name and password in it): ftp://logs/in',
    Problem(Start + 'appender.web.url = ftp://logs/in' + #10));
  AssertEquals('2 not an address of HTTP (http://host:port/path or https://…, no name and password in it): http://me:secret@logs/in',
    Problem(Start + 'appender.web.url = http://me:secret@logs/in' + #10));
  AssertEquals('3 the method is POST or PUT', Problem(Start + 'appender.web.url = http://logs/in' + #10 + 'appender.web.method = GET' + #10));
  AssertEquals('3 not a header that can be added (the appender writes Host, Content-Type, Content-Length itself): Host',
    Problem(Start + 'appender.web.url = http://logs/in' + #10 + 'appender.web.headers.Host = other' + #10));
  AssertEquals('3 not a number from 1: 0', Problem(Start + 'appender.web.url = http://logs/in' + #10 + 'appender.web.batchSize = 0' + #10));
  AssertEquals('3 the certificate is always verified: for one of your own, ssl.trustStore.location = the PEM file of who signed it',
    Problem(Start + 'appender.web.url = https://logs/in' + #10 + 'appender.web.ssl.verifyHostName = false' + #10));
  AssertEquals('3 no such file: /nowhere/ca.pem',
    Problem(Start + 'appender.web.url = https://logs/in' + #10 + 'appender.web.ssl.trustStore.location = /nowhere/ca.pem' + #10));
  { the keys of TLS mean nothing for http:// }
  AssertTrue(Pos('ssl.hostName', Problem(Start + 'appender.web.url = http://logs/in' + #10
    + 'appender.web.ssl.hostName = logs' + #10 + 'rootLogger = info, web' + #10)) > 0);
end;

procedure TLogkitHttpTests.TestAddresses;
var
  Secure: Boolean;
  Host, Path: string;
  Port: Int;
begin
  AssertTrue(LogHttpParseUrl('http://logs.example.com', Secure, Host, Port, Path));
  AssertFalse(Secure);
  AssertEquals('logs.example.com', Host);
  AssertEquals(80, Port);
  AssertEquals('/', Path);
  AssertTrue(LogHttpParseUrl('HTTPS://logs.example.com/a/b?c=d&e=f#top', Secure, Host, Port, Path));
  AssertTrue(Secure);
  AssertEquals(443, Port);
  AssertEquals('/a/b?c=d&e=f', Path);
  AssertTrue(LogHttpParseUrl('http://logs:8080?stream=shop', Secure, Host, Port, Path));
  AssertEquals('logs', Host);
  AssertEquals(8080, Port);
  AssertEquals('/?stream=shop', Path);
  AssertTrue(LogHttpParseUrl('http://[::1]:9428/insert', Secure, Host, Port, Path));
  AssertEquals('::1', Host);
  AssertEquals(9428, Port);
  AssertEquals('/insert', Path);
  AssertTrue(LogHttpParseUrl('https://[2001:db8::7]/', Secure, Host, Port, Path));
  AssertEquals('2001:db8::7', Host);
  AssertEquals(443, Port);
  AssertFalse(LogHttpParseUrl('', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('logs.example.com/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('ftp://logs/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http:///in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://logs:/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://logs:http/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://logs:0/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://logs:65536/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://me:secret@logs/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://logs/in two', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://logs/in' + #13 + #10 + 'X: y', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://[::1/in', Secure, Host, Port, Path));
  AssertFalse(LogHttpParseUrl('http://[::1]8080/in', Secure, Host, Port, Path));
end;

initialization
  RegisterTest(TLogkitHttpTests);

end.
