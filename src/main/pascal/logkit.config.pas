(* Configuration from a text in the style of log4j2's .properties:

     property.folder = ${env:SHOP_LOGS:-/var/log/shop}

     appender.console.type = Console
     appender.console.layout.pattern = %d %-5p %c - %m%n

     appender.file.type = RollingFile
     appender.file.name = main
     appender.file.fileName = ${folder}/shop.log
     appender.file.layout.type = JsonLayout
     appender.file.policies.size.size = 10MB
     appender.file.policies.time.interval = 1
     appender.file.strategy.max = 14
     appender.file.filter.threshold.level = info

     rootLogger.level = info
     rootLogger.appenderRef.a.ref = console
     rootLogger.appenderRef.b.ref = main

     logger.orders.name = shop.orders
     logger.orders.level = debug
     logger.orders.additivity = false
     logger.orders.appenderRef.a.ref = main

   Appender types: Console (target = SYSTEM_ERR, the default, or SYSTEM_OUT), File, RollingFile
   (fileName; policies.size.size with KB, MB or GB; policies.time.interval = 1 for one file a
   day; strategy.max for how many are kept; filePattern = archive/shop.%d{yyyy-MM-dd}.%i.log
   for where the files put aside go and what they are called: with it the period of
   policies.time is the one of its %d, a month, a day, an hour), Memory (maxLines), Async
   (appenderRef.X.ref = the appenders it stands in front of; bufferSize, 1024 if not said;
   blocking = false to throw events away instead of waiting when the queue is full), SMTP (a
   mail for an error, sent the way the program says with LogMailUse: to; subject, a pattern;
   triggerLevel, error if not said; bufferSize, how many lines before the error go with it;
   burstSummarizingSeconds, to count the errors that repeat instead of sending each;
   maxPerHour), Socket (host, port; protocol = TCP, the default, UDP or SSL, with
   ssl.trustStore.location = a PEM file and ssl.hostName; connectTimeoutMillis,
   writeTimeoutMillis, reconnectionDelayMillis), Syslog (a Socket with the layout of syslog:
   format = RFC5424, the default, or BSD; facility, LOCAL0 if not said; appName; hostName;
   newLine; includeLogger; includeMDC, mdcId, enterpriseNumber for the context in RFC5424), Http
   (url, http:// or https:// with the same ssl. keys; method = POST, the default, or PUT;
   headers.NAME = value; contentType; batchSize and batchMillis to send the events in groups;
   connectTimeoutMillis, writeTimeoutMillis, readTimeoutMillis, reconnectionDelayMillis),
   Database (rows of a table, written the way the program says with LogDatabaseUse: tableName;
   connection, which database, for the program to read; columnMapping.X.name with
   columnMapping.X.pattern or columnMapping.X.isEventTimestamp = true, and nullIfEmpty;
   bufferSize, bufferMillis, reconnectIntervalMillis; no layout, and no literal). Layout types: PatternLayout (the
   default; pattern) and JsonLayout (layout.fixed.KEY = value adds a member to every line). An
   appender is referred to by its name, which is its identifier in the file unless "name" says
   otherwise. "rootLogger = info, console, main" is the short form.

   ${name} is a property of the file, ${env:NAME} a variable of the environment,
   ${env:NAME:-text} with what to use when it is not set. Lines starting with # or ! are comments.

   Nothing is applied unless everything is right: a key that is not known, a level that does
   not exist, a file that cannot be opened are an ELogConfig with the line, and the configuration
   in force stays as it was. Applying replaces all of it (TLogRepository.Reset). *)
unit logkit.config;

interface

uses
  SysUtils, StrUtils, Generics.Collections, IO.Files, logkit.event, logkit.layout, logkit.json, logkit.appender,
  logkit.async, logkit.mail, logkit.socket, logkit.syslog, logkit.http, logkit.database, logkit.logger;

type
  ELogConfig = class(Exception)
  public
    { the line of the text, from 1; 0 when it is not about one line }
    Line: Int;
    { what is wrong, without the line }
    Problem: string;
    constructor CreateAt(ALine: Int; const AProblem: string);
  end;

  { A configuration file that is read again when it changes. }
  TLogConfigFile = class
  private
    FRepository: TLogRepository;
    FFileName: string;
    FSeen: Boolean;
    FText: string;
  public
    constructor Create(Repository: TLogRepository; const FileName: string);
    { Reads the file and applies it; an ELogConfig if it cannot be read or is wrong. }
    procedure Load;
    { Load, if the text of the file is not the one of the last attempt (also a failed one: a
      wrong file is reported once, not at every call). True if it was applied. The file is read
      at every call: it is a small one, and its time of change is not precise enough to trust. }
    function ReloadIfChanged: Boolean;
    property FileName: string read FFileName;
  end;

{ Replaces the configuration of the repository with the one the text describes. }
procedure LogConfigure(Repository: TLogRepository; const Text: string);
procedure LogConfigureFile(Repository: TLogRepository; const FileName: string);
{ 10MB, 500KB, 1GB, or a number of bytes; false if it is not one of these. }
function LogParseSize(const Text: string; out Bytes: Int64): Boolean;

implementation

constructor ELogConfig.CreateAt(ALine: Int; const AProblem: string);
begin
  if ALine > 0 then
    inherited Create('log configuration, line ' + IntToStr(ALine) + ': ' + AProblem)
  else
    inherited Create('log configuration: ' + AProblem);
  Line := ALine;
  Problem := AProblem;
end;

function LogParseSize(const Text: string; out Bytes: Int64): Boolean;
var
  Clean, Digits: string;
  Position: Int;
  Factor: Int64;
begin
  Bytes := 0;
  Clean := UpperCase(Trim(Text));
  Position := 0;
  while (Position < Length(Clean)) and (Clean[Position] >= 48) and (Clean[Position] <= 57) do
    Position := Position + 1;
  Digits := Copy(Clean, 0, Position);
  Clean := Trim(Copy(Clean, Position, Length(Clean) - Position));
  if (Digits = '') or (Length(Digits) > 12) then
    Exit(False);
  if (Clean = '') or (Clean = 'B') then
    Factor := 1
  else if (Clean = 'KB') or (Clean = 'K') then
    Factor := 1024
  else if (Clean = 'MB') or (Clean = 'M') then
    Factor := 1024 * 1024
  else if (Clean = 'GB') or (Clean = 'G') then
    Factor := 1024 * 1024 * 1024
  else
    Exit(False);
  Bytes := StrToInt64Def(Digits, 0) * Factor;
  Result := True;
end;

type
  { The text as keys and values, each with its line. }
  TEntries = class
  public
    Keys, Values: TList<String>;
    Lines: TList<Int>;
    Used: TList<Boolean>;
    constructor Create;
    function Find(const Key: string): Int;
    { The value of a key, marked as used; '' if it is not there. }
    function Take(const Key: string): string;
    function LineOf(const Key: string): Int;
    { The line of the first key that starts with Prefix; 0 if there is none. }
    function LineOfPrefix(const Prefix: string): Int;
    { The distinct pieces that follow Prefix in the keys: for "appender." those are the
      identifiers of the appenders. In the order of the text. }
    function Children(const Prefix: string): TList<String>;
  end;

constructor TEntries.Create;
begin
  inherited Create();
  Keys := TList<String>.Create();
  Values := TList<String>.Create();
  Lines := TList<Int>.Create();
  Used := TList<Boolean>.Create();
end;

function TEntries.Find(const Key: string): Int;
var
  Index: Int;
begin
  Result := -1;
  for Index := 0 to Keys.Count - 1 do
    if Keys[Index] = Key then
      Exit(Index);
end;

function TEntries.Take(const Key: string): string;
var
  Index: Int;
begin
  Result := '';
  Index := Find(Key);
  if Index >= 0 then
  begin
    Used[Index] := True;
    Result := Values[Index];
  end;
end;

function TEntries.LineOf(const Key: string): Int;
var
  Index: Int;
begin
  Result := 0;
  Index := Find(Key);
  if Index >= 0 then
    Result := Lines[Index];
end;

function TEntries.LineOfPrefix(const Prefix: string): Int;
var
  Index: Int;
begin
  Result := 0;
  for Index := 0 to Keys.Count - 1 do
    if Copy(Keys[Index], 0, Length(Prefix)) = Prefix then
      Exit(Lines[Index]);
end;

function TEntries.Children(const Prefix: string): TList<String>;
var
  Index, Seen, Dot: Int;
  Rest, Piece: string;
  Present: Boolean;
begin
  Result := TList<String>.Create();
  for Index := 0 to Keys.Count - 1 do
    if Copy(Keys[Index], 0, Length(Prefix)) = Prefix then
    begin
      Rest := Copy(Keys[Index], Length(Prefix), Length(Keys[Index]) - Length(Prefix));
      Dot := Pos('.', Rest);
      if Dot >= 0 then
        Piece := Copy(Rest, 0, Dot)
      else
        Piece := Rest;
      Present := False;
      for Seen := 0 to Result.Count - 1 do
        if Result[Seen] = Piece then
          Present := True;
      if not Present and (Piece <> '') then
        Result.Add(Piece);
    end;
end;

(* ${name}, ${env:NAME}, ${env:NAME:-default}: replaced; a name that is not known is an error. *)
function Substitute(const Value: string; Line: Int; PropertyNames, PropertyValues: TList<String>): string;
var
  Builder: TStringBuilder;
  Position, Closing, Index, Fallback: Int;
  Name, Found, Default: string;
  Known: Boolean;
begin
  if Pos('${', Value) < 0 then
    Exit(Value);
  Builder := TStringBuilder.Create();
  Position := 0;
  while Position < Length(Value) do
  begin
    if (Value[Position] = 36) and (Position + 1 < Length(Value)) and (Value[Position + 1] = 123) then
    begin
      Closing := Position + 2;
      while (Closing < Length(Value)) and (Value[Closing] <> 125) do
        Closing := Closing + 1;
      if Closing >= Length(Value) then
        raise ELogConfig.CreateAt(Line, 'a ${ that is not closed');
      Name := Copy(Value, Position + 2, Closing - Position - 2);
      Known := False;
      Found := '';
      if Copy(Name, 0, 4) = 'env:' then
      begin
        Name := Copy(Name, 4, Length(Name) - 4);
        Default := '';
        Fallback := Pos(':-', Name);
        if Fallback >= 0 then
        begin
          Default := Copy(Name, Fallback + 2, Length(Name) - Fallback - 2);
          Name := Copy(Name, 0, Fallback);
          Known := True;
        end;
        Found := GetEnvironmentVariable(Name);
        if Found <> '' then
          Known := True
        else
          Found := Default;
        if not Known then
          raise ELogConfig.CreateAt(Line, 'the environment variable ' + Name + ' is not set');
      end
      else
      begin
        for Index := 0 to PropertyNames.Count - 1 do
          if PropertyNames[Index] = Name then
          begin
            Known := True;
            Found := PropertyValues[Index];
          end;
        if not Known then
          raise ELogConfig.CreateAt(Line, 'unknown property ${' + Name + '}');
      end;
      Builder.Append(Found);
      Position := Closing + 1;
    end
    else
    begin
      Builder.AppendByte(Value[Position]);
      Position := Position + 1;
    end;
  end;
  Result := Builder.ToString();
end;

function ReadEntries(const Text: string): TEntries;
var
  AllLines: TList<String>;
  Index, Separator, Position: Int;
  Row, Key, Value: string;
  PropertyNames, PropertyValues: TList<String>;
begin
  Result := TEntries.Create();
  PropertyNames := TList<String>.Create();
  PropertyValues := TList<String>.Create();
  AllLines := SplitChar(Text, 10);
  for Index := 0 to AllLines.Count - 1 do
  begin
    Row := Trim(AllLines[Index]);
    if (Row = '') or (Row[0] = 35) or (Row[0] = 33) then
      Continue;
    Separator := -1;
    for Position := 0 to Length(Row) - 1 do
      if (Separator < 0) and ((Row[Position] = 61) or (Row[Position] = 58)) then
        Separator := Position;
    if Separator <= 0 then
      raise ELogConfig.CreateAt(Index + 1, 'expected key = value');
    Key := Trim(Copy(Row, 0, Separator));
    Value := Substitute(Trim(Copy(Row, Separator + 1, Length(Row) - Separator - 1)), Index + 1, PropertyNames, PropertyValues);
    if Result.Find(Key) >= 0 then
      raise ELogConfig.CreateAt(Index + 1, 'the key ' + Key + ' is there twice');
    if Copy(Key, 0, 9) = 'property.' then
    begin
      PropertyNames.Add(Copy(Key, 9, Length(Key) - 9));
      PropertyValues.Add(Value);
      Continue;
    end;
    Result.Keys.Add(Key);
    Result.Values.Add(Value);
    Result.Lines.Add(Index + 1);
    Result.Used.Add(False);
  end;
end;

function NeedLevel(Entries: TEntries; const Key: string): TLogLevel;
begin
  if not LogParseLevel(Entries.Take(Key), Result) then
    raise ELogConfig.CreateAt(Entries.LineOf(Key), 'not a level: ' + Entries.Take(Key));
end;

function NeedNumber(Entries: TEntries; const Key: string; Lowest: Int): Int;
var
  Value: string;
begin
  Value := Entries.Take(Key);
  Result := StrToIntDef(Value, Lowest - 1);
  if (Result < Lowest) or (Length(Value) > 9) then
    raise ELogConfig.CreateAt(Entries.LineOf(Key), 'not a number from ' + IntToStr(Lowest) + ': ' + Value);
end;

function NeedBoolean(Entries: TEntries; const Key: string): Boolean;
var
  Value: string;
begin
  Value := LowerCase(Trim(Entries.Take(Key)));
  if (Value <> 'true') and (Value <> 'false') then
    raise ELogConfig.CreateAt(Entries.LineOf(Key), 'true or false, not: ' + Value);
  Result := Value = 'true';
end;

function BuildLayout(Entries: TEntries; const Prefix: string): TLogLayout;
var
  Kind, Pattern: string;
  Json: TJsonLayout;
  Fixed: TList<String>;
  Index: Int;
begin
  Kind := Entries.Take(Prefix + 'layout.type');
  if (Kind = '') or (Kind = 'PatternLayout') then
  begin
    Pattern := LogDefaultPattern;
    if Entries.Find(Prefix + 'layout.pattern') >= 0 then
      Pattern := Entries.Take(Prefix + 'layout.pattern');
    try
      Result := TPatternLayout.Create(Pattern);
    except
      on E: ELogPattern do
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'layout.pattern'), E.Message);
    end;
  end
  else if Kind = 'JsonLayout' then
  begin
    Json := TJsonLayout.Create();
    Fixed := Entries.Children(Prefix + 'layout.fixed.');
    for Index := 0 to Fixed.Count - 1 do
      Json.Fixed(Fixed[Index], Entries.Take(Prefix + 'layout.fixed.' + Fixed[Index]));
    Result := Json;
  end
  else
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'layout.type'), 'unknown layout type: ' + Kind);
end;

{ The keys of TLS, the same for every appender that connects: the PEM file of who signed the
  certificate of the other side, '' for the certificates of the system. Verifying cannot be
  turned off. }
function TakeTrustStore(Entries: TEntries; const Prefix: string): string;
begin
  if (Entries.Find(Prefix + 'ssl.verifyHostName') >= 0) and not NeedBoolean(Entries, Prefix + 'ssl.verifyHostName') then
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'ssl.verifyHostName'),
      'the certificate is always verified: for one of your own, ssl.trustStore.location = the PEM file of who signed it');
  Result := Trim(Entries.Take(Prefix + 'ssl.trustStore.location'));
  if (Result <> '') and (GetFileKind(Result) <> fkFile) then
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'ssl.trustStore.location'), 'no such file: ' + Result);
end;

function BuildAppender(Entries: TEntries; const Id: string; Opened: TList<TLogAppender>): TLogAppender;
var
  Prefix, Kind, Name, Target, FileName: string;
  Layout: TLogLayout;
  Rolling: TRollingFileAppender;
  Memory: TMemoryAppender;
  Mail: TMailAppender;
  Remote: TSocketAppender;
  Syslog: TSyslogLayout;
  Protocol, Format, Trusted, Address: string;
  Secure: Boolean;
  Facility, Index: Int;
  Web: THttpAppender;
  Headers: TList<String>;
  Rows: TDatabaseAppender;
  Column: TLogColumn;
  Bytes: Int64;
begin
  Prefix := 'appender.' + Id + '.';
  if Entries.Find(Prefix + 'type') < 0 then
    raise ELogConfig.CreateAt(Entries.LineOfPrefix(Prefix),
      'the appender ' + Id + ' has no type');
  Kind := Entries.Take(Prefix + 'type');
  Name := Id;
  if Entries.Find(Prefix + 'name') >= 0 then
    Name := Entries.Take(Prefix + 'name');
  if Trim(Name) = '' then
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'name'), 'an appender with an empty name');
  Layout := BuildLayout(Entries, Prefix);
  if Kind = 'Console' then
  begin
    Target := UpperCase(Entries.Take(Prefix + 'target'));
    if (Target = '') or (Target = 'SYSTEM_ERR') then
      Result := TConsoleAppender.Create(Name, Layout, False)
    else if Target = 'SYSTEM_OUT' then
      Result := TConsoleAppender.Create(Name, Layout, True)
    else
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'target'), 'the target is SYSTEM_ERR or SYSTEM_OUT');
  end
  else if (Kind = 'File') or (Kind = 'RollingFile') then
  begin
    FileName := Entries.Take(Prefix + 'fileName');
    if FileName = '' then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'the appender ' + Id + ' has no fileName');
    try
      if Kind = 'File' then
        Result := TFileAppender.Create(Name, FileName, Layout)
      else
      begin
        Rolling := TRollingFileAppender.Create(Name, FileName, Layout);
        Result := Rolling;
      end;
    except
      on E: ELogFile do
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'fileName'), E.Message);
    end;
    Opened.Add(Result);
    if Kind = 'RollingFile' then
    begin
      Entries.Take(Prefix + 'policies.type');
      Entries.Take(Prefix + 'policies.size.type');
      Entries.Take(Prefix + 'policies.time.type');
      Entries.Take(Prefix + 'strategy.type');
      if Entries.Find(Prefix + 'policies.size.size') >= 0 then
      begin
        if not LogParseSize(Entries.Take(Prefix + 'policies.size.size'), Bytes) or (Bytes < 1) then
          raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'policies.size.size'), 'not a size (10MB, 500KB, 1GB)');
        Rolling.MaxBytes := Bytes;
      end;
      if Entries.Find(Prefix + 'policies.time.interval') >= 0 then
      begin
        if Entries.Take(Prefix + 'policies.time.interval') <> '1' then
          raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'policies.time.interval'),
            'the only interval is 1: one file a day, or a period of the filePattern');
        Rolling.Daily := True;
      end;
      if Entries.Find(Prefix + 'strategy.max') >= 0 then
        Rolling.MaxFiles := NeedNumber(Entries, Prefix + 'strategy.max', 1);
      if Entries.Find(Prefix + 'filePattern') >= 0 then
        try
          Rolling.UsePattern(Entries.Take(Prefix + 'filePattern'));
        except
          on E: ELogPattern do
            raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'filePattern'), 'file ' + E.Message);
        end;
      if (Rolling.MaxBytes = 0) and not Rolling.Daily then
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'),
          'a RollingFile wants policies.size.size, policies.time.interval or both');
    end;
  end
  else if Kind = 'SMTP' then
  begin
    if LogMailSender() = nil then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'),
        'this program does not say how mail is sent: no SMTP appender');
    Mail := TMailAppender.Create(Name, Layout, LogMailSender());
    Result := Mail;
    Mail.Recipients := Trim(Entries.Take(Prefix + 'to'));
    if Mail.Recipients = '' then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'the SMTP appender ' + Id + ' has no "to"');
    if Entries.Find(Prefix + 'subject') >= 0 then
      try
        Mail.UseSubject(Entries.Take(Prefix + 'subject'));
      except
        on E: ELogPattern do
          raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'subject'), 'subject ' + E.Message);
      end;
    if Entries.Find(Prefix + 'bufferSize') >= 0 then
      Mail.BufferSize := NeedNumber(Entries, Prefix + 'bufferSize', 0);
    if Entries.Find(Prefix + 'triggerLevel') >= 0 then
      Mail.TriggerLevel := NeedLevel(Entries, Prefix + 'triggerLevel');
    if Entries.Find(Prefix + 'burstSummarizingSeconds') >= 0 then
      Mail.SummarySeconds := NeedNumber(Entries, Prefix + 'burstSummarizingSeconds', 0);
    if Entries.Find(Prefix + 'maxPerHour') >= 0 then
      Mail.MaxPerHour := NeedNumber(Entries, Prefix + 'maxPerHour', 0);
  end
  else if (Kind = 'Socket') or (Kind = 'Syslog') then
  begin
    if Kind = 'Syslog' then
    begin
      if Entries.Children(Prefix + 'layout.').Count > 0 then
        raise ELogConfig.CreateAt(Entries.LineOfPrefix(Prefix + 'layout.'),
          'a Syslog appender has its layout: format, facility, appName, not layout.…');
      Format := UpperCase(Trim(Entries.Take(Prefix + 'format')));
      if (Format <> '') and (Format <> 'BSD') and (Format <> 'RFC5424') then
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'format'), 'the format is RFC5424 or BSD');
      { not log4j's default, which is BSD: that format has no place for the context of an event }
      Syslog := TSyslogLayout.Create(Format <> 'BSD');
      Layout := Syslog;
    end;
    if Trim(Entries.Take(Prefix + 'host')) = '' then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'the ' + Kind + ' appender ' + Id + ' has no host');
    if Entries.Find(Prefix + 'port') < 0 then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'the ' + Kind + ' appender ' + Id + ' has no port');
    Protocol := UpperCase(Trim(Entries.Take(Prefix + 'protocol')));
    Secure := (Protocol = 'SSL') or (Protocol = 'TLS');
    if (Protocol <> '') and (Protocol <> 'TCP') and (Protocol <> 'UDP') and not Secure then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'protocol'), 'the protocol is TCP, UDP or SSL');
    Remote := TSocketAppender.Create(Name, Trim(Entries.Take(Prefix + 'host')),
      NeedNumber(Entries, Prefix + 'port', 1), Protocol = 'UDP', Layout);
    if Remote.Port > 65535 then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'port'), 'a port is a number from 1 to 65535');
    if Secure then
    begin
      Trusted := TakeTrustStore(Entries, Prefix);
      Remote.UseTls(Trusted, Trim(Entries.Take(Prefix + 'ssl.hostName')));
    end;
    if Entries.Find(Prefix + 'connectTimeoutMillis') >= 0 then
      Remote.ConnectTimeoutMs := NeedNumber(Entries, Prefix + 'connectTimeoutMillis', 1);
    if Entries.Find(Prefix + 'writeTimeoutMillis') >= 0 then
      Remote.WriteTimeoutMs := NeedNumber(Entries, Prefix + 'writeTimeoutMillis', 1);
    if Entries.Find(Prefix + 'reconnectionDelayMillis') >= 0 then
      Remote.ReconnectDelayMs := NeedNumber(Entries, Prefix + 'reconnectionDelayMillis', 0);
    if Kind = 'Syslog' then
    begin
      { over TCP a server tells the messages apart by the end of line; a datagram is a message }
      Syslog.NewLine := not Remote.Udp;
      if Entries.Find(Prefix + 'newLine') >= 0 then
        Syslog.NewLine := NeedBoolean(Entries, Prefix + 'newLine');
      if Entries.Find(Prefix + 'facility') >= 0 then
      begin
        if not LogSyslogFacility(Entries.Take(Prefix + 'facility'), Facility) then
          raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'facility'), 'not a facility (LOCAL0 to LOCAL7, USER, DAEMON, AUTH…)');
        Syslog.Facility := Facility;
      end;
      if Entries.Find(Prefix + 'appName') >= 0 then
        Syslog.AppName := Trim(Entries.Take(Prefix + 'appName'));
      if Entries.Find(Prefix + 'hostName') >= 0 then
        Syslog.HostName := Trim(Entries.Take(Prefix + 'hostName'));
      if Entries.Find(Prefix + 'includeLogger') >= 0 then
        Syslog.IncludeLogger := NeedBoolean(Entries, Prefix + 'includeLogger');
      if Entries.Find(Prefix + 'includeMDC') >= 0 then
        Syslog.IncludeContext := NeedBoolean(Entries, Prefix + 'includeMDC');
      if Entries.Find(Prefix + 'mdcId') >= 0 then
        Syslog.ContextId := Trim(Entries.Take(Prefix + 'mdcId'));
      if Entries.Find(Prefix + 'enterpriseNumber') >= 0 then
        Syslog.EnterpriseNumber := NeedNumber(Entries, Prefix + 'enterpriseNumber', 0);
    end;
    Result := Remote;
  end
  else if Kind = 'Http' then
  begin
    Address := Trim(Entries.Take(Prefix + 'url'));
    if Address = '' then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'the Http appender ' + Id + ' has no url');
    if not LogHttpParseUrl(Address, Secure, Target, Facility, FileName) then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'url'),
        'not an address of HTTP (http://host:port/path or https://…, no name and password in it): ' + Address);
    Web := THttpAppender.Create(Name, Address, Layout);
    if Secure then
    begin
      Trusted := TakeTrustStore(Entries, Prefix);
      Web.UseTls(Trusted, Trim(Entries.Take(Prefix + 'ssl.hostName')));
    end;
    if Entries.Find(Prefix + 'method') >= 0 then
    begin
      Web.Method := UpperCase(Trim(Entries.Take(Prefix + 'method')));
      if (Web.Method <> 'POST') and (Web.Method <> 'PUT') then
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'method'), 'the method is POST or PUT');
    end;
    if Entries.Find(Prefix + 'contentType') >= 0 then
    begin
      Web.ContentType := Trim(Entries.Take(Prefix + 'contentType'));
      for Index := 0 to Length(Web.ContentType) - 1 do
        if (Web.ContentType[Index] < 32) or (Web.ContentType[Index] = 127) then
          raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'contentType'), 'not a content type');
    end;
    Headers := Entries.Children(Prefix + 'headers.');
    for Index := 0 to Headers.Count - 1 do
      if not Web.Header(Headers[Index], Entries.Take(Prefix + 'headers.' + Headers[Index])) then
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'headers.' + Headers[Index]),
          'not a header that can be added (the appender writes Host, Content-Type, Content-Length itself): ' + Headers[Index]);
    if Entries.Find(Prefix + 'batchSize') >= 0 then
      Web.BatchSize := NeedNumber(Entries, Prefix + 'batchSize', 1);
    if Entries.Find(Prefix + 'batchMillis') >= 0 then
      Web.BatchMillis := NeedNumber(Entries, Prefix + 'batchMillis', 1);
    if Entries.Find(Prefix + 'connectTimeoutMillis') >= 0 then
      Web.ConnectTimeoutMs := NeedNumber(Entries, Prefix + 'connectTimeoutMillis', 1);
    if Entries.Find(Prefix + 'writeTimeoutMillis') >= 0 then
      Web.WriteTimeoutMs := NeedNumber(Entries, Prefix + 'writeTimeoutMillis', 1);
    if Entries.Find(Prefix + 'readTimeoutMillis') >= 0 then
      Web.ReadTimeoutMs := NeedNumber(Entries, Prefix + 'readTimeoutMillis', 1);
    if Entries.Find(Prefix + 'reconnectionDelayMillis') >= 0 then
      Web.ReconnectDelayMs := NeedNumber(Entries, Prefix + 'reconnectionDelayMillis', 0);
    Result := Web;
  end
  else if Kind = 'Database' then
  begin
    if LogDatabaseWriter() = nil then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'),
        'this program does not say how rows are written: no Database appender');
    if Entries.Children(Prefix + 'layout.').Count > 0 then
      raise ELogConfig.CreateAt(Entries.LineOfPrefix(Prefix + 'layout.'),
        'a Database appender has columns (columnMapping.X.name, .pattern), not a layout');
    Address := Trim(Entries.Take(Prefix + 'tableName'));
    if Address = '' then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'the Database appender ' + Id + ' has no tableName');
    try
      Rows := TDatabaseAppender.Create(Name, Address, LogDatabaseWriter());
    except
      on E: Exception do
        raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'tableName'), E.Message);
    end;
    Rows.Connection := Trim(Entries.Take(Prefix + 'connection'));
    Headers := Entries.Children(Prefix + 'columnMapping.');
    if Headers.Count = 0 then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'),
        'the Database appender ' + Id + ' has no columns (columnMapping.X.name, .pattern)');
    for Index := 0 to Headers.Count - 1 do
    begin
      Target := Prefix + 'columnMapping.' + Headers[Index] + '.';
      if Entries.Find(Target + 'literal') >= 0 then
        raise ELogConfig.CreateAt(Entries.LineOf(Target + 'literal'),
          'no literal: a text of this file never goes into a statement as it is; a constant is a pattern');
      if Entries.Find(Target + 'name') < 0 then
        raise ELogConfig.CreateAt(Entries.LineOfPrefix(Target), 'the column ' + Headers[Index] + ' has no name');
      Secure := (Entries.Find(Target + 'isEventTimestamp') >= 0) and NeedBoolean(Entries, Target + 'isEventTimestamp');
      if Secure = (Entries.Find(Target + 'pattern') >= 0) then
        raise ELogConfig.CreateAt(Entries.LineOf(Target + 'name'),
          'a column has a pattern, or isEventTimestamp = true: one of the two');
      try
        if Secure then
          Column := Rows.AddTimestamp(Trim(Entries.Take(Target + 'name')))
        else
          Column := Rows.AddColumn(Trim(Entries.Take(Target + 'name')), Entries.Take(Target + 'pattern'));
      except
        on E: ELogPattern do
          raise ELogConfig.CreateAt(Entries.LineOf(Target + 'pattern'), E.Message);
        on E: Exception do
          raise ELogConfig.CreateAt(Entries.LineOf(Target + 'name'), E.Message);
      end;
      if Entries.Find(Target + 'nullIfEmpty') >= 0 then
        Column.EmptyIsNull := NeedBoolean(Entries, Target + 'nullIfEmpty');
    end;
    if Entries.Find(Prefix + 'bufferSize') >= 0 then
      Rows.BufferSize := NeedNumber(Entries, Prefix + 'bufferSize', 1);
    if Entries.Find(Prefix + 'bufferMillis') >= 0 then
      Rows.BufferMillis := NeedNumber(Entries, Prefix + 'bufferMillis', 1);
    if Entries.Find(Prefix + 'reconnectIntervalMillis') >= 0 then
      Rows.ReconnectIntervalMs := NeedNumber(Entries, Prefix + 'reconnectIntervalMillis', 0);
    Result := Rows;
  end
  else if Kind = 'Memory' then
  begin
    Memory := TMemoryAppender.Create(Name, Layout);
    if Entries.Find(Prefix + 'maxLines') >= 0 then
      Memory.MaxLines := NeedNumber(Entries, Prefix + 'maxLines', 1);
    Result := Memory;
  end
  else
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'), 'unknown appender type: ' + Kind);
  Entries.Take(Prefix + 'filter.threshold.type');
  if Entries.Find(Prefix + 'filter.threshold.level') >= 0 then
    Result.Threshold := NeedLevel(Entries, Prefix + 'filter.threshold.level');
end;

type
  { What one logger of the text asks for. }
  TLoggerPlan = class
  public
    Name: string;
    HasLevel, Additive: Boolean;
    Level: TLogLevel;
    Appenders: TList<TLogAppender>;
  end;

function FindAppender(All: TList<TLogAppender>; const Name: string): TLogAppender;
var
  Index: Int;
begin
  Result := nil;
  for Index := 0 to All.Count - 1 do
    if All[Index].Name = Name then
      Exit(All[Index]);
end;

(* appender.ID.type = Async: a queue in front of the appenders its appenderRef name. *)
function BuildAsync(Entries: TEntries; const Id: string; All, Opened: TList<TLogAppender>): TLogAppender;
var
  Prefix, Name, Key, Text: string;
  References: TList<String>;
  Async: TAsyncAppender;
  Found: TLogAppender;
  Index, Size: Int;
begin
  Prefix := 'appender.' + Id + '.';
  Entries.Take(Prefix + 'type');
  Name := Id;
  if Entries.Find(Prefix + 'name') >= 0 then
    Name := Entries.Take(Prefix + 'name');
  if Trim(Name) = '' then
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'name'), 'an appender with an empty name');
  Size := LogAsyncDefaultCapacity;
  if Entries.Find(Prefix + 'bufferSize') >= 0 then
    Size := NeedNumber(Entries, Prefix + 'bufferSize', 1);
  Async := TAsyncAppender.Create(Name, Size);
  Result := Async;
  Opened.Add(Result);
  if Entries.Find(Prefix + 'blocking') >= 0 then
  begin
    Text := LowerCase(Entries.Take(Prefix + 'blocking'));
    if (Text <> 'true') and (Text <> 'false') then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'blocking'), 'blocking is true or false');
    Async.Blocking := Text = 'true';
  end;
  References := Entries.Children(Prefix + 'appenderRef.');
  if References.Count = 0 then
    raise ELogConfig.CreateAt(Entries.LineOf(Prefix + 'type'),
      'the Async appender ' + Id + ' has nothing behind it (' + Prefix + 'appenderRef.a.ref = name of an appender)');
  for Index := 0 to References.Count - 1 do
  begin
    Key := Prefix + 'appenderRef.' + References[Index] + '.ref';
    if Entries.Find(Key) < 0 then
      raise ELogConfig.CreateAt(Entries.LineOfPrefix(Prefix + 'appenderRef.' + References[Index]),
        'an appenderRef is written ' + Key + ' = name of the appender');
    Text := Trim(Entries.Take(Key));
    Found := FindAppender(All, Text);
    if Found = nil then
      raise ELogConfig.CreateAt(Entries.LineOf(Key),
        'behind an Async appender goes an appender that writes (Console, File, RollingFile, Memory, SMTP): there is none called ' + Text);
    if Found is TAsyncAppender then
      raise ELogConfig.CreateAt(Entries.LineOf(Key), 'an Async appender cannot stand in front of another: ' + Text);
    Async.AddTarget(Found);
  end;
  Entries.Take(Prefix + 'filter.threshold.type');
  if Entries.Find(Prefix + 'filter.threshold.level') >= 0 then
    Result.Threshold := NeedLevel(Entries, Prefix + 'filter.threshold.level');
end;

{ Prefix is "rootLogger" or "logger.ID". }
function PlanLogger(Entries: TEntries; const Prefix, Name: string; All: TList<TLogAppender>): TLoggerPlan;
var
  Pieces, References: TList<String>;
  Index: Int;
  Wanted, Text, Key: string;
  Found: TLogAppender;
begin
  Result := TLoggerPlan.Create();
  Result.Name := Name;
  Result.HasLevel := False;
  Result.Additive := True;
  Result.Level := llInfo;
  Result.Appenders := TList<TLogAppender>.Create();
  { the short form: LEVEL, appender, appender }
  if Entries.Find(Prefix) >= 0 then
  begin
    Pieces := SplitChar(Entries.Take(Prefix), 44);
    for Index := 0 to Pieces.Count - 1 do
    begin
      Wanted := Trim(Pieces[Index]);
      if Index = 0 then
      begin
        if Wanted <> '' then
        begin
          if not LogParseLevel(Wanted, Result.Level) then
            raise ELogConfig.CreateAt(Entries.LineOf(Prefix), 'not a level: ' + Wanted);
          Result.HasLevel := True;
        end;
      end
      else if Wanted <> '' then
      begin
        Found := FindAppender(All, Wanted);
        if Found = nil then
          raise ELogConfig.CreateAt(Entries.LineOf(Prefix), 'no appender is called ' + Wanted);
        Result.Appenders.Add(Found);
      end;
    end;
  end;
  if Entries.Find(Prefix + '.level') >= 0 then
  begin
    Result.Level := NeedLevel(Entries, Prefix + '.level');
    Result.HasLevel := True;
  end;
  if Entries.Find(Prefix + '.additivity') >= 0 then
  begin
    Text := LowerCase(Entries.Take(Prefix + '.additivity'));
    if (Text <> 'true') and (Text <> 'false') then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + '.additivity'), 'additivity is true or false');
    Result.Additive := Text = 'true';
  end;
  References := Entries.Children(Prefix + '.appenderRef.');
  for Index := 0 to References.Count - 1 do
  begin
    Key := Prefix + '.appenderRef.' + References[Index] + '.ref';
    if Entries.Find(Key) < 0 then
      raise ELogConfig.CreateAt(Entries.LineOf(Prefix + '.appenderRef.' + References[Index]),
        'an appenderRef is written ' + Key + ' = name of the appender');
    Wanted := Entries.Take(Key);
    Found := FindAppender(All, Wanted);
    if Found = nil then
      raise ELogConfig.CreateAt(Entries.LineOf(Key), 'no appender is called ' + Wanted);
    Result.Appenders.Add(Found);
  end;
end;

procedure LogConfigure(Repository: TLogRepository; const Text: string);
var
  Entries: TEntries;
  Ids: TList<String>;
  All, Opened: TList<TLogAppender>;
  Plans: TList<TLoggerPlan>;
  Plan: TLoggerPlan;
  Built: TLogAppender;
  Logger: TLogger;
  Index, Position, Round: Int;
  Key: string;
  IsAsync: Boolean;
begin
  All := TList<TLogAppender>.Create();
  Opened := TList<TLogAppender>.Create();
  Plans := TList<TLoggerPlan>.Create();
  try
    Entries := ReadEntries(Text);
    { log4j's own settings, which mean nothing here }
    Entries.Take('status');
    Entries.Take('name');
    Entries.Take('dest');
    Entries.Take('monitorInterval');
    Entries.Take('appenders');
    Entries.Take('loggers');
    Ids := Entries.Children('appender.');
    { first those that write, then those that stand in front of them }
    for Round := 1 to 2 do
      for Index := 0 to Ids.Count - 1 do
      begin
        Key := 'appender.' + Ids[Index] + '.type';
        IsAsync := (Entries.Find(Key) >= 0) and (Trim(Entries.Values[Entries.Find(Key)]) = 'Async');
        if IsAsync <> (Round = 2) then
          Continue;
        if IsAsync then
          Built := BuildAsync(Entries, Ids[Index], All, Opened)
        else
          Built := BuildAppender(Entries, Ids[Index], Opened);
        if FindAppender(All, Built.Name) <> nil then
          raise ELogConfig.CreateAt(Entries.LineOf(Key), 'two appenders are called ' + Built.Name);
        All.Add(Built);
      end;
    Plans.Add(PlanLogger(Entries, 'rootLogger', LogRootName, All));
    Ids := Entries.Children('logger.');
    for Index := 0 to Ids.Count - 1 do
    begin
      Key := 'logger.' + Ids[Index] + '.name';
      if Entries.Find(Key) < 0 then
        raise ELogConfig.CreateAt(Entries.LineOfPrefix('logger.' + Ids[Index] + '.'),
          'the logger ' + Ids[Index] + ' has no name (' + Key + ' = …)');
      if Trim(Entries.Values[Entries.Find(Key)]) = '' then
        raise ELogConfig.CreateAt(Entries.LineOf(Key), 'a logger with an empty name');
      Plans.Add(PlanLogger(Entries, 'logger.' + Ids[Index], Trim(Entries.Take(Key)), All));
    end;
    for Index := 0 to Entries.Keys.Count - 1 do
      if not Entries.Used[Index] then
        raise ELogConfig.CreateAt(Entries.Lines[Index], 'unknown key: ' + Entries.Keys[Index]);
  except
    on E: Exception do
    begin
      { nothing was applied: the files opened for it are closed again }
      for Index := 0 to Opened.Count - 1 do
        Opened[Index].Close();
      raise;
    end;
  end;
  Repository.Reset();
  for Index := 0 to Plans.Count - 1 do
  begin
    Plan := Plans[Index];
    Logger := Repository.GetLogger(Plan.Name);
    if Plan.HasLevel then
      Logger.SetLevel(Plan.Level);
    Logger.SetAdditive(Plan.Additive);
    for Position := 0 to Plan.Appenders.Count - 1 do
      Logger.AddAppender(Plan.Appenders[Position]);
  end;
end;

procedure LogConfigureFile(Repository: TLogRepository; const FileName: string);
begin
  if GetFileKind(FileName) <> fkFile then
    raise ELogConfig.CreateAt(0, 'the file is not there: ' + FileName);
  LogConfigure(Repository, ReadFile(FileName));
end;

constructor TLogConfigFile.Create(Repository: TLogRepository; const FileName: string);
begin
  inherited Create();
  FRepository := Repository;
  FFileName := FileName;
  FSeen := False;
  FText := '';
end;

procedure TLogConfigFile.Load;
begin
  if GetFileKind(FFileName) <> fkFile then
    raise ELogConfig.CreateAt(0, 'the file is not there: ' + FFileName);
  FText := ReadFile(FFileName);
  FSeen := True;
  LogConfigure(FRepository, FText);
end;

function TLogConfigFile.ReloadIfChanged: Boolean;
begin
  Result := False;
  if GetFileKind(FFileName) <> fkFile then
    Exit;
  if FSeen and (ReadFile(FFileName) = FText) then
    Exit;
  Load();
  Result := True;
end;

end.
