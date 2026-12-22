(* The appender that sends the events to a collector over HTTP: one request for an event, or
   for a group of them.

     Web := THttpAppender.Create('web', 'https://logs.example.com/ingest', TJsonLayout.Create());
     Web.Header('Authorization', 'Bearer ...');
     Web.BatchSize := 100;

   The body of a request is the text of the events, one after the other, as the layout wrote
   them: with TJsonLayout a JSON object on each line (what is called NDJSON or JSON lines),
   which Vector, Fluent Bit, Logstash and VictoriaLogs read as it is. The formats that want an
   envelope of their own (the push of Loki, the _bulk of Elasticsearch with its action lines)
   are not made here.

   - An answer from 200 to 299 means written; any other, and no answer, means not written, for
     every event of the request: they are counted in Failures and they are lost (nothing is
     kept to be sent again).
   - With BatchSize above 1 the events wait in memory until there are that many, or the body
     passes LogHttpMostBytes, or the oldest has waited BatchMillis. That last moment is looked
     at when another event arrives and in Idle, which the thread of a TAsyncAppender calls
     about once a second for the appenders behind it; a program that uses this appender alone
     calls LogHttpTick. Close sends what is waiting. A program that is killed loses it.
   - The connection is kept between the requests (HTTP/1.1) when the answer says how long it
     is; one that the collector closed in the meantime is found out and opened again, and the
     request made again once: an event can then arrive twice, when the collector had taken the
     request and closed before answering.
   - https is TLS as in logkit.socket: the certificate and its name always verified.
   - Each request waits for its answer, up to ReadTimeoutMs: this appender belongs behind a
     TAsyncAppender.

   The idea of an appender for HTTP, and its options (url, method, headers, the time limits),
   are log4j2's HttpAppender; sending the events in groups is not there. Nothing of its code
   is here. *)
unit logkit.http;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, logkit.event, logkit.layout, logkit.json,
  logkit.appender, logkit.async, logkit.socket, logkit.logger;

const
  { a request leaves when its body has passed this, however many events are still expected }
  LogHttpMostBytes = 1048576;
  { an answer whose head or body is longer than this is not read: the connection is closed }
  LogHttpMostAnswer = 65536;

type
  THttpAppender = class(TLogAppender)
  private
    FConnection: TLogConnection;
    FUrl, FHostHeader, FPath: string;
    FSecure: Boolean;
    FHeaderNames, FHeaderValues: TList<String>;
    FBody: TStringBuilder;
    FWaiting, FBytes: Int;
    { when the oldest of the events that wait arrived (milliseconds) }
    FOldest: Int64;
    FRequests: Int64;
    FLastStatus: Int;
    FLastError: string;
    procedure SendWaiting;
    function Deliver(const Body: string): Boolean;
    function Exchange(const Request: string; out Status: Int; out Lost: Boolean): Boolean;
    function TypeOfBody: string;
    function GetConnections: Int64;
  protected
    procedure DoReopen; override;
    procedure DoClose; override;
  public
    { POST (the default) or PUT. }
    Method: string;
    { '' (the default): application/json for a TJsonLayout that sends one event at a time,
      application/x-ndjson when it sends more, text/plain; charset=utf-8 for the others. }
    ContentType: string;
    { How many events leave together (1: each on its own), and how long the first of them
      waits for the others at most. }
    BatchSize, BatchMillis: Int;
    { Milliseconds: to connect, to send a request, to wait for its answer (2000, 2000, 5000),
      and how long after a failure to connect or a silence nothing is tried again (5000). }
    ConnectTimeoutMs, WriteTimeoutMs, ReadTimeoutMs, ReconnectDelayMs: Int;
    { Raises an Exception when the address is not one (see LogHttpParseUrl). Does not connect. }
    constructor Create(const AName, AUrl: string; ALayout: TLogLayout);
    { A header for every request. False, and nothing added, for a name or a value that cannot
      be in a header, and for those the appender writes itself (Host, Content-Length,
      Content-Type, Connection, Transfer-Encoding). }
    function Header(const Name, Value: string): Boolean;
    { For https: see TLogConnection. }
    procedure UseTls(const CaFile, Name: string);
    function Tls: Boolean;
    procedure Append(Event: TLogEvent); override;
    procedure Idle(Moment: TInstant); override;
    { Sends now the events that wait. }
    procedure Flush;
    function Connected: Boolean;
    property Url: string read FUrl;
    { How many events wait to leave. }
    property Waiting: Int read FWaiting;
    { How many requests had an answer, whatever it said; the status of the last; why the last
      request failed, '' if it did not. }
    property Requests: Int64 read FRequests;
    property LastStatus: Int read FLastStatus;
    property LastError: string read FLastError;
    property Connections: Int64 read GetConnections;
  end;

{ The parts of http://host[:port][/path] and https://…; an IPv6 address in square brackets.
  False for another scheme, no host, a port that is not one, a name and password before the
  host (they would be sent to nobody: use a header), spaces or control characters. }
function LogHttpParseUrl(const Url: string; out Secure: Boolean; out Host: string; out Port: Int;
  out Path: string): Boolean;
{ Idle for the HTTP appenders a repository writes to directly (those behind a TAsyncAppender
  are looked after by its thread): for a program that does not use a queue, once a second. }
procedure LogHttpTick(Repository: TLogRepository; Moment: TInstant);
{ The HTTP appenders of a repository, also those behind an Async appender. }
function LogHttpAppenders(Repository: TLogRepository): TList<THttpAppender>;

implementation

const
  EndOfLine = #13 + #10;

function NowMillis: Int64;
begin
  Result := InstantNow().ToUnixMillis();
end;

function LogHttpParseUrl(const Url: string; out Secure: Boolean; out Host: string; out Port: Int;
  out Path: string): Boolean;
var
  Rest, Authority, PortText: string;
  Position, Index: Int;
begin
  Result := False;
  Secure := False;
  Host := '';
  Port := 0;
  Path := '/';
  for Index := 0 to Length(Url) - 1 do
    if (Url[Index] <= 32) or (Url[Index] = 127) then
      Exit;
  if LowerCase(Copy(Url, 0, 7)) = 'http://' then
    Rest := Copy(Url, 7, Length(Url))
  else if LowerCase(Copy(Url, 0, 8)) = 'https://' then
  begin
    Secure := True;
    Rest := Copy(Url, 8, Length(Url));
  end
  else
    Exit;
  { what follows a # is for a browser, not for a server }
  Position := Pos('#', Rest);
  if Position >= 0 then
    Rest := Copy(Rest, 0, Position);
  Authority := Rest;
  Position := Pos('/', Rest);
  if (Pos('?', Rest) >= 0) and ((Position < 0) or (Pos('?', Rest) < Position)) then
    Position := Pos('?', Rest);
  if Position >= 0 then
  begin
    Authority := Copy(Rest, 0, Position);
    Path := Copy(Rest, Position, Length(Rest));
    if Path[0] = Ord('?') then
      Path := '/' + Path;
  end;
  if (Authority = '') or (Pos('@', Authority) >= 0) then
    Exit;
  PortText := '';
  if Authority[0] = Ord('[') then
  begin
    Position := Pos(']', Authority);
    if Position < 2 then
      Exit;
    Host := Copy(Authority, 1, Position - 1);
    PortText := Copy(Authority, Position + 1, Length(Authority));
    if PortText <> '' then
    begin
      if PortText[0] <> Ord(':') then
        Exit;
      PortText := Copy(PortText, 1, Length(PortText));
      if PortText = '' then
        Exit;
    end;
  end
  else
  begin
    Host := Authority;
    Position := Pos(':', Authority);
    if Position >= 0 then
    begin
      Host := Copy(Authority, 0, Position);
      PortText := Copy(Authority, Position + 1, Length(Authority));
      if PortText = '' then
        Exit;
    end;
  end;
  if Host = '' then
    Exit;
  if Secure then
    Port := 443
  else
    Port := 80;
  if PortText <> '' then
  begin
    if Length(PortText) > 5 then
      Exit;
    Port := 0;
    for Index := 0 to Length(PortText) - 1 do
    begin
      if (PortText[Index] < Ord('0')) or (PortText[Index] > Ord('9')) then
        Exit;
      Port := Port * 10 + (PortText[Index] - Ord('0'));
    end;
    if (Port < 1) or (Port > 65535) then
      Exit;
  end;
  Result := True;
end;

function LogHttpAppenders(Repository: TLogRepository): TList<THttpAppender>;
var
  All, Behind: TList<TLogAppender>;
  Index, Position: Int;
begin
  Result := TList<THttpAppender>.Create();
  All := Repository.Appenders();
  for Index := 0 to All.Count - 1 do
    if All[Index] is THttpAppender then
      Result.Add(THttpAppender(All[Index]))
    else if All[Index] is TAsyncAppender then
    begin
      Behind := TAsyncAppender(All[Index]).Targets();
      for Position := 0 to Behind.Count - 1 do
        if Behind[Position] is THttpAppender then
          Result.Add(THttpAppender(Behind[Position]));
    end;
end;

procedure LogHttpTick(Repository: TLogRepository; Moment: TInstant);
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  All := Repository.Appenders();
  for Index := 0 to All.Count - 1 do
    if All[Index] is THttpAppender then
      All[Index].Idle(Moment);
end;

{ A name of a header: letters, digits and the few signs a token can have. }
function IsHeaderName(const Name: string): Boolean;
const
  Signs = '!#$%&''*+-.^_`|~';
var
  Index: Int;
  Letter: Int;
begin
  Result := Name <> '';
  for Index := 0 to Length(Name) - 1 do
  begin
    Letter := Name[Index];
    if not (((Letter >= Ord('a')) and (Letter <= Ord('z'))) or ((Letter >= Ord('A')) and (Letter <= Ord('Z')))
      or ((Letter >= Ord('0')) and (Letter <= Ord('9'))) or (Pos(Chr(Letter), Signs) >= 0)) then
      Exit(False);
  end;
end;

{ The value of a header in the head of an answer, '' if it is not there; Name in small letters. }
function HeaderOf(const Head, Name: string): string;
var
  Stop, Colon: Int;
  Rest, Line: string;
begin
  Result := '';
  { the first line is the one of the status }
  Stop := Pos(EndOfLine, Head);
  if Stop < 0 then
    Exit;
  Rest := Copy(Head, Stop + 2, Length(Head));
  while Rest <> '' do
  begin
    Stop := Pos(EndOfLine, Rest);
    if Stop < 0 then
    begin
      Line := Rest;
      Rest := '';
    end
    else
    begin
      Line := Copy(Rest, 0, Stop);
      Rest := Copy(Rest, Stop + 2, Length(Rest));
    end;
    Colon := Pos(':', Line);
    if (Colon > 0) and (LowerCase(Trim(Copy(Line, 0, Colon))) = Name) then
      Exit(Trim(Copy(Line, Colon + 1, Length(Line))));
  end;
end;

{ "HTTP/1.1 200 OK": the number, 0 if the line is not one of HTTP. }
function StatusOf(const Head: string): Int;
var
  Index: Int;
begin
  Result := 0;
  if (Copy(Head, 0, 5) <> 'HTTP/') or (Length(Head) < 12) or (Head[8] <> Ord(' ')) then
    Exit;
  for Index := 9 to 11 do
  begin
    if (Head[Index] < Ord('0')) or (Head[Index] > Ord('9')) then
      Exit(0);
    Result := Result * 10 + (Head[Index] - Ord('0'));
  end;
end;

constructor THttpAppender.Create(const AName, AUrl: string; ALayout: TLogLayout);
var
  Host: string;
  Port: Int;
begin
  inherited Create(AName, ALayout);
  if not LogHttpParseUrl(AUrl, FSecure, Host, Port, FPath) then
    raise Exception.Create('not an address of HTTP: ' + AUrl);
  FUrl := AUrl;
  FHostHeader := Host;
  if Pos(':', Host) >= 0 then
    FHostHeader := '[' + Host + ']';
  if (FSecure and (Port <> 443)) or (not FSecure and (Port <> 80)) then
    FHostHeader := FHostHeader + ':' + IntToStr(Port);
  FConnection := TLogConnection.Create(Host, Port, False);
  FConnection.Tls := FSecure;
  FHeaderNames := TList<String>.Create();
  FHeaderValues := TList<String>.Create();
  FBody := TStringBuilder.Create();
  FWaiting := 0;
  FBytes := 0;
  FOldest := 0;
  FRequests := 0;
  FLastStatus := 0;
  FLastError := '';
  Method := 'POST';
  ContentType := '';
  BatchSize := 1;
  BatchMillis := 1000;
  ConnectTimeoutMs := FConnection.ConnectTimeoutMs;
  WriteTimeoutMs := FConnection.WriteTimeoutMs;
  ReadTimeoutMs := FConnection.ReadTimeoutMs;
  ReconnectDelayMs := FConnection.ReconnectDelayMs;
end;

function THttpAppender.Header(const Name, Value: string): Boolean;
var
  Index: Int;
  Small: string;
begin
  Small := LowerCase(Name);
  if not IsHeaderName(Name) or (Small = 'host') or (Small = 'content-length') or (Small = 'content-type')
    or (Small = 'connection') or (Small = 'transfer-encoding') then
    Exit(False);
  for Index := 0 to Length(Value) - 1 do
    if (Value[Index] < 32) or (Value[Index] = 127) then
      Exit(False);
  FHeaderNames.Add(Name);
  FHeaderValues.Add(Trim(Value));
  Result := True;
end;

procedure THttpAppender.UseTls(const CaFile, Name: string);
begin
  FConnection.TlsCaFile := CaFile;
  FConnection.TlsName := Name;
end;

function THttpAppender.Tls: Boolean;
begin
  Result := FSecure;
end;

function THttpAppender.GetConnections: Int64;
begin
  Result := FConnection.Connections;
end;

function THttpAppender.Connected: Boolean;
begin
  Result := FConnection.Connected();
end;

function THttpAppender.TypeOfBody: string;
begin
  Result := ContentType;
  if Result <> '' then
    Exit;
  if not (Layout is TJsonLayout) then
    Exit('text/plain; charset=utf-8');
  if BatchSize > 1 then
    Result := 'application/x-ndjson'
  else
    Result := 'application/json';
end;

procedure THttpAppender.Append(Event: TLogEvent);
var
  Text: string;
  Moment: Int64;
begin
  if (Event.Level = llOff) or (Ord(Event.Level) < Ord(Threshold)) then
    Exit;
  Text := '';
  try
    Text := Layout.Format(Event);
  except
    on E: Exception do
      Text := '';
  end;
  Moment := NowMillis();
  FLock.Lock();
  try
    if Text = '' then
      FFailures := FFailures + 1
    else
    begin
      if FWaiting = 0 then
        FOldest := Moment;
      FBody.Append(Text);
      FWaiting := FWaiting + 1;
      FBytes := FBytes + Length(Text);
      if (FWaiting >= BatchSize) or (FBytes >= LogHttpMostBytes) or (Moment - FOldest >= BatchMillis) then
        SendWaiting();
    end;
  finally
    FLock.Unlock();
  end;
end;

procedure THttpAppender.Idle(Moment: TInstant);
begin
  FLock.Lock();
  try
    if (FWaiting > 0) and (Moment.ToUnixMillis() - FOldest >= BatchMillis) then
      SendWaiting();
  finally
    FLock.Unlock();
  end;
end;

procedure THttpAppender.Flush;
begin
  FLock.Lock();
  try
    SendWaiting();
  finally
    FLock.Unlock();
  end;
end;

{ With the lock held. A log line that cannot be sent must not stop the program. }
procedure THttpAppender.SendWaiting;
var
  Count: Int;
  Body: string;
  Done: Boolean;
begin
  if FWaiting = 0 then
    Exit;
  Count := FWaiting;
  Body := FBody.ToString();
  FBody := TStringBuilder.Create();
  FWaiting := 0;
  FBytes := 0;
  Done := False;
  try
    Done := Deliver(Body);
  except
    on Problem: Exception do
    begin
      FLastError := Problem.Message;
      FConnection.Shut();
    end;
  end;
  if Done then
    FWritten := FWritten + Count
  else
    FFailures := FFailures + Count;
end;

function THttpAppender.Deliver(const Body: string): Boolean;
var
  Request: TStringBuilder;
  Index, Status: Int;
  Reused, Answered, Lost: Boolean;
begin
  Result := False;
  FConnection.ConnectTimeoutMs := ConnectTimeoutMs;
  FConnection.WriteTimeoutMs := WriteTimeoutMs;
  FConnection.ReadTimeoutMs := ReadTimeoutMs;
  FConnection.ReconnectDelayMs := ReconnectDelayMs;
  Request := TStringBuilder.Create();
  if UpperCase(Method) = 'PUT' then
    Request.Append('PUT ')
  else
    Request.Append('POST ');
  Request.Append(FPath + ' HTTP/1.1' + EndOfLine);
  Request.Append('Host: ' + FHostHeader + EndOfLine);
  Request.Append('User-Agent: logkit' + EndOfLine);
  Request.Append('Content-Type: ' + TypeOfBody() + EndOfLine);
  Request.Append('Content-Length: ' + IntToStr(Length(Body)) + EndOfLine);
  for Index := 0 to FHeaderNames.Count - 1 do
    Request.Append(FHeaderNames[Index] + ': ' + FHeaderValues[Index] + EndOfLine);
  Request.Append(EndOfLine);
  Request.Append(Body);
  Reused := FConnection.Connected();
  if Reused and FConnection.PeerLeft() then
  begin
    FConnection.Shut();
    Reused := False;
  end;
  if not FConnection.Connected() and not FConnection.Open() then
  begin
    FLastError := 'no connection to ' + FHostHeader;
    if FSecure and (FConnection.LastError <> '') then
      FLastError := FLastError + ': ' + FConnection.LastError;
    Exit;
  end;
  Answered := Exchange(Request.ToString(), Status, Lost);
  if not Answered and Lost and Reused then
  begin
    { the collector had closed a connection it kept open, and nobody had said so: once more
      on a new one }
    if not FConnection.Open() then
    begin
      FLastError := 'no connection to ' + FHostHeader;
      Exit;
    end;
    Answered := Exchange(Request.ToString(), Status, Lost);
  end;
  if not Answered then
  begin
    FConnection.WaitBeforeRetrying();
    Exit;
  end;
  FRequests := FRequests + 1;
  FLastStatus := Status;
  Result := (Status >= 200) and (Status <= 299);
  if Result then
    FLastError := ''
  else
    FLastError := 'HTTP ' + IntToStr(Status);
end;

{ Sends a request and reads its answer. False when there was none, with the connection
  closed; Lost when that was because the other side had gone, not because it kept silent. }
function THttpAppender.Exchange(const Request: string; out Status: Int; out Lost: Boolean): Boolean;
var
  TimedOut, KeepOpen: Boolean;
  Started: Int64;
  Answer, Piece, Head, Stated: string;
  HeadEnd, Expected, Index: Int;
begin
  Result := False;
  Status := 0;
  Lost := False;
  if not FConnection.Send(Request, TimedOut) then
  begin
    Lost := not TimedOut;
    FLastError := 'the request could not be sent to ' + FHostHeader;
    FConnection.Shut();
    Exit;
  end;
  Started := NowMillis();
  Answer := '';
  HeadEnd := -1;
  while HeadEnd < 0 do
  begin
    Piece := '';
    if NowMillis() - Started < ReadTimeoutMs then
      Piece := FConnection.Receive(4096);
    if Piece = '' then
    begin
      Lost := (Answer = '') and (NowMillis() - Started < ReadTimeoutMs);
      FLastError := 'no answer from ' + FHostHeader;
      FConnection.Shut();
      Exit;
    end;
    Answer := Answer + Piece;
    HeadEnd := Pos(EndOfLine + EndOfLine, Answer);
    if (HeadEnd < 0) and (Length(Answer) > LogHttpMostAnswer) then
    begin
      FLastError := 'an answer that is not one of HTTP from ' + FHostHeader;
      FConnection.Shut();
      Exit;
    end;
  end;
  Head := Copy(Answer, 0, HeadEnd + 2);
  Status := StatusOf(Head);
  if Status = 0 then
  begin
    FLastError := 'an answer that is not one of HTTP from ' + FHostHeader;
    FConnection.Shut();
    Exit;
  end;
  Result := True;
  { the body of the answer is of no use, but it must be taken away for the connection to
    carry the next request; when its length is not said, a new connection costs less }
  KeepOpen := (Copy(Head, 0, 8) = 'HTTP/1.1') and (Pos('close', LowerCase(HeaderOf(Head, 'connection'))) < 0)
    and (Status >= 200);
  Expected := -1;
  if (Status = 204) or (Status = 304) then
    Expected := 0
  else
  begin
    Stated := HeaderOf(Head, 'content-length');
    if (Stated <> '') and (Length(Stated) <= 9) and (HeaderOf(Head, 'transfer-encoding') = '') then
    begin
      Expected := 0;
      for Index := 0 to Length(Stated) - 1 do
        if (Stated[Index] >= Ord('0')) and (Stated[Index] <= Ord('9')) and (Expected >= 0) then
          Expected := Expected * 10 + (Stated[Index] - Ord('0'))
        else
          Expected := -1;
    end;
  end;
  if (Expected < 0) or (Expected > LogHttpMostAnswer) then
    KeepOpen := False;
  while KeepOpen and (Length(Answer) - (HeadEnd + 4) < Expected) do
  begin
    Piece := '';
    if NowMillis() - Started < ReadTimeoutMs then
      Piece := FConnection.Receive(4096);
    if Piece = '' then
      KeepOpen := False
    else
      Answer := Answer + Piece;
  end;
  if not KeepOpen then
    FConnection.Shut();
end;

procedure THttpAppender.DoReopen;
begin
  FConnection.Shut();
  FConnection.ForgetTheWait();
end;

procedure THttpAppender.DoClose;
begin
  SendWaiting();
  FConnection.Shut();
end;

end.
