{ Loggers, as in log4j.

  A logger has a name made of pieces separated by dots (shop.orders.payment). Its parent is the
  logger of the nearest shorter name that exists (shop.orders, else shop, else the root), whenever
  each of them was created. A logger with no level of its own takes its parent's. An event that
  passes the level goes to the logger's appenders and then, if the logger is additive (it is,
  unless told otherwise), to its parent's, and so on up to the root.

    Orders := GetLogger('shop.orders');
    if Orders.IsDebugEnabled() then
      Orders.Debug('basket: ' + Describe(Basket));     (the text is built only if it is wanted)
    Orders.Error('payment refused');
    Orders.LogError(llError, 'payment failed', Problem);   (with the exception)

  The level test costs a comparison and takes no lock. Delivering an event, and every change
  (levels, appenders), happens under the repository's lock: lines from several threads never
  mix, and a change is seen whole. Keep the logger in a variable: GetLogger searches by name. }
unit logkit.logger;

interface

uses
  SysUtils, Generics.Collections, DateUtils, logkit.lock, logkit.event, logkit.layout, logkit.appender;

const
  LogRootName = 'root';

type
  TLogRepository = class;

  TLogger = class
  private
    FName: string;
    [Unretained] FRepository: TLogRepository;
    FParent: TLogger;
    FLevel: TLogLevel;
    FHasLevel, FAdditive: Boolean;
    { the level in force, as a number: read without the lock }
    FEffective: Int;
    FAppenders: TList<TLogAppender>;
  public
    constructor Create(Repository: TLogRepository; const AName: string);
    function IsEnabled(ALevel: TLogLevel): Boolean;
    function IsTraceEnabled: Boolean;
    function IsDebugEnabled: Boolean;
    function IsInfoEnabled: Boolean;
    procedure Log(ALevel: TLogLevel; const Message: string);
    { With the exception that caused it (nil: none). }
    procedure LogError(ALevel: TLogLevel; const Message: string; Problem: Exception);
    (* With values attached to the event (a request identifier, a user), for %X{key} and for
       the layouts that write them all. The two lists go together; nil: none. *)
    procedure LogWith(ALevel: TLogLevel; const Message: string; Problem: Exception; ContextKeys, ContextValues: TList<String>);
    procedure Trace(const Message: string);
    procedure Debug(const Message: string);
    procedure Info(const Message: string);
    procedure Warn(const Message: string);
    procedure Error(const Message: string);
    procedure Fatal(const Message: string);
    { The level in force: its own, or the one it takes from above. }
    function Level: TLogLevel;
    { Its own level; from then on it no longer follows its parent. }
    procedure SetLevel(ALevel: TLogLevel);
    { Back to following its parent. The root goes back to llInfo. }
    procedure InheritLevel;
    function HasOwnLevel: Boolean;
    procedure AddAppender(Appender: TLogAppender);
    procedure RemoveAppenders;
    { A copy of the list. }
    function Appenders: TList<TLogAppender>;
    { False: what this logger writes does not go on to its parent's appenders. }
    procedure SetAdditive(Value: Boolean);
    function Additive: Boolean;
    function Parent: TLogger;
    property Name: string read FName;
  end;

  TLogRepository = class
  private
    FLock: TLogLock;
    FRoot: TLogger;
    FNames: TList<String>;
    FLoggers: TList<TLogger>;
    function ParentOf(const Name: string): TLogger;
    procedure Recompute;
    procedure Deliver(Logger: TLogger; Event: TLogEvent);
    function EveryAppender: TList<TLogAppender>;
  public
    constructor Create;
    function Root: TLogger;
    { The logger with this name, created if it is not there. '' and "root" are the root. }
    function GetLogger(const Name: string): TLogger;
    { The names of the loggers created so far, without the root. }
    function LoggerNames: TList<String>;
    { As at the start: no appenders (those there are closed), no levels of their own, all
      additive, the root at llInfo. The loggers stay, so whoever holds one still has it. }
    procedure Reset;
    { Every appender some logger has, each once: a copy of the list. }
    function Appenders: TList<TLogAppender>;
    { Reopen and Close of every appender, each once. }
    procedure ReopenAll;
    procedure CloseAll;
  end;

{ The repository of the program, and its loggers. }
function LogRepository: TLogRepository;
function GetLogger(const Name: string): TLogger;
function RootLogger: TLogger;

implementation

var
  Shared: TLogRepository;

function LogRepository: TLogRepository;
begin
  Result := Shared;
end;

function GetLogger(const Name: string): TLogger;
begin
  Result := Shared.GetLogger(Name);
end;

function RootLogger: TLogger;
begin
  Result := Shared.Root();
end;

{ ---- TLogger ---- }

constructor TLogger.Create(Repository: TLogRepository; const AName: string);
begin
  inherited Create();
  FRepository := Repository;
  FName := AName;
  FParent := nil;
  FLevel := llInfo;
  FHasLevel := False;
  FAdditive := True;
  FEffective := Ord(llInfo);
  FAppenders := TList<TLogAppender>.Create();
end;

function TLogger.IsEnabled(ALevel: TLogLevel): Boolean;
begin
  Result := (ALevel <> llOff) and (Ord(ALevel) >= FEffective);
end;

function TLogger.IsTraceEnabled: Boolean;
begin
  Result := Ord(llTrace) >= FEffective;
end;

function TLogger.IsDebugEnabled: Boolean;
begin
  Result := Ord(llDebug) >= FEffective;
end;

function TLogger.IsInfoEnabled: Boolean;
begin
  Result := Ord(llInfo) >= FEffective;
end;

procedure TLogger.LogWith(ALevel: TLogLevel; const Message: string; Problem: Exception; ContextKeys, ContextValues: TList<String>);
var
  Event: TLogEvent;
begin
  if (ALevel = llOff) or (Ord(ALevel) < FEffective) then
    Exit;
  Event := TLogEvent.Create();
  Event.Level := ALevel;
  Event.LoggerName := FName;
  Event.Message := Message;
  Event.Moment := InstantNow();
  Event.ErrorClass := '';
  Event.ErrorMessage := '';
  if Problem <> nil then
  begin
    Event.ErrorClass := Problem.ClassName;
    Event.ErrorMessage := Problem.Message;
  end;
  Event.ContextKeys := nil;
  Event.ContextValues := nil;
  if (ContextKeys <> nil) and (ContextValues <> nil) and (ContextKeys.Count = ContextValues.Count) and (ContextKeys.Count > 0) then
  begin
    Event.ContextKeys := ContextKeys;
    Event.ContextValues := ContextValues;
  end;
  FRepository.Deliver(Self, Event);
end;

procedure TLogger.LogError(ALevel: TLogLevel; const Message: string; Problem: Exception);
begin
  if Ord(ALevel) >= FEffective then
    LogWith(ALevel, Message, Problem, nil, nil);
end;

procedure TLogger.Log(ALevel: TLogLevel; const Message: string);
begin
  if Ord(ALevel) >= FEffective then
    LogWith(ALevel, Message, nil, nil, nil);
end;

procedure TLogger.Trace(const Message: string);
begin
  if Ord(llTrace) >= FEffective then
    LogWith(llTrace, Message, nil, nil, nil);
end;

procedure TLogger.Debug(const Message: string);
begin
  if Ord(llDebug) >= FEffective then
    LogWith(llDebug, Message, nil, nil, nil);
end;

procedure TLogger.Info(const Message: string);
begin
  if Ord(llInfo) >= FEffective then
    LogWith(llInfo, Message, nil, nil, nil);
end;

procedure TLogger.Warn(const Message: string);
begin
  if Ord(llWarn) >= FEffective then
    LogWith(llWarn, Message, nil, nil, nil);
end;

procedure TLogger.Error(const Message: string);
begin
  if Ord(llError) >= FEffective then
    LogWith(llError, Message, nil, nil, nil);
end;

procedure TLogger.Fatal(const Message: string);
begin
  if Ord(llFatal) >= FEffective then
    LogWith(llFatal, Message, nil, nil, nil);
end;

function TLogger.Level: TLogLevel;
begin
  Result := TLogLevel(FEffective);
end;

function TLogger.HasOwnLevel: Boolean;
begin
  Result := FHasLevel;
end;

procedure TLogger.SetLevel(ALevel: TLogLevel);
begin
  FRepository.FLock.Lock();
  try
    FLevel := ALevel;
    FHasLevel := True;
    FRepository.Recompute();
  finally
    FRepository.FLock.Unlock();
  end;
end;

procedure TLogger.InheritLevel;
begin
  FRepository.FLock.Lock();
  try
    FLevel := llInfo;
    FHasLevel := False;
    FRepository.Recompute();
  finally
    FRepository.FLock.Unlock();
  end;
end;

procedure TLogger.AddAppender(Appender: TLogAppender);
var
  Index: Int;
  Present: Boolean;
begin
  if Appender = nil then
    Exit;
  FRepository.FLock.Lock();
  try
    Present := False;
    for Index := 0 to FAppenders.Count - 1 do
      if FAppenders[Index] = Appender then
        Present := True;
    if not Present then
      FAppenders.Add(Appender);
  finally
    FRepository.FLock.Unlock();
  end;
end;

procedure TLogger.RemoveAppenders;
begin
  FRepository.FLock.Lock();
  try
    FAppenders.Clear();
  finally
    FRepository.FLock.Unlock();
  end;
end;

function TLogger.Appenders: TList<TLogAppender>;
var
  Index: Int;
begin
  Result := TList<TLogAppender>.Create();
  FRepository.FLock.Lock();
  try
    for Index := 0 to FAppenders.Count - 1 do
      Result.Add(FAppenders[Index]);
  finally
    FRepository.FLock.Unlock();
  end;
end;

procedure TLogger.SetAdditive(Value: Boolean);
begin
  FRepository.FLock.Lock();
  FAdditive := Value;
  FRepository.FLock.Unlock();
end;

function TLogger.Additive: Boolean;
begin
  Result := FAdditive;
end;

function TLogger.Parent: TLogger;
begin
  FRepository.FLock.Lock();
  Result := FParent;
  FRepository.FLock.Unlock();
end;

{ ---- TLogRepository ---- }

constructor TLogRepository.Create;
begin
  inherited Create();
  FLock := TLogLock.Create();
  FNames := TList<String>.Create();
  FLoggers := TList<TLogger>.Create();
  FRoot := TLogger.Create(Self, LogRootName);
end;

function TLogRepository.Root: TLogger;
begin
  Result := FRoot;
end;

{ The existing logger with the longest name that is a prefix of Name up to a dot; with the
  lock held. }
function TLogRepository.ParentOf(const Name: string): TLogger;
var
  Index, Best: Int;
  Candidate: string;
begin
  Result := FRoot;
  Best := -1;
  for Index := 0 to FNames.Count - 1 do
  begin
    Candidate := FNames[Index];
    if (Length(Candidate) < Length(Name)) and (Length(Candidate) > Best)
      and (Copy(Name, 0, Length(Candidate) + 1) = Candidate + '.') then
    begin
      Best := Length(Candidate);
      Result := FLoggers[Index];
    end;
  end;
end;

{ The level in force of every logger; with the lock held. A parent's name is shorter than its
  children's, but the list is in order of creation: each one climbs by itself. }
procedure TLogRepository.Recompute;
var
  Index: Int;
  Current: TLogger;
begin
  FRoot.FEffective := Ord(FRoot.FLevel);
  for Index := 0 to FLoggers.Count - 1 do
  begin
    Current := FLoggers[Index];
    while (Current <> nil) and not Current.FHasLevel and (Current <> FRoot) do
      Current := Current.FParent;
    if Current = nil then
      Current := FRoot;
    FLoggers[Index].FEffective := Ord(Current.FLevel);
  end;
end;

function TLogRepository.GetLogger(const Name: string): TLogger;
var
  Wanted: string;
  Index: Int;
begin
  Wanted := Trim(Name);
  if (Wanted = '') or (LowerCase(Wanted) = LogRootName) then
    Exit(FRoot);
  FLock.Lock();
  try
    for Index := 0 to FNames.Count - 1 do
      if FNames[Index] = Wanted then
        Exit(FLoggers[Index]);
    Result := TLogger.Create(Self, Wanted);
    Result.FParent := ParentOf(Wanted);
    { those created before it, under its name, are now its children }
    for Index := 0 to FNames.Count - 1 do
      if (Copy(FNames[Index], 0, Length(Wanted) + 1) = Wanted + '.') and (ParentOf(FNames[Index]) = Result.FParent) then
        FLoggers[Index].FParent := Result;
    FNames.Add(Wanted);
    FLoggers.Add(Result);
    Recompute();
  finally
    FLock.Unlock();
  end;
end;

function TLogRepository.LoggerNames: TList<String>;
var
  Index: Int;
begin
  Result := TList<String>.Create();
  FLock.Lock();
  try
    for Index := 0 to FNames.Count - 1 do
      Result.Add(FNames[Index]);
  finally
    FLock.Unlock();
  end;
end;

(* The lock of the repository is held only to see which appenders the event goes to; each
   appender then composes the text outside any lock and writes it under its own. Threads that
   log to different files do not wait for each other, and those on the same file wait only for
   the write. *)
procedure TLogRepository.Deliver(Logger: TLogger; Event: TLogEvent);
var
  Current: TLogger;
  Index: Int;
  First: TLogAppender;
  Others: TList<TLogAppender>;
begin
  First := nil;
  Others := nil;
  FLock.Lock();
  try
    Current := Logger;
    while Current <> nil do
    begin
      for Index := 0 to Current.FAppenders.Count - 1 do
        if First = nil then
          First := Current.FAppenders[Index]
        else
        begin
          if Others = nil then
            Others := TList<TLogAppender>.Create();
          Others.Add(Current.FAppenders[Index]);
        end;
      if not Current.FAdditive then
        Current := nil
      else
        Current := Current.FParent;
    end;
  finally
    FLock.Unlock();
  end;
  if First <> nil then
    First.Append(Event);
  if Others <> nil then
    for Index := 0 to Others.Count - 1 do
      Others[Index].Append(Event);
end;

{ Every appender once, also when several loggers share it; with the lock held. }
function TLogRepository.EveryAppender: TList<TLogAppender>;
var
  Index, Position, Seen: Int;
  Current: TLogger;
  Present: Boolean;
begin
  Result := TList<TLogAppender>.Create();
  for Index := -1 to FLoggers.Count - 1 do
  begin
    if Index < 0 then
      Current := FRoot
    else
      Current := FLoggers[Index];
    for Position := 0 to Current.FAppenders.Count - 1 do
    begin
      Present := False;
      for Seen := 0 to Result.Count - 1 do
        if Result[Seen] = Current.FAppenders[Position] then
          Present := True;
      if not Present then
        Result.Add(Current.FAppenders[Position]);
    end;
  end;
end;

function TLogRepository.Appenders: TList<TLogAppender>;
begin
  FLock.Lock();
  try
    Result := EveryAppender();
  finally
    FLock.Unlock();
  end;
end;

procedure TLogRepository.Reset;
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  FLock.Lock();
  try
    All := EveryAppender();
    for Index := 0 to All.Count - 1 do
      All[Index].Close();
    for Index := -1 to FLoggers.Count - 1 do
    begin
      if Index < 0 then
      begin
        FRoot.FAppenders.Clear();
        FRoot.FLevel := llInfo;
        FRoot.FHasLevel := False;
        FRoot.FAdditive := True;
      end
      else
      begin
        FLoggers[Index].FAppenders.Clear();
        FLoggers[Index].FLevel := llInfo;
        FLoggers[Index].FHasLevel := False;
        FLoggers[Index].FAdditive := True;
      end;
    end;
    Recompute();
  finally
    FLock.Unlock();
  end;
end;

procedure TLogRepository.ReopenAll;
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  FLock.Lock();
  try
    All := EveryAppender();
    for Index := 0 to All.Count - 1 do
      All[Index].Reopen();
  finally
    FLock.Unlock();
  end;
end;

procedure TLogRepository.CloseAll;
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  FLock.Lock();
  try
    All := EveryAppender();
    for Index := 0 to All.Count - 1 do
      All[Index].Close();
  finally
    FLock.Unlock();
  end;
end;

initialization
  Shared := TLogRepository.Create();

end.
