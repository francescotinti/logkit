(* What log4j calls the ThreadContext (MDC): values that every line of a piece of work carries —
   the identifier of a request, the user — written by %X{key} and by the JSON layout.

   Here it is not tied to the thread: in Blaise a fiber resumes on another thread, and a logging
   library should not bring the scheduler with it. The piece of work owns a TLogContext and logs
   through loggers bound to it:

     Context := TLogContext.Create();
     Context.Put('request', RequestId);
     Log := GetBoundLogger('shop.orders', Context);      (a small object: one per request is fine)
     Log.Info('order confirmed');                         (… carries request=…)
     Context.Put('user', UserName);                       (from here on, the user too)

   A context belongs to one piece of work: it is not protected for several threads at once. *)
unit logkit.context;

interface

uses
  SysUtils, Generics.Collections, logkit.event, logkit.logger;

type
  TLogContext = class
  private
    FKeys, FValues: TList<String>;
  public
    constructor Create;
    { Sets the value of a key, replacing the one it had. }
    procedure Put(const Key, Value: string);
    procedure Remove(const Key: string);
    { '' when the key is not there }
    function Get(const Key: string): string;
    function Has(const Key: string): Boolean;
    function Count: Int;
    procedure Clear;
    { The lists themselves, in the order the keys were first put: for the logger. }
    property Keys: TList<String> read FKeys;
    property Values: TList<String> read FValues;
  end;

  { A logger and a context together: every event it logs carries the context as it is at that
    moment. It has the methods of TLogger that log and ask. }
  TBoundLogger = class
  private
    FLogger: TLogger;
    FContext: TLogContext;
  public
    constructor Create(Logger: TLogger; Context: TLogContext);
    function IsEnabled(ALevel: TLogLevel): Boolean;
    function IsTraceEnabled: Boolean;
    function IsDebugEnabled: Boolean;
    function IsInfoEnabled: Boolean;
    procedure Log(ALevel: TLogLevel; const Message: string);
    procedure LogError(ALevel: TLogLevel; const Message: string; Problem: Exception);
    procedure Trace(const Message: string);
    procedure Debug(const Message: string);
    procedure Info(const Message: string);
    procedure Warn(const Message: string);
    procedure Error(const Message: string);
    procedure Fatal(const Message: string);
    property Logger: TLogger read FLogger;
    property Context: TLogContext read FContext;
  end;

{ The logger with this name of the program's repository, bound to a context. }
function GetBoundLogger(const Name: string; Context: TLogContext): TBoundLogger;

implementation

function GetBoundLogger(const Name: string; Context: TLogContext): TBoundLogger;
begin
  Result := TBoundLogger.Create(GetLogger(Name), Context);
end;

constructor TLogContext.Create;
begin
  inherited Create();
  FKeys := TList<String>.Create();
  FValues := TList<String>.Create();
end;

procedure TLogContext.Put(const Key, Value: string);
var
  Index: Int;
begin
  for Index := 0 to FKeys.Count - 1 do
    if FKeys[Index] = Key then
    begin
      FValues[Index] := Value;
      Exit;
    end;
  FKeys.Add(Key);
  FValues.Add(Value);
end;

procedure TLogContext.Remove(const Key: string);
var
  Index: Int;
begin
  for Index := 0 to FKeys.Count - 1 do
    if FKeys[Index] = Key then
    begin
      FKeys.Delete(Index);
      FValues.Delete(Index);
      Exit;
    end;
end;

function TLogContext.Get(const Key: string): string;
var
  Index: Int;
begin
  Result := '';
  for Index := 0 to FKeys.Count - 1 do
    if FKeys[Index] = Key then
      Exit(FValues[Index]);
end;

function TLogContext.Has(const Key: string): Boolean;
var
  Index: Int;
begin
  Result := False;
  for Index := 0 to FKeys.Count - 1 do
    if FKeys[Index] = Key then
      Exit(True);
end;

function TLogContext.Count: Int;
begin
  Result := FKeys.Count;
end;

procedure TLogContext.Clear;
begin
  FKeys.Clear();
  FValues.Clear();
end;

constructor TBoundLogger.Create(Logger: TLogger; Context: TLogContext);
begin
  inherited Create();
  FLogger := Logger;
  FContext := Context;
  if FContext = nil then
    FContext := TLogContext.Create();
end;

function TBoundLogger.IsEnabled(ALevel: TLogLevel): Boolean;
begin
  Result := FLogger.IsEnabled(ALevel);
end;

function TBoundLogger.IsTraceEnabled: Boolean;
begin
  Result := FLogger.IsTraceEnabled();
end;

function TBoundLogger.IsDebugEnabled: Boolean;
begin
  Result := FLogger.IsDebugEnabled();
end;

function TBoundLogger.IsInfoEnabled: Boolean;
begin
  Result := FLogger.IsInfoEnabled();
end;

procedure TBoundLogger.LogError(ALevel: TLogLevel; const Message: string; Problem: Exception);
begin
  if FLogger.IsEnabled(ALevel) then
    FLogger.LogWith(ALevel, Message, Problem, FContext.Keys, FContext.Values);
end;

procedure TBoundLogger.Log(ALevel: TLogLevel; const Message: string);
begin
  LogError(ALevel, Message, nil);
end;

procedure TBoundLogger.Trace(const Message: string);
begin
  LogError(llTrace, Message, nil);
end;

procedure TBoundLogger.Debug(const Message: string);
begin
  LogError(llDebug, Message, nil);
end;

procedure TBoundLogger.Info(const Message: string);
begin
  LogError(llInfo, Message, nil);
end;

procedure TBoundLogger.Warn(const Message: string);
begin
  LogError(llWarn, Message, nil);
end;

procedure TBoundLogger.Error(const Message: string);
begin
  LogError(llError, Message, nil);
end;

procedure TBoundLogger.Fatal(const Message: string);
begin
  LogError(llFatal, Message, nil);
end;

end.
