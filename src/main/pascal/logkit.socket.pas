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
  SysUtils, StrUtils, DateUtils, Net.Sockets, logkit.event, logkit.layout, logkit.appender;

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
  public
    ConnectTimeoutMs, WriteTimeoutMs, ReadTimeoutMs, ReconnectDelayMs: Int;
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
    { How many connections were opened, and how many were tried. }
    property Connections: Int64 read GetConnections;
    property Attempts: Int64 read GetAttempts;
  end;

implementation

const
  SOCK_DGRAM = 2;
  { recv(2): look at what is there without taking it (the same number on Linux, the BSDs, macOS) }
  MSG_PEEK = 2;

function WouldBlock(Count: Int64): Boolean; external name 'WouldBlock';
function Interrupted(Count: Int64): Boolean; external name 'Interrupted';
function c_getpeername(Handle: Int32; Address, AddressLength: Pointer): Int32; external name 'getpeername';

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
  if FHandle >= 0 then
    CloseSocket(FHandle);
  FHandle := -1;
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
  Count: Int64;
  Peeked: array[0..7] of Byte;
begin
  if FHandle < 0 then
    Exit(True);
  Count := Recv(FHandle, @Peeked, 1, MSG_PEEK);
  if Count = 0 then
    Exit(True);
  { something to read, or nothing yet }
  Result := (Count < 0) and not WouldBlock(Count) and not Interrupted(Count);
end;

function TLogConnection.Send(const Text: string; out TimedOut: Boolean): Boolean;
var
  Rest: Int;
  Count: Int64;
  Position: PChar;
begin
  TimedOut := False;
  if FHandle < 0 then
    Exit(False);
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
