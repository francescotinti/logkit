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
  TSocketAppender = class(TLogAppender)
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
    function Open: Boolean;
    procedure Shut;
    function PeerLeft: Boolean;
    function SendText(const Text: string; out TimedOut: Boolean): Boolean;
    procedure WaitBeforeRetrying;
  protected
    function Write(const Text: string): Boolean; override;
    { closes the connection: the next event opens a new one }
    procedure DoReopen; override;
    procedure DoClose; override;
  public
    ConnectTimeoutMs, WriteTimeoutMs, ReconnectDelayMs: Int;
    constructor Create(const AName, AHost: string; APort: Int; AUdp: Boolean; ALayout: TLogLayout);
    property Host: string read FHost;
    property Port: Int read FPort;
    property Udp: Boolean read FUdp;
    function Connected: Boolean;
    { How many connections were opened, and how many were tried. }
    property Connections: Int64 read FConnections;
    property Attempts: Int64 read FAttempts;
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

constructor TSocketAppender.Create(const AName, AHost: string; APort: Int; AUdp: Boolean; ALayout: TLogLayout);
begin
  inherited Create(AName, ALayout);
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
  ReconnectDelayMs := 5000;
end;

function TSocketAppender.Connected: Boolean;
begin
  Result := FHandle >= 0;
end;

procedure TSocketAppender.Shut;
begin
  if FHandle >= 0 then
    CloseSocket(FHandle);
  FHandle := -1;
end;

procedure TSocketAppender.WaitBeforeRetrying;
begin
  if ReconnectDelayMs > 0 then
    FRetryAt := NowMillis() + ReconnectDelayMs
  else
    FRetryAt := 0;
end;

function TSocketAppender.Open: Boolean;
var
  Addresses: TResolvedAddrs;
  Index, Turn, Handle, Waiting: Int;
  PeerLength: Int32;
  Peer: array[0..127] of Byte;
  Reached: Boolean;
begin
  Result := False;
  if (FRetryAt > 0) and (NowMillis() < FRetryAt) then
    Exit;
  FAttempts := FAttempts + 1;
  Waiting := ConnectTimeoutMs;
  if Waiting < 1 then
    Waiting := 1;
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
      Reached := (WaitFd(Handle, True, Waiting) = 1) and (c_getpeername(Handle, @Peer, @PeerLength) = 0);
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

function TSocketAppender.PeerLeft: Boolean;
var
  Count: Int64;
  Peeked: array[0..7] of Byte;
begin
  Count := Recv(FHandle, @Peeked, 1, MSG_PEEK);
  if Count = 0 then
    Exit(True);
  { something to read (nobody reads it: a collector does not answer) or nothing yet }
  Result := (Count < 0) and not WouldBlock(Count) and not Interrupted(Count);
end;

function TSocketAppender.SendText(const Text: string; out TimedOut: Boolean): Boolean;
var
  Rest: Int;
  Count: Int64;
  Position: PChar;
  Waiting: Int;
begin
  TimedOut := False;
  Rest := Length(Text);
  Position := PChar(Text);
  Waiting := WriteTimeoutMs;
  if Waiting < 1 then
    Waiting := 1;
  while Rest > 0 do
  begin
    Count := Send(FHandle, Position, Rest, MSG_NOSIGNAL());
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
      if WaitFd(FHandle, True, Waiting) <> 1 then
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

function TSocketAppender.Write(const Text: string): Boolean;
var
  TimedOut: Boolean;
begin
  if FUdp and (Length(Text) > LogUdpLongest) then
    Exit(False);
  if (FHandle >= 0) and not FUdp and PeerLeft() then
    Shut();
  if (FHandle < 0) and not Open() then
    Exit(False);
  if SendText(Text, TimedOut) then
    Exit(True);
  Shut();
  if TimedOut then
  begin
    { it is there and does not read: a new connection would wait the same }
    WaitBeforeRetrying();
    Exit(False);
  end;
  { UDP "connects" to any address, also one where nobody listens (a name with an IPv6 and an
    IPv4 address, a collector on one of them): after a refusal the next address is tried first }
  if FUdp then
    FStartAt := FStartAt + 1;
  { the connection was gone and nobody had said so: once more on a new one }
  if not Open() then
    Exit(False);
  Result := SendText(Text, TimedOut);
  if not Result then
  begin
    Shut();
    WaitBeforeRetrying();
  end;
end;

procedure TSocketAppender.DoReopen;
begin
  Shut();
  FRetryAt := 0;
end;

procedure TSocketAppender.DoClose;
begin
  Shut();
end;

end.
