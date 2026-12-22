{ Levels, and the event a logger hands to its appenders. }
unit logkit.event;

interface

uses
  SysUtils, Generics.Collections, DateUtils;

type
  { In order of gravity. llOff is not the level of an event: a logger or an appender set to it
    lets nothing through. }
  TLogLevel = (llTrace, llDebug, llInfo, llWarn, llError, llFatal, llOff);

  TLogEvent = class
  public
    Level: TLogLevel;
    LoggerName, Message: string;
    Moment: TInstant;
    { the exception logged with the message, if any: its class and its message }
    ErrorClass, ErrorMessage: string;
    { what the caller attached to the event (a request identifier, a user): nil when nothing }
    ContextKeys, ContextValues: TList<String>;
    function HasError: Boolean;
    { '' when the key is not there }
    function ContextValue(const Key: string): string;
  end;

{ TRACE, DEBUG, INFO, WARN, ERROR, FATAL, OFF }
function LogLevelName(Level: TLogLevel): string;
{ Case does not count; ALL is TRACE, WARNING is WARN. False for anything else. }
function LogParseLevel(const Text: string; out Level: TLogLevel): Boolean;

implementation

function TLogEvent.HasError: Boolean;
begin
  Result := (ErrorClass <> '') or (ErrorMessage <> '');
end;

function TLogEvent.ContextValue(const Key: string): string;
var
  Index: Int;
begin
  Result := '';
  if ContextKeys = nil then
    Exit;
  for Index := 0 to ContextKeys.Count - 1 do
    if ContextKeys[Index] = Key then
      Exit(ContextValues[Index]);
end;

function LogLevelName(Level: TLogLevel): string;
begin
  case Level of
    llTrace: Result := 'TRACE';
    llDebug: Result := 'DEBUG';
    llInfo: Result := 'INFO';
    llWarn: Result := 'WARN';
    llError: Result := 'ERROR';
    llFatal: Result := 'FATAL';
  else
    Result := 'OFF';
  end;
end;

function LogParseLevel(const Text: string; out Level: TLogLevel): Boolean;
var
  Name: string;
begin
  Result := True;
  Level := llInfo;
  Name := UpperCase(Trim(Text));
  if (Name = 'TRACE') or (Name = 'ALL') then
    Level := llTrace
  else if Name = 'DEBUG' then
    Level := llDebug
  else if Name = 'INFO' then
    Level := llInfo
  else if (Name = 'WARN') or (Name = 'WARNING') then
    Level := llWarn
  else if Name = 'ERROR' then
    Level := llError
  else if Name = 'FATAL' then
    Level := llFatal
  else if Name = 'OFF' then
    Level := llOff
  else
    Result := False;
end;

end.
