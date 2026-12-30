(* The appender that sends each event to another machine, over TCP or UDP.

   It is log4j's SocketAppender: the text of an event, as its layout composes it, goes to
   host:port. With a JsonLayout that is one JSON object per line, which is what Logstash, Vector
   and Fluent Bit read from a TCP or UDP input.

   What it does when the other side is not there:

   - Creating the appender does not connect: a collector that is down does not stop the program
     from starting. The first event connects.
   - An event that cannot be sent is counted (Failures) and lost: nothing is kept in memory for
     later. It is log4j's immediateFail = true, the only way here.
   - After a connection that failed, nothing is tried again for ReconnectDelayMs: the events
     in between fail at once, without waiting. 0 tries at every event.
   - TCP gives no receipt: what was sent just before the other side went away can be lost
     without anyone knowing. Before each event the appender looks whether the other side closed
     (so a collector that was restarted is noticed at the first event, not at the second), but a
     cable that is pulled is not noticed until the system says so.
   - Connecting waits at most ConnectTimeoutMs, sending at most WriteTimeoutMs when the other
     side does not read: for that long, whoever logs to this appender waits. Put it behind a
     TAsyncAppender (unit logkit.async) when that matters.

   UDP: one datagram per event, at most 65507 bytes of text (a longer one fails); nobody says
   whether it arrived. When the system reports that the last one was refused (nobody listens
   there), the event is sent again to the next address of the name, if it has more than one:
   "localhost" is often ::1 before 127.0.0.1.

   The name of the host is looked up at every connection, with the system's resolver. *)
unit logkit.socket;

interface

uses
  SysUtils, StrUtils, DateUtils, Net.Sockets, Net.Tls.Provider, Net.Tls.Blaise, async.fibers,
  logkit.event, logkit.layout, logkit.appender;

const
  { the longest text that fits one UDP datagram over IPv4 }
  LogUdpLongest = 65507;

type
  { A connection to host:port that never waits inside the system: the waits are its own, each
    with a limit. Not safe for several threads: whoever uses it has a lock (an appender's). }
  TLogConnection = class
  private
    FHost: string;
    FPort: Int;
    FUdp: Boolean;
    FHandle: Int;
    { no connection is tried before this moment (milliseconds); 0: no wait }
    FRetryAt: Int64;
    FConnections, FAttempts: Int64;
    { which of the addresses of the name is tried first }
    FStartAt: Int;
    FTlsContext: TTlsContext;
    FTlsConn: TTlsConn;
    FLastError: string;
    function StartTls(Handle: Int): Boolean;
  public
    ConnectTimeoutMs, WriteTimeoutMs, ReadTimeoutMs, ReconnectDelayMs: Int;
    { TLS over the TCP connection. The certificate of the other side is always verified:
      against the certificates of the system and those of TlsCaFile (a PEM file, for a
      collector with a certificate of your own), for the name TlsName (Host if not said). }
    Tls: Boolean;
    TlsCaFile, TlsName: string;
    constructor Create(const AHost: string; APort: Int; AUdp: Boolean);
    { False when nobody answers, and at once while the delay after a failure lasts. }
    function Open: Boolean;
    procedure Shut;
    function Connected: Boolean;
    { The other side has closed, or the system says the connection is broken. }
    function PeerLeft: Boolean;
    { All of Text; TimedOut when it failed because the other side does not read. }
    function Send(const Text: string; out TimedOut: Boolean): Boolean;
    { What has arrived, at most Most bytes, waiting up to ReadTimeoutMs for the first;
      '' when the other side closed, on an error and when the time is over. }
    function Receive(Most: Int): string;
    { Nothing is tried again for ReconnectDelayMs from now. }
    procedure WaitBeforeRetrying;
    { The next attempt is made at once. }
    procedure ForgetTheWait;
    { The next attempt starts from the address after the one in use. }
    procedure NextAddress;
    property Host: string read FHost;
    property Port: Int read FPort;
    property Udp: Boolean read FUdp;
    property Connections: Int64 read FConnections;
    property Attempts: Int64 read FAttempts;
    { Why the last TLS connection or exchange failed; '' when none has. }
    property LastError: string read FLastError;
  end;

  TSocketAppender = class(TLogAppender)
  private
    FConnection: TLogConnection;
    procedure UseLimits;
    function GetHost: string;
    function GetPort: Int;
    function GetUdp: Boolean;
    function GetConnections: Int64;
    function GetAttempts: Int64;
    function GetLastError: string;
  protected
    function Write(const Text: string): Boolean; override;
    { closes the connection: the next event opens a new one }
    procedure DoReopen; override;
    procedure DoClose; override;
  public
    ConnectTimeoutMs, WriteTimeoutMs, ReconnectDelayMs: Int;
    constructor Create(const AName, AHost: string; APort: Int; AUdp: Boolean; ALayout: TLogLayout);
    property Host: string read GetHost;
    property Port: Int read GetPort;
    property Udp: Boolean read GetUdp;
    function Connected: Boolean;
    { TLS from now on (not with UDP): see TLogConnection. }
    procedure UseTls(const CaFile, Name: string);
    function Tls: Boolean;
    { How many connections were opened, and how many were tried. }
    property Connections: Int64 read GetConnections;
    property Attempts: Int64 read GetAttempts;
    property LastError: string read GetLastError;
  end;

(* Which TLS the connections use. If the program has installed a provider (GTlsProvider of
  Net.Tls.Provider), that one. Otherwise OpenSSL 3 when the machine has it (libssl.so.3, loaded
  at the first connection: TLS 1.2 and 1.3), and when it has not, the TLS of Blaise, which
  needs no library and speaks TLS 1.3 only: a collector that stops at TLS 1.2 refuses it.
  LogTlsUse says which one instead (nil: choose as above, again). *)
procedure LogTlsUse(Provider: TTlsProvider);
{ 'OpenSSL', 'Blaise (TLS 1.3 only)', 'the program''s'; '' before the first connection. }
function LogTlsInUse: string;

implementation

const
  SOCK_DGRAM = 2;
  { poll(2): an error, the other side hung up, the other side will send no more (Linux) }
  POLLERR = 8;
  POLLHUP = 16;
  POLLRDHUP = 8192;

type
  TPollOne = record
    Handle: Int32;
    Events: Int16;
    Returned: Int16;
  end;

function c_poll(Handles: Pointer; Count: Int64; Timeout: Int32): Int32; external name 'poll';

function WouldBlock(Count: Int64): Boolean; external name '_WouldBlock';
function Interrupted(Count: Int64): Boolean; external name '_Interrupted';
function c_getpeername(Handle: Int32; Address, AddressLength: Pointer): Int32; external name 'getpeername';

var
  ChosenTls: TTlsProvider;
  ChosenName: string;

procedure LogTlsUse(Provider: TTlsProvider);
begin
  ChosenTls := Provider;
  ChosenName := '';
  if Provider <> nil then
    ChosenName := 'the program''s';
end;

function LogTlsInUse: string;
begin
  Result := ChosenName;
end;

{ A context that verifies the certificate of the other side. }
function NewTlsContext: TTlsContext;
var
  Candidate: TTlsProvider;
begin
  if ChosenTls <> nil then
    Exit(ChosenTls.CreateClientContext(True));
  if GTlsProvider <> nil then
  begin
    ChosenName := 'the program''s';
    Exit(GTlsProvider.CreateClientContext(True));
  end;
  Candidate := TOpenSSLProvider.Create();
  try
    Result := Candidate.CreateClientContext(True);
    ChosenTls := Candidate;
    ChosenName := 'OpenSSL';
  except
    on Missing: ETlsUnavailable do
    begin
      { no OpenSSL on this machine }
      ChosenTls := TBlaiseTlsProvider.Create();
      ChosenName := 'Blaise (TLS 1.3 only)';
      Result := ChosenTls.CreateClientContext(True);
    end;
  end;
end;

function NowMillis: Int64;
begin
  Result := InstantNow().ToUnixMillis();
end;

function AtLeastOne(Value: Int): Int;
begin
  Result := Value;
  if Result < 1 then
    Result := 1;
end;

constructor TLogConnection.Create(const AHost: string; APort: Int; AUdp: Boolean);
begin
  inherited Create();
  FHost := AHost;
  FPort := APort;
  FUdp := AUdp;
  FHandle := -1;
  FRetryAt := 0;
  FConnections := 0;
  FAttempts := 0;
  FStartAt := 0;
  FTlsContext := nil;
  FTlsConn := nil;
  FLastError := '';
  Tls := False;
  TlsCaFile := '';
  TlsName := '';
  ConnectTimeoutMs := 2000;
  WriteTimeoutMs := 2000;
  ReadTimeoutMs := 5000;
  ReconnectDelayMs := 5000;
end;

function TLogConnection.Connected: Boolean;
begin
  Result := FHandle >= 0;
end;

procedure TLogConnection.Shut;
begin
  if FTlsConn <> nil then
  begin
    { tells the other side that this is the end, if it listens: it does not wait for long }
    try
      FTlsConn.IoTimeoutMs := 200;
      FTlsConn.Close();
    except
      on Problem: Exception do
        FLastError := Problem.Message;
    end;
    FTlsConn := nil;
    FTlsContext := nil;
  end;
  if FHandle >= 0 then
    CloseSocket(FHandle);
  FHandle := -1;
end;

{ The handshake over a connection just opened. False, with LastError, when the certificate is
  not trusted, is of another name, or the two sides have no version of TLS in common. }
function TLogConnection.StartTls(Handle: Int): Boolean;
var
  Name: string;
begin
  Result := False;
  try
    FTlsContext := NewTlsContext();
    if FTlsContext = nil then
    begin
      FLastError := 'TLS: no context';
      Exit;
    end;
    if (TlsCaFile <> '') and not FTlsContext.TrustCertFile(TlsCaFile) then
    begin
      FLastError := 'TLS: no certificate could be read from ' + TlsCaFile;
      Exit;
    end;
    Name := TlsName;
    if Name = '' then
      Name := FHost;
    FTlsConn := FTlsContext.NewConn(Handle, Name);
    if FTlsConn = nil then
    begin
      FLastError := 'TLS: no connection';
      Exit;
    end;
    FTlsConn.IoTimeoutMs := AtLeastOne(ConnectTimeoutMs);
    if not FTlsConn.Handshake() then
    begin
      FLastError := FTlsConn.LastError;
      if FLastError = '' then
        FLastError := 'TLS: the handshake failed';
      Exit;
    end;
    Result := True;
  except
    on Problem: Exception do
      FLastError := Problem.Message;
  end;
end;

procedure TLogConnection.WaitBeforeRetrying;
begin
  if ReconnectDelayMs > 0 then
    FRetryAt := NowMillis() + ReconnectDelayMs
  else
    FRetryAt := 0;
end;

procedure TLogConnection.ForgetTheWait;
begin
  FRetryAt := 0;
end;

procedure TLogConnection.NextAddress;
begin
  FStartAt := FStartAt + 1;
end;

function TLogConnection.Open: Boolean;
var
  Addresses: TResolvedAddrs;
  Index, Turn, Handle: Int;
  PeerLength: Int32;
  Peer: array[0..127] of Byte;
  Reached: Boolean;
begin
  Result := False;
  if (FRetryAt > 0) and (NowMillis() < FRetryAt) then
    Exit;
  FAttempts := FAttempts + 1;
  if Tls and (CurrentFiberTask() <> nil) then
  begin
    { the TLS of Blaise would park the fiber, with the lock of an appender held }
    FLastError := 'TLS from inside a fiber: put the appender behind a TAsyncAppender';
    WaitBeforeRetrying();
    Exit;
  end;
  Addresses := ResolveHost(FHost, UInt16(FPort));
  for Turn := 0 to Length(Addresses) - 1 do
  begin
    Index := (FStartAt + Turn) mod Length(Addresses);
    if FUdp then
      Handle := Socket(Addresses[Index].Family, SOCK_DGRAM, 0)
    else
      Handle := Socket(Addresses[Index].Family, Addresses[Index].SockType, Addresses[Index].Protocol);
    if Handle < 0 then
      Continue;
    SuppressSigPipe(Handle);
    { never waits inside the system: the waits are ours, with their limits }
    MakeNonBlocking(Handle);
    Reached := Connect(Handle, PChar(Addresses[Index].Addr), Length(Addresses[Index].Addr)) = 0;
    if not Reached and not FUdp then
    begin
      { on its way: writable when it is decided, and it has a peer only if it went well }
      PeerLength := 128;
      Reached := (WaitFd(Handle, True, AtLeastOne(ConnectTimeoutMs)) = 1) and (c_getpeername(Handle, @Peer, @PeerLength) = 0);
    end;
    if Reached and Tls and not FUdp and not StartTls(Handle) then
    begin
      FTlsConn := nil;
      FTlsContext := nil;
      Reached := False;
    end;
    if Reached then
    begin
      FHandle := Handle;
      FConnections := FConnections + 1;
      FRetryAt := 0;
      FStartAt := Index;
      Exit(True);
    end;
    CloseSocket(Handle);
  end;
  WaitBeforeRetrying();
end;

function TLogConnection.PeerLeft: Boolean;
var
  One: TPollOne;
begin
  if FHandle < 0 then
    Exit(True);
  { asked of the system without waiting, and without touching what has arrived (over TLS the
    other side has sent something, that nobody reads) }
  One.Handle := FHandle;
  One.Events := POLLRDHUP;
  One.Returned := 0;
  if c_poll(@One, 1, 0) <= 0 then
    Exit(False);
  Result := (One.Returned and (POLLRDHUP or POLLHUP or POLLERR)) <> 0;
end;

function TLogConnection.Send(const Text: string; out TimedOut: Boolean): Boolean;
var
  Rest: Int;
  Count, Started: Int64;
  Position: PChar;
begin
  TimedOut := False;
  if FHandle < 0 then
    Exit(False);
  if FTlsConn <> nil then
  begin
    Started := NowMillis();
    FTlsConn.IoTimeoutMs := AtLeastOne(WriteTimeoutMs);
    Result := FTlsConn.Write(Text);
    if not Result then
    begin
      FLastError := FTlsConn.LastError;
      TimedOut := NowMillis() - Started >= AtLeastOne(WriteTimeoutMs);
    end;
    Exit;
  end;
  Rest := Length(Text);
  Position := PChar(Text);
  while Rest > 0 do
  begin
    Count := Net.Sockets.Send(FHandle, Position, Rest, MSG_NOSIGNAL());
    if Count > 0 then
    begin
      Position := Position + Count;
      Rest := Rest - Int32(Count);
    end
    else if Interrupted(Count) then
      Continue
    else if WouldBlock(Count) then
    begin
      { the other side does not read: wait for room, not for ever }
      if WaitFd(FHandle, True, AtLeastOne(WriteTimeoutMs)) <> 1 then
      begin
        TimedOut := True;
        Exit(False);
      end;
    end
    else
      Exit(False);
  end;
  Result := True;
end;

function TLogConnection.Receive(Most: Int): string;
var
  Buffer: Pointer;
  Count: Int64;
begin
  Result := '';
  if (FHandle < 0) or (Most < 1) then
    Exit;
  if FTlsConn <> nil then
  begin
    FTlsConn.IoTimeoutMs := AtLeastOne(ReadTimeoutMs);
    Exit(FTlsConn.Read(Most));
  end;
  Buffer := GetMem(Most);
  try
    while True do
    begin
      Count := Recv(FHandle, Buffer, Most, 0);
      if Count > 0 then
        Exit(BytesToString(Buffer, Int32(Count)));
      if Count = 0 then
        Exit;
      if Interrupted(Count) then
        Continue;
      if not WouldBlock(Count) or (WaitFd(FHandle, False, AtLeastOne(ReadTimeoutMs)) <> 1) then
        Exit;
    end;
  finally
    FreeMem(Buffer);
  end;
end;

constructor TSocketAppender.Create(const AName, AHost: string; APort: Int; AUdp: Boolean; ALayout: TLogLayout);
begin
  inherited Create(AName, ALayout);
  FConnection := TLogConnection.Create(AHost, APort, AUdp);
  ConnectTimeoutMs := FConnection.ConnectTimeoutMs;
  WriteTimeoutMs := FConnection.WriteTimeoutMs;
  ReconnectDelayMs := FConnection.ReconnectDelayMs;
end;

procedure TSocketAppender.UseLimits;
begin
  FConnection.ConnectTimeoutMs := ConnectTimeoutMs;
  FConnection.WriteTimeoutMs := WriteTimeoutMs;
  FConnection.ReconnectDelayMs := ReconnectDelayMs;
end;

function TSocketAppender.GetHost: string;
begin
  Result := FConnection.Host;
end;

function TSocketAppender.GetPort: Int;
begin
  Result := FConnection.Port;
end;

function TSocketAppender.GetUdp: Boolean;
begin
  Result := FConnection.Udp;
end;

function TSocketAppender.GetConnections: Int64;
begin
  Result := FConnection.Connections;
end;

function TSocketAppender.GetAttempts: Int64;
begin
  Result := FConnection.Attempts;
end;

function TSocketAppender.GetLastError: string;
begin
  Result := FConnection.LastError;
end;

procedure TSocketAppender.UseTls(const CaFile, Name: string);
begin
  FConnection.Tls := not FConnection.Udp;
  FConnection.TlsCaFile := CaFile;
  FConnection.TlsName := Name;
end;

function TSocketAppender.Tls: Boolean;
begin
  Result := FConnection.Tls;
end;

function TSocketAppender.Connected: Boolean;
begin
  Result := FConnection.Connected();
end;

function TSocketAppender.Write(const Text: string): Boolean;
var
  TimedOut: Boolean;
begin
  UseLimits();
  if FConnection.Udp and (Length(Text) > LogUdpLongest) then
    Exit(False);
  if FConnection.Connected() and not FConnection.Udp and FConnection.PeerLeft() then
    FConnection.Shut();
  if not FConnection.Connected() and not FConnection.Open() then
    Exit(False);
  if FConnection.Send(Text, TimedOut) then
    Exit(True);
  FConnection.Shut();
  if TimedOut then
  begin
    { it is there and does not read: a new connection would wait the same }
    FConnection.WaitBeforeRetrying();
    Exit(False);
  end;
  { UDP "connects" to any address, also one where nobody listens (a name with an IPv6 and an
    IPv4 address, a collector on one of them): after a refusal the next address is tried first }
  if FConnection.Udp then
    FConnection.NextAddress();
  { the connection was gone and nobody had said so: once more on a new one }
  if not FConnection.Open() then
    Exit(False);
  Result := FConnection.Send(Text, TimedOut);
  if not Result then
  begin
    FConnection.Shut();
    FConnection.WaitBeforeRetrying();
  end;
end;

procedure TSocketAppender.DoReopen;
begin
  FConnection.Shut();
  FConnection.ForgetTheWait();
end;

procedure TSocketAppender.DoClose;
begin
  FConnection.Shut();
end;

end.
