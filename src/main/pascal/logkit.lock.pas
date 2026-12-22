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
  end;

implementation

function pthread_mutex_init(Mutex, Attributes: Pointer): Int32; external name 'pthread_mutex_init';
function pthread_mutex_destroy(Mutex: Pointer): Int32; external name 'pthread_mutex_destroy';
function pthread_mutex_lock(Mutex: Pointer): Int32; external name 'pthread_mutex_lock';
function pthread_mutex_unlock(Mutex: Pointer): Int32; external name 'pthread_mutex_unlock';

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

end.
