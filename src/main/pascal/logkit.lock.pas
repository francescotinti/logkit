{ A lock for what several threads share, on top of the system mutex.

  Rule: between Lock and Unlock nothing is done that suspends a fiber (network, FiberSleep): a
  suspended fiber resumes on another thread, and the mutex must be released by the thread that
  took it. Writing to a file blocks the thread, it does not suspend the fiber. }
unit logkit.lock;

interface

type
  TLogLock = class
  private
    { the space of a pthread_mutex_t: 40 bytes on Linux x86_64, here 64 }
    FMutex: array[0..7] of Int64;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Lock;
    procedure Unlock;
    { For TLogCondition. }
    function Handle: Pointer;
  end;

  { Something to wait for, together with a lock: Wait is called with the lock held, gives it
    back while the thread sleeps and takes it again before returning. Who wakes it calls
    Signal (one of those waiting) or Broadcast (all), and the one woken looks again at what it
    was waiting for: a wake-up can come for nothing. It is the thread that waits, not a fiber. }
  TLogCondition = class
  private
    { the space of a pthread_cond_t: 48 bytes on Linux x86_64, here 64 }
    FCondition: array[0..7] of Int64;
    FLock: TLogLock;
  public
    constructor Create(ALock: TLogLock);
    destructor Destroy; override;
    procedure Wait;
    { As Wait, for Milliseconds at most. False when the time passed and nobody had woken it. }
    function TimedWait(Milliseconds: Int): Boolean;
    procedure Signal;
    procedure Broadcast;
  end;

implementation

function pthread_mutex_init(Mutex, Attributes: Pointer): Int32; external name 'pthread_mutex_init';
function pthread_mutex_destroy(Mutex: Pointer): Int32; external name 'pthread_mutex_destroy';
function pthread_mutex_lock(Mutex: Pointer): Int32; external name 'pthread_mutex_lock';
function pthread_mutex_unlock(Mutex: Pointer): Int32; external name 'pthread_mutex_unlock';
function pthread_cond_init(Condition, Attributes: Pointer): Int32; external name 'pthread_cond_init';
function pthread_cond_destroy(Condition: Pointer): Int32; external name 'pthread_cond_destroy';
function pthread_cond_wait(Condition, Mutex: Pointer): Int32; external name 'pthread_cond_wait';
function pthread_cond_timedwait(Condition, Mutex, Deadline: Pointer): Int32; external name 'pthread_cond_timedwait';
function clock_gettime(Clock: Int32; Moment: Pointer): Int32; external name 'clock_gettime';
function pthread_cond_signal(Condition: Pointer): Int32; external name 'pthread_cond_signal';
function pthread_cond_broadcast(Condition: Pointer): Int32; external name 'pthread_cond_broadcast';

constructor TLogLock.Create;
begin
  inherited Create();
  pthread_mutex_init(@FMutex[0], nil);
end;

destructor TLogLock.Destroy;
begin
  pthread_mutex_destroy(@FMutex[0]);
  inherited Destroy();
end;

procedure TLogLock.Lock;
begin
  pthread_mutex_lock(@FMutex[0]);
end;

procedure TLogLock.Unlock;
begin
  pthread_mutex_unlock(@FMutex[0]);
end;

function TLogLock.Handle: Pointer;
begin
  Result := @FMutex[0];
end;

constructor TLogCondition.Create(ALock: TLogLock);
begin
  inherited Create();
  FLock := ALock;
  pthread_cond_init(@FCondition[0], nil);
end;

destructor TLogCondition.Destroy;
begin
  pthread_cond_destroy(@FCondition[0]);
  inherited Destroy();
end;

procedure TLogCondition.Wait;
begin
  pthread_cond_wait(@FCondition[0], FLock.Handle());
end;

function TLogCondition.TimedWait(Milliseconds: Int): Boolean;
var
  { a struct timespec: seconds and nanoseconds, of the clock of the wall (0), the one a
    condition waits on when nothing else is said }
  Deadline: array[0..1] of Int64;
begin
  if Milliseconds < 1 then
    Milliseconds := 1;
  clock_gettime(0, @Deadline[0]);
  Deadline[0] := Deadline[0] + Milliseconds div 1000;
  Deadline[1] := Deadline[1] + Int64(Milliseconds mod 1000) * 1000000;
  if Deadline[1] >= 1000000000 then
  begin
    Deadline[0] := Deadline[0] + 1;
    Deadline[1] := Deadline[1] - 1000000000;
  end;
  Result := pthread_cond_timedwait(@FCondition[0], FLock.Handle(), @Deadline[0]) = 0;
end;

procedure TLogCondition.Signal;
begin
  pthread_cond_signal(@FCondition[0]);
end;

procedure TLogCondition.Broadcast;
begin
  pthread_cond_broadcast(@FCondition[0]);
end;

end.
