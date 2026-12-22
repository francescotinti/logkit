(* An appender that does not make the program wait for the disk.

   TAsyncAppender stands in front of other appenders, as log4j's AsyncAppender does: Append
   puts the event in a queue and returns; a thread of its own takes the events from the queue
   and gives them to the appenders behind, which compose the text and write it. The thread
   that logs pays for the queue only.

     Files := TRollingFileAppender.Create('file', '/var/log/shop/shop.log', Layout);
     Behind := TAsyncAppender.Create('async', 1024);
     Behind.AddTarget(Files);
     RootLogger().AddAppender(Behind);
     …
     LogRepository().CloseAll();     // before the program ends: writes what is still waiting

   What it costs: a line is on the disk a moment after the call that asked for it, and what is
   still in the queue when the program is killed (or ends without Close) is lost. The queue has
   a limit (Capacity): when it is full, with Blocking (the default) the thread that logs waits
   for room, so no line is lost and a slow disk slows the program down as it would without the
   queue; without Blocking the event is thrown away and counted (Discarded).

   Close writes everything that waits, stops the thread and closes the appenders behind; what
   is logged after Close goes straight to them, without the queue. The events keep their
   order. The context of an event is copied when it enters the queue, so the program can go on
   changing it. *)
unit logkit.async;

interface

uses
  SysUtils, Classes, Generics.Collections, DateUtils, logkit.lock, logkit.event, logkit.layout, logkit.appender, logkit.logger;

const
  LogAsyncDefaultCapacity = 1024;
  { with nothing in the queue the thread wakes this often, for the appenders behind (Idle) }
  LogAsyncIdleMillis = 1000;

type
  TAsyncAppender = class;

  TAsyncWorker = class(TThread)
  public
    Owner: TAsyncAppender;
  protected
    procedure Execute; override;
  end;

  TAsyncAppender = class(TLogAppender)
  private
    FTargets: TList<TLogAppender>;
    FQueueLock: TLogLock;
    { something entered the queue, or it is time to stop: for the thread }
    FSomething: TLogCondition;
    { the queue has room again, or everything was written: for those who wait }
    FRoom: TLogCondition;
    FPending: TList<TLogEvent>;
    FWorker: TAsyncWorker;
    FStopping, FClosed, FBusy: Boolean;
    FCapacity: Int;
    FDiscarded, FWaits: Int64;
    FHighest: Int;
    procedure Work;
    procedure Direct(Event: TLogEvent);
    function CopyOf(Event: TLogEvent): TLogEvent;
  protected
    procedure DoReopen; override;
    procedure DoClose; override;
  public
    { True (the default): when the queue is full the thread that logs waits. False: the
      event is thrown away and counted in Discarded. }
    Blocking: Boolean;
    constructor Create(const AName: string; ACapacity: Int = LogAsyncDefaultCapacity);
    { An appender behind the queue. To be called before the first event. }
    procedure AddTarget(Target: TLogAppender);
    function Targets: TList<TLogAppender>;
    procedure Append(Event: TLogEvent); override;
    { Returns when everything that was in the queue has been given to the appenders behind. }
    procedure Flush;
    property Capacity: Int read FCapacity;
    { Events thrown away because the queue was full (never with Blocking). }
    property Discarded: Int64 read FDiscarded;
    { How many times a thread had to wait for room (only with Blocking). }
    property Waits: Int64 read FWaits;
    { The most events the queue held at once. }
    property Highest: Int read FHighest;
  end;

{ How many events the queues of this repository have thrown away so far: for a program that
  wants to say so somewhere. The count starts again with the appenders of a new configuration. }
function LogAsyncDiscarded(Repository: TLogRepository): Int64;

implementation

function LogAsyncDiscarded(Repository: TLogRepository): Int64;
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  Result := 0;
  All := Repository.Appenders();
  for Index := 0 to All.Count - 1 do
    if All[Index] is TAsyncAppender then
      Result := Result + TAsyncAppender(All[Index]).Discarded;
end;

procedure TAsyncWorker.Execute;
begin
  Owner.Work();
end;

constructor TAsyncAppender.Create(const AName: string; ACapacity: Int = LogAsyncDefaultCapacity);
begin
  inherited Create(AName, nil);
  FTargets := TList<TLogAppender>.Create();
  FQueueLock := TLogLock.Create();
  FSomething := TLogCondition.Create(FQueueLock);
  FRoom := TLogCondition.Create(FQueueLock);
  FPending := TList<TLogEvent>.Create();
  FWorker := nil;
  FStopping := False;
  FClosed := False;
  FBusy := False;
  FCapacity := ACapacity;
  if FCapacity < 1 then
    FCapacity := 1;
  FDiscarded := 0;
  FWaits := 0;
  FHighest := 0;
  Blocking := True;
end;

procedure TAsyncAppender.AddTarget(Target: TLogAppender);
begin
  if (Target = nil) or (Target = Self) then
    Exit;
  FQueueLock.Lock();
  try
    FTargets.Add(Target);
  finally
    FQueueLock.Unlock();
  end;
end;

function TAsyncAppender.Targets: TList<TLogAppender>;
var
  Index: Int;
begin
  Result := TList<TLogAppender>.Create();
  FQueueLock.Lock();
  try
    for Index := 0 to FTargets.Count - 1 do
      Result.Add(FTargets[Index]);
  finally
    FQueueLock.Unlock();
  end;
end;

{ The event as it is now: the lists of the context belong to whoever logs, and may change. }
function TAsyncAppender.CopyOf(Event: TLogEvent): TLogEvent;
var
  Index: Int;
begin
  if (Event.ContextKeys = nil) or (Event.ContextValues = nil) then
    Exit(Event);
  Result := TLogEvent.Create();
  Result.Level := Event.Level;
  Result.LoggerName := Event.LoggerName;
  Result.Message := Event.Message;
  Result.Moment := Event.Moment;
  Result.ErrorClass := Event.ErrorClass;
  Result.ErrorMessage := Event.ErrorMessage;
  Result.ContextKeys := TList<String>.Create();
  Result.ContextValues := TList<String>.Create();
  for Index := 0 to Event.ContextKeys.Count - 1 do
    if Index < Event.ContextValues.Count then
    begin
      Result.ContextKeys.Add(Event.ContextKeys[Index]);
      Result.ContextValues.Add(Event.ContextValues[Index]);
    end;
end;

{ Without the queue: after Close. The appenders behind have their own locks. }
procedure TAsyncAppender.Direct(Event: TLogEvent);
var
  Index: Int;
begin
  for Index := 0 to FTargets.Count - 1 do
    FTargets[Index].Append(Event);
end;

procedure TAsyncAppender.Append(Event: TLogEvent);
var
  Queued: TLogEvent;
  Straight: Boolean;
begin
  if (Event.Level = llOff) or (Ord(Event.Level) < Ord(Threshold)) then
    Exit;
  Queued := CopyOf(Event);
  Straight := False;
  FQueueLock.Lock();
  try
    if FClosed or FStopping then
      Straight := True
    else
    begin
      if FWorker = nil then
      begin
        FWorker := TAsyncWorker.Create(True);
        FWorker.Owner := Self;
        FWorker.Start();
      end;
      if FPending.Count >= FCapacity then
      begin
        if not Blocking then
        begin
          FDiscarded := FDiscarded + 1;
          Exit;
        end;
        FWaits := FWaits + 1;
        while (FPending.Count >= FCapacity) and not FStopping and not FClosed do
          FRoom.Wait();
        if FStopping or FClosed then
          Straight := True;
      end;
      if not Straight then
      begin
        FPending.Add(Queued);
        if FPending.Count > FHighest then
          FHighest := FPending.Count;
        FSomething.Signal();
      end;
    end;
  finally
    FQueueLock.Unlock();
  end;
  if Straight then
    Direct(Queued);
end;

{ The thread: takes all that waits at once, and writes it with the queue free again. }
procedure TAsyncAppender.Work;
var
  Batch: TList<TLogEvent>;
  Index, Position: Int;
  Moment: TInstant;
begin
  while True do
  begin
    Batch := nil;
    FQueueLock.Lock();
    try
      FBusy := False;
      FRoom.Broadcast();
      { woken by an event, by the end, or by the time: a wake-up for nothing does no harm }
      if (FPending.Count = 0) and not FStopping then
        FSomething.TimedWait(LogAsyncIdleMillis);
      if (FPending.Count = 0) and FStopping then
        Exit;
      if FPending.Count > 0 then
      begin
        Batch := FPending;
        FPending := TList<TLogEvent>.Create();
        FBusy := True;
        FRoom.Broadcast();
      end;
    finally
      FQueueLock.Unlock();
    end;
    if Batch = nil then
    begin
      { nothing has come for a while: the appenders behind do what they had left for later.
        Nothing is created here: this happens once a second for as long as the program lives }
      Moment := InstantNow();
      for Position := 0 to FTargets.Count - 1 do
        try
          FTargets[Position].Idle(Moment);
        except
          on E: Exception do
            { an appender that fails here has counted it itself }
            Index := 0;
        end;
    end
    else
      for Index := 0 to Batch.Count - 1 do
      begin
        for Position := 0 to FTargets.Count - 1 do
          try
            FTargets[Position].Append(Batch[Index]);
          except
            on E: Exception do
              FFailures := FFailures + 1;
          end;
        FWritten := FWritten + 1;
      end;
  end;
end;

procedure TAsyncAppender.Flush;
begin
  FQueueLock.Lock();
  try
    while ((FPending.Count > 0) or FBusy) and (FWorker <> nil) do
      FRoom.Wait();
  finally
    FQueueLock.Unlock();
  end;
end;

procedure TAsyncAppender.DoReopen;
var
  Index: Int;
begin
  for Index := 0 to FTargets.Count - 1 do
    FTargets[Index].Reopen();
end;

procedure TAsyncAppender.DoClose;
var
  Worker: TAsyncWorker;
  Index: Int;
begin
  FQueueLock.Lock();
  try
    Worker := FWorker;
    FStopping := True;
    FSomething.Broadcast();
    FRoom.Broadcast();
  finally
    FQueueLock.Unlock();
  end;
  { the thread writes what is left and ends }
  if Worker <> nil then
    Worker.WaitFor();
  FQueueLock.Lock();
  try
    FWorker := nil;
    FClosed := True;
    FStopping := False;
    FBusy := False;
    FRoom.Broadcast();
  finally
    FQueueLock.Unlock();
  end;
  if Worker <> nil then
    Worker.Owner := nil;
  for Index := 0 to FTargets.Count - 1 do
    FTargets[Index].Close();
end;

end.
