(* The appender that writes the events as rows of a table.

     Rows := TDatabaseAppender.Create('rows', 'app_logs', Writer);
     Rows.AddTimestamp('logged_at');
     Rows.AddColumn('level', '%p');
     Rows.AddColumn('logger', '%c');
     Rows.AddColumn('request', '%X{request}').EmptyIsNull := True;
     Rows.AddColumn('message', '%m');

   The library knows no database: who writes the rows is an object of the program, a
   TLogRowWriter, as for the mail (TLogMailSender). The appender gives it the name of the
   table, the columns and the rows, each value a text; the writer makes the statement and
   passes the values as parameters.

   - Each column takes its value from a pattern, the same of the layouts, or is the moment of
     the event (a timestamp column: milliseconds since 1970-01-01 UTC, in decimal, for the
     writer to turn into what its table wants). There is no "literal" as in log4j: a text of
     the configuration that goes into the statement as it is is how a statement gets broken,
     and a constant can be written as a pattern.
   - The names of the table and of the columns are checked when the appender is made: letters,
     digits and underscores, because they do go into the text of the statement.
   - The appender does not create the table: it belongs to the program, with its schema.
   - With BufferSize above 1 the rows wait in memory until there are that many, or the oldest
     has waited BufferMillis; that time is looked at when another event arrives and in Idle
     (the thread of a TAsyncAppender, or LogDatabaseTick). Close writes what waits; a program
     that is killed loses it.
   - Rows the writer could not write are counted in Failures and lost; after a failure nothing
     is tried for ReconnectIntervalMs, and the rows that come meanwhile fail at once, so a
     database that is down does not make every event wait for it.
   - Writing a row takes the time of the database: this appender belongs behind a
     TAsyncAppender. Never write to the log from inside the writer.

   The table and column mapping, the buffer and the reconnection interval are log4j2's
   JDBC appender; nothing of its code is here. *)
unit logkit.database;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, logkit.event, logkit.layout, logkit.appender,
  logkit.async, logkit.logger;

type
  TLogColumn = class
  public
    Name: string;
    { The moment of the event instead of a pattern. }
    Timestamp: Boolean;
    { An empty value is written as NULL (a request identifier that is not there). }
    EmptyIsNull: Boolean;
    Pattern: TPatternLayout;
  end;

  { One event: a value for each column, in their order; IsNull says which are NULL. }
  TLogRow = class
  public
    Values: TList<String>;
    IsNull: TList<Boolean>;
    constructor Create;
  end;

  { How the program writes rows. The base class writes nothing. An appender calls it from
    one thread at a time; two appenders can call it at once. }
  TLogRowWriter = class
  public
    { All the rows, or none: True when they are written. Connection is what the appender was
      given (which database, for a program that has several). Problem: why not. }
    function WriteRows(const Connection, Table: string; Columns: TList<TLogColumn>; Rows: TList<TLogRow>;
      out Problem: string): Boolean; virtual;
    { The appender is closed or told to start again: a connection kept for it can be let go. }
    procedure Forget(const Connection: string); virtual;
  end;

  TDatabaseAppender = class(TLogAppender)
  private
    FWriter: TLogRowWriter;
    FTable: string;
    FColumns: TList<TLogColumn>;
    FRows: TList<TLogRow>;
    FOldest, FRetryAt: Int64;
    FLastError: string;
    FCalls: Int64;
    function RowOf(Event: TLogEvent): TLogRow;
    procedure WriteWaiting;
    function GetWaiting: Int;
  protected
    procedure DoReopen; override;
    procedure DoClose; override;
  public
    Connection: string;
    { How many rows are written together (1: each on its own), and how long the first of
      them waits for the others at most (milliseconds). }
    BufferSize, BufferMillis: Int;
    { After a failure nothing is tried for this long (5000; 0 tries at every event). }
    ReconnectIntervalMs: Int;
    { Raises an Exception when the name of the table is not one (LogIsSqlName; one dot is
      allowed, for a schema). }
    constructor Create(const AName, ATable: string; AWriter: TLogRowWriter);
    { A column from a pattern. Raises an Exception for a name that is not one or is there
      already, an ELogPattern for a pattern that cannot be read. }
    function AddColumn(const Name, Pattern: string): TLogColumn;
    { A column with the moment of the event. }
    function AddTimestamp(const Name: string): TLogColumn;
    procedure Append(Event: TLogEvent); override;
    procedure Idle(Moment: TInstant); override;
    { Writes now the rows that wait. }
    procedure Flush;
    property Table: string read FTable;
    property Columns: TList<TLogColumn> read FColumns;
    property Waiting: Int read GetWaiting;
    { How many times the writer was called; why the last write failed, '' if it did not. }
    property Calls: Int64 read FCalls;
    property LastError: string read FLastError;
  end;

{ A name that can go into the text of a statement: a letter or an underscore, then letters,
  digits and underscores, 63 at most. }
function LogIsSqlName(const Name: string): Boolean;
{ The writer that a configuration gives to its Database appenders: the program says it once,
  before reading a configuration. }
procedure LogDatabaseUse(Writer: TLogRowWriter);
function LogDatabaseWriter: TLogRowWriter;
{ The database appenders of a repository, also those behind an Async appender. }
function LogDatabaseAppenders(Repository: TLogRepository): TList<TDatabaseAppender>;
{ Idle for the database appenders a repository writes to directly (those behind a
  TAsyncAppender are looked after by its thread). }
procedure LogDatabaseTick(Repository: TLogRepository; Moment: TInstant);

implementation

var
  SharedWriter: TLogRowWriter;

function NowMillis: Int64;
begin
  Result := InstantNow().ToUnixMillis();
end;

function LogIsSqlName(const Name: string): Boolean;
var
  Index, Letter: Int;
begin
  Result := (Name <> '') and (Length(Name) <= 63);
  for Index := 0 to Length(Name) - 1 do
  begin
    Letter := Name[Index];
    if not (((Letter >= Ord('a')) and (Letter <= Ord('z'))) or ((Letter >= Ord('A')) and (Letter <= Ord('Z')))
      or (Letter = Ord('_')) or ((Index > 0) and (Letter >= Ord('0')) and (Letter <= Ord('9')))) then
      Exit(False);
  end;
end;

procedure LogDatabaseUse(Writer: TLogRowWriter);
begin
  SharedWriter := Writer;
end;

function LogDatabaseWriter: TLogRowWriter;
begin
  Result := SharedWriter;
end;

function LogDatabaseAppenders(Repository: TLogRepository): TList<TDatabaseAppender>;
var
  All, Behind: TList<TLogAppender>;
  Index, Position: Int;
begin
  Result := TList<TDatabaseAppender>.Create();
  All := Repository.Appenders();
  for Index := 0 to All.Count - 1 do
    if All[Index] is TDatabaseAppender then
      Result.Add(TDatabaseAppender(All[Index]))
    else if All[Index] is TAsyncAppender then
    begin
      Behind := TAsyncAppender(All[Index]).Targets();
      for Position := 0 to Behind.Count - 1 do
        if Behind[Position] is TDatabaseAppender then
          Result.Add(TDatabaseAppender(Behind[Position]));
    end;
end;

procedure LogDatabaseTick(Repository: TLogRepository; Moment: TInstant);
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  All := Repository.Appenders();
  for Index := 0 to All.Count - 1 do
    if All[Index] is TDatabaseAppender then
      All[Index].Idle(Moment);
end;

constructor TLogRow.Create;
begin
  inherited Create();
  Values := TList<String>.Create();
  IsNull := TList<Boolean>.Create();
end;

function TLogRowWriter.WriteRows(const Connection, Table: string; Columns: TList<TLogColumn>; Rows: TList<TLogRow>;
  out Problem: string): Boolean;
begin
  Problem := 'no writer';
  Result := False;
end;

procedure TLogRowWriter.Forget(const Connection: string);
begin
end;

constructor TDatabaseAppender.Create(const AName, ATable: string; AWriter: TLogRowWriter);
var
  Dot: Int;
  Valid: Boolean;
begin
  inherited Create(AName, nil);
  Dot := Pos('.', ATable);
  if Dot < 0 then
    Valid := LogIsSqlName(ATable)
  else
    Valid := LogIsSqlName(Copy(ATable, 0, Dot)) and LogIsSqlName(Copy(ATable, Dot + 1, Length(ATable)));
  if not Valid then
    raise Exception.Create('not the name of a table: ' + ATable);
  FWriter := AWriter;
  FTable := ATable;
  FColumns := TList<TLogColumn>.Create();
  FRows := TList<TLogRow>.Create();
  FOldest := 0;
  FRetryAt := 0;
  FLastError := '';
  FCalls := 0;
  Connection := '';
  BufferSize := 1;
  BufferMillis := 1000;
  ReconnectIntervalMs := 5000;
end;

function TDatabaseAppender.AddColumn(const Name, Pattern: string): TLogColumn;
var
  Index: Int;
begin
  if not LogIsSqlName(Name) then
    raise Exception.Create('not the name of a column: ' + Name);
  for Index := 0 to FColumns.Count - 1 do
    if LowerCase(FColumns[Index].Name) = LowerCase(Name) then
      raise Exception.Create('the column ' + Name + ' is there twice');
  Result := TLogColumn.Create();
  Result.Name := Name;
  Result.Timestamp := False;
  Result.EmptyIsNull := False;
  Result.Pattern := TPatternLayout.Create(Pattern);
  FColumns.Add(Result);
end;

function TDatabaseAppender.AddTimestamp(const Name: string): TLogColumn;
begin
  Result := AddColumn(Name, '');
  Result.Timestamp := True;
  Result.Pattern := nil;
end;

function TDatabaseAppender.GetWaiting: Int;
begin
  Result := FRows.Count;
end;

function TDatabaseAppender.RowOf(Event: TLogEvent): TLogRow;
var
  Index: Int;
  Value: string;
begin
  Result := TLogRow.Create();
  for Index := 0 to FColumns.Count - 1 do
  begin
    if FColumns[Index].Timestamp then
      Value := IntToStr(Event.Moment.ToUnixMillis())
    else
      Value := FColumns[Index].Pattern.Format(Event);
    Result.Values.Add(Value);
    Result.IsNull.Add(FColumns[Index].EmptyIsNull and (Value = ''));
  end;
end;

procedure TDatabaseAppender.Append(Event: TLogEvent);
var
  Row: TLogRow;
  Moment: Int64;
begin
  if (Event.Level = llOff) or (Ord(Event.Level) < Ord(Threshold)) then
    Exit;
  { composed by the thread that logs, outside the lock }
  Row := nil;
  try
    Row := RowOf(Event);
  except
    on E: Exception do
      Row := nil;
  end;
  Moment := NowMillis();
  FLock.Lock();
  try
    if (Row = nil) or (FColumns.Count = 0) then
      FFailures := FFailures + 1
    else if (FRetryAt > 0) and (Moment < FRetryAt) then
      { the database was not there a moment ago: this row does not wait for it }
      FFailures := FFailures + 1
    else
    begin
      if FRows.Count = 0 then
        FOldest := Moment;
      FRows.Add(Row);
      if (FRows.Count >= BufferSize) or (Moment - FOldest >= BufferMillis) then
        WriteWaiting();
    end;
  finally
    FLock.Unlock();
  end;
end;

procedure TDatabaseAppender.Idle(Moment: TInstant);
begin
  FLock.Lock();
  try
    if (FRows.Count > 0) and (Moment.ToUnixMillis() - FOldest >= BufferMillis) then
      WriteWaiting();
  finally
    FLock.Unlock();
  end;
end;

procedure TDatabaseAppender.Flush;
begin
  FLock.Lock();
  try
    WriteWaiting();
  finally
    FLock.Unlock();
  end;
end;

{ With the lock held. A row that cannot be written must not stop the program. }
procedure TDatabaseAppender.WriteWaiting;
var
  Rows: TList<TLogRow>;
  Done: Boolean;
  Problem: string;
begin
  if FRows.Count = 0 then
    Exit;
  Rows := FRows;
  FRows := TList<TLogRow>.Create();
  Done := False;
  Problem := '';
  FCalls := FCalls + 1;
  try
    if FWriter = nil then
      Problem := 'no writer'
    else
      Done := FWriter.WriteRows(Connection, FTable, FColumns, Rows, Problem);
  except
    on E: Exception do
    begin
      Done := False;
      Problem := E.Message;
    end;
  end;
  if Done then
  begin
    FWritten := FWritten + Rows.Count;
    FLastError := '';
    FRetryAt := 0;
  end
  else
  begin
    FFailures := FFailures + Rows.Count;
    FLastError := Problem;
    if FLastError = '' then
      FLastError := 'the rows were not written';
    FRetryAt := 0;
    if ReconnectIntervalMs > 0 then
      FRetryAt := NowMillis() + ReconnectIntervalMs;
  end;
end;

procedure TDatabaseAppender.DoReopen;
begin
  FRetryAt := 0;
  if FWriter <> nil then
    FWriter.Forget(Connection);
end;

procedure TDatabaseAppender.DoClose;
begin
  FRetryAt := 0;
  WriteWaiting();
  if FWriter <> nil then
    FWriter.Forget(Connection);
end;

end.
