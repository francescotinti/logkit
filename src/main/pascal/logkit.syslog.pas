(* The layout of syslog messages, for a TSocketAppender that sends to a syslog server
   (rsyslog, syslog-ng, the collector of a cloud). It is log4j's SyslogAppender: its type in a
   configuration, Syslog, is a socket appender with this layout.

   RFC 5424 (Rfc5424 = True):

     <134>1 2026-12-22T11:05:09.102+00:00 web1 shop 4242 - [mdc@32473 logger="shop.orders" request="7f3a"] paid

   that is <priority>version, moment, host, application, process, message id (always -),
   structured data (the logger's name, when IncludeLogger, and the context of the event, when
   IncludeContext; - when there is neither) and the message. The priority is facility * 8 + severity; the severity comes from the level:
   FATAL 2 (critical), ERROR 3, WARN 4, INFO 6, DEBUG and TRACE 7.

   BSD, the old format of RFC 3164 (Rfc5424 = False), with no year, no fraction and no context:

     <134>Dec 22 11:05:09 web1 shop[4242]: shop.orders - paid

   (the logger's name in front of the message, when IncludeLogger). An exception logged with
   the message follows it: "paid EDbError: database is locked".
   A message is always one line: control characters, ends of line among them, become spaces.
   NewLine adds an end of line after each message: over TCP that is how a server tells where
   one ends (the other way of RFC 6587, the length in front, is not here); over UDP a datagram
   is a message and nothing is added. *)
unit logkit.syslog;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, logkit.event, logkit.layout;

const
  { the enterprise number reserved for examples (RFC 5612): say your own if you have one }
  LogSyslogExampleEnterprise = 32473;

type
  TSyslogLayout = class(TLogLayout)
  private
    function Header(const Text: string; Longest: Int): string;
    function StructuredData(Event: TLogEvent): string;
    function OldMoment(Moment: TInstant; Zone: TTimeZoneOffset): string;
  public
    Rfc5424: Boolean;
    { 0 to 23: LogSyslogFacility gives the number of a name }
    Facility: Int;
    { '' is written as - (RFC 5424) or left out (BSD) }
    AppName, HostName, ProcessId: string;
    { the logger's name: first of the structured data (RFC 5424), in front of the message (BSD) }
    IncludeLogger: Boolean;
    IncludeContext: Boolean;
    ContextId: string;
    EnterpriseNumber: Int;
    NewLine: Boolean;
    { True (the default): the moment in the time of the place. False: with Offset. }
    LocalTime: Boolean;
    Offset: TTimeZoneOffset;
    { The name of this machine and the number of this process are filled in. }
    constructor Create(ARfc5424: Boolean);
    function Format(Event: TLogEvent): string; override;
  end;

{ KERN USER MAIL DAEMON AUTH SYSLOG LPR NEWS UUCP CRON AUTHPRIV FTP NTP LOG_AUDIT LOG_ALERT CLOCK
  LOCAL0 … LOCAL7; case does not count. }
function LogSyslogFacility(const Name: string; out Facility: Int): Boolean;
function LogSyslogSeverity(Level: TLogLevel): Int;
{ The name of this machine as the system gives it; '' if it does not. }
function LogHostName: string;

implementation

const
  FacilityNames = 'KERN USER MAIL DAEMON AUTH SYSLOG LPR NEWS UUCP CRON AUTHPRIV FTP NTP LOG_AUDIT LOG_ALERT CLOCK '
    + 'LOCAL0 LOCAL1 LOCAL2 LOCAL3 LOCAL4 LOCAL5 LOCAL6 LOCAL7';
  MonthNames = 'JanFebMarAprMayJunJulAugSepOctNovDec';

function c_gethostname(Buffer: Pointer; Size: Int64): Int32; external name 'gethostname';

function LogSyslogFacility(const Name: string; out Facility: Int): Boolean;
var
  All: TList<String>;
  Index: Int;
begin
  Facility := 0;
  All := SplitChar(FacilityNames, 32);
  for Index := 0 to All.Count - 1 do
    if All[Index] = UpperCase(Trim(Name)) then
    begin
      Facility := Index;
      Exit(True);
    end;
  Result := False;
end;

function LogSyslogSeverity(Level: TLogLevel): Int;
begin
  case Level of
    llFatal: Result := 2;
    llError: Result := 3;
    llWarn: Result := 4;
    llInfo: Result := 6;
  else
    Result := 7;
  end;
end;

function LogHostName: string;
var
  Buffer: array[0..255] of Byte;
  Builder: TStringBuilder;
  Index: Int;
begin
  Result := '';
  for Index := 0 to 255 do
    Buffer[Index] := 0;
  if c_gethostname(@Buffer, 255) <> 0 then
    Exit;
  Builder := TStringBuilder.Create();
  Index := 0;
  while (Index < 255) and (Buffer[Index] <> 0) do
  begin
    Builder.AppendByte(Buffer[Index]);
    Index := Index + 1;
  end;
  Result := Builder.ToString();
end;

{ One line: every control character becomes a space. }
function OneLine(const Text: string): string;
var
  Builder: TStringBuilder;
  Position, Code: Int;
begin
  Builder := TStringBuilder.Create();
  for Position := 0 to Length(Text) - 1 do
  begin
    Code := Text[Position];
    if (Code < 32) or (Code = 127) then
      Builder.AppendByte(32)
    else
      Builder.AppendByte(Code);
  end;
  Result := Builder.ToString();
end;

constructor TSyslogLayout.Create(ARfc5424: Boolean);
begin
  inherited Create();
  Rfc5424 := ARfc5424;
  Facility := 16;
  AppName := '';
  HostName := LogHostName();
  ProcessId := IntToStr(GetProcessID());
  IncludeLogger := True;
  IncludeContext := True;
  ContextId := 'mdc';
  EnterpriseNumber := LogSyslogExampleEnterprise;
  NewLine := False;
  LocalTime := True;
  Offset.TotalSeconds := 0;
end;

{ A field of the header: visible ASCII only (anything else becomes _), not longer than Longest,
  - when empty. }
function TSyslogLayout.Header(const Text: string; Longest: Int): string;
var
  Builder: TStringBuilder;
  Position, Code: Int;
begin
  if Text = '' then
    Exit('-');
  Builder := TStringBuilder.Create();
  for Position := 0 to Length(Text) - 1 do
    if Position < Longest then
    begin
      Code := Text[Position];
      if (Code < 33) or (Code > 126) then
        Builder.AppendByte(95)
      else
        Builder.AppendByte(Code);
    end;
  Result := Builder.ToString();
end;

(* [mdc@32473 request="7f3a" user="ann"]: a name is visible ASCII without = ] " and spaces, at
   most 32 bytes; in a value " \ and ] have a backslash in front. *)
function TSyslogLayout.StructuredData(Event: TLogEvent): string;
var
  Builder: TStringBuilder;
  Index, First, Last, Position, Code: Int;
  Name, Value: string;
  WithContext: Boolean;
begin
  WithContext := IncludeContext and (Event.ContextKeys <> nil) and (Event.ContextKeys.Count > 0);
  if not WithContext and not IncludeLogger then
    Exit('-');
  Builder := TStringBuilder.Create();
  Builder.Append('[' + Header(ContextId, 20) + '@' + IntToStr(EnterpriseNumber));
  { -1 is the logger's name, then the values of the context }
  First := 0;
  if IncludeLogger then
    First := -1;
  Last := -1;
  if WithContext then
    Last := Event.ContextKeys.Count - 1;
  for Index := First to Last do
  begin
    if Index < 0 then
      Name := 'logger'
    else
      Name := Header(Event.ContextKeys[Index], 32);
    Builder.AppendByte(32);
    for Position := 0 to Length(Name) - 1 do
    begin
      Code := Name[Position];
      if (Code = 61) or (Code = 93) or (Code = 34) then
        Builder.AppendByte(95)
      else
        Builder.AppendByte(Code);
    end;
    Builder.Append('="');
    if Index < 0 then
      Value := OneLine(Event.LoggerName)
    else
      Value := OneLine(Event.ContextValues[Index]);
    for Position := 0 to Length(Value) - 1 do
    begin
      Code := Value[Position];
      if (Code = 34) or (Code = 92) or (Code = 93) then
        Builder.AppendByte(92);
      Builder.AppendByte(Code);
    end;
    Builder.AppendByte(34);
  end;
  Builder.AppendByte(93);
  Result := Builder.ToString();
end;

{ Dec 22 11:05:09, and "Dec  2" for a day of one digit. }
function TSyslogLayout.OldMoment(Moment: TInstant; Zone: TTimeZoneOffset): string;
var
  Digits: string;
  Month: Int;
begin
  Digits := LogFormatMoment('MM dd HH:mm:ss', Moment, Zone);
  Month := StrToIntDef(Copy(Digits, 0, 2), 1);
  Result := Copy(MonthNames, (Month - 1) * 3, 3) + ' ';
  if Digits[3] = 48 then
    Result := Result + ' ' + Copy(Digits, 4, Length(Digits) - 4)
  else
    Result := Result + Copy(Digits, 3, Length(Digits) - 3);
end;

function TSyslogLayout.Format(Event: TLogEvent): string;
var
  Builder: TStringBuilder;
  Zone: TTimeZoneOffset;
  Message: string;
begin
  if LocalTime then
    Zone := SystemOffset()
  else
    Zone := Offset;
  Message := OneLine(Event.Message);
  if Event.HasError() then
  begin
    if Message <> '' then
      Message := Message + ' ';
    Message := Message + OneLine(Event.ErrorClass + ': ' + Event.ErrorMessage);
  end;
  Builder := TStringBuilder.Create();
  Builder.Append('<' + IntToStr(Facility * 8 + LogSyslogSeverity(Event.Level)) + '>');
  if Rfc5424 then
  begin
    Builder.Append('1 ' + LogFormatMoment('yyyy-MM-ddTHH:mm:ss.SSSXXX', Event.Moment, Zone));
    Builder.Append(' ' + Header(HostName, 255) + ' ' + Header(AppName, 48) + ' ' + Header(ProcessId, 128) + ' - ');
    Builder.Append(StructuredData(Event));
    if Message <> '' then
      Builder.Append(' ' + Message);
  end
  else
  begin
    Builder.Append(OldMoment(Event.Moment, Zone) + ' ' + Header(HostName, 255) + ' ');
    if AppName <> '' then
    begin
      Builder.Append(Header(AppName, 32));
      if ProcessId <> '' then
        Builder.Append('[' + Header(ProcessId, 20) + ']');
      Builder.Append(': ');
    end;
    if IncludeLogger and (Event.LoggerName <> '') then
      Builder.Append(OneLine(Event.LoggerName) + ' - ');
    Builder.Append(Message);
  end;
  if NewLine then
    Builder.AppendByte(10);
  Result := Builder.ToString();
end;

end.
