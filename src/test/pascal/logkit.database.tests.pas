(* The appender that writes the events as rows of a table. *)
unit logkit.database.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Generics.Collections, DateUtils,
  logkit.event, logkit.layout, logkit.appender, logkit.async, logkit.database, logkit.logger, logkit.config;

type
  { Keeps what it is asked to write: one text per call,
    "connection table (columns): value, value; value, value", a NULL as <null>. }
  TRecordingWriter = class(TLogRowWriter)
  public
    Calls, Forgotten: TList<String>;
    Refuse, Explode: Boolean;
    constructor Create;
    function WriteRows(const Connection, Table: string; Columns: TList<TLogColumn>; Rows: TList<TLogRow>;
      out Problem: string): Boolean; override;
    procedure Forget(const Connection: string); override;
  end;

  TLogkitDatabaseTests = class(TTestCase)
  private
    function NewEvent(Level: TLogLevel; const Message: string; SecondsLater: Int64): TLogEvent;
    function NewAppender(Writer: TRecordingWriter): TDatabaseAppender;
    function Problem(const Text: string): string;
    function Refused(const Table, Column: string): string;
  published
    procedure TestARowForAnEvent;
    procedure TestNamesAreChecked;
    procedure TestRowsWrittenTogether;
    procedure TestAWriterThatFails;
    procedure TestBehindAQueue;
    procedure TestDatabaseFromAConfiguration;
  end;

implementation

constructor TRecordingWriter.Create;
begin
  inherited Create();
  Calls := TList<String>.Create();
  Forgotten := TList<String>.Create();
  Refuse := False;
  Explode := False;
end;

function TRecordingWriter.WriteRows(const Connection, Table: string; Columns: TList<TLogColumn>; Rows: TList<TLogRow>;
  out Problem: string): Boolean;
var
  Text: string;
  RowIndex, ColumnIndex: Int;
begin
  Problem := '';
  if Explode then
    raise Exception.Create('the database is on fire');
  if Refuse then
  begin
    Problem := 'connection refused';
    Exit(False);
  end;
  Text := Connection + ' ' + Table + ' (';
  for ColumnIndex := 0 to Columns.Count - 1 do
  begin
    if ColumnIndex > 0 then
      Text := Text + ', ';
    Text := Text + Columns[ColumnIndex].Name;
  end;
  Text := Text + '): ';
  for RowIndex := 0 to Rows.Count - 1 do
  begin
    if RowIndex > 0 then
      Text := Text + '; ';
    for ColumnIndex := 0 to Columns.Count - 1 do
    begin
      if ColumnIndex > 0 then
        Text := Text + ', ';
      if Rows[RowIndex].IsNull[ColumnIndex] then
        Text := Text + '<null>'
      else
        Text := Text + Rows[RowIndex].Values[ColumnIndex];
    end;
  end;
  Calls.Add(Text);
  Result := True;
end;

procedure TRecordingWriter.Forget(const Connection: string);
begin
  Forgotten.Add(Connection);
end;

{ 2026-12-22 11:05:09.102 UTC, and later }
function TLogkitDatabaseTests.NewEvent(Level: TLogLevel; const Message: string; SecondsLater: Int64): TLogEvent;
begin
  Result := TLogEvent.Create();
  Result.Level := Level;
  Result.LoggerName := 'shop';
  Result.Message := Message;
  Result.Moment := MakeInstantUnixMillis((Int64(1797937509) + SecondsLater) * 1000 + 102);
  Result.ErrorClass := '';
  Result.ErrorMessage := '';
  Result.ContextKeys := nil;
  Result.ContextValues := nil;
end;

function TLogkitDatabaseTests.NewAppender(Writer: TRecordingWriter): TDatabaseAppender;
begin
  Result := TDatabaseAppender.Create('rows', 'app_logs', Writer);
  Result.Connection := 'main';
  Result.AddTimestamp('logged_at');
  Result.AddColumn('level', '%p');
  Result.AddColumn('request', '%X{request}').EmptyIsNull := True;
  Result.AddColumn('message', '%m');
end;

function TLogkitDatabaseTests.Problem(const Text: string): string;
var
  Repository: TLogRepository;
begin
  Repository := TLogRepository.Create();
  Result := 'accepted';
  try
    LogConfigure(Repository, Text);
  except
    on E: ELogConfig do
      Result := IntToStr(E.Line) + ' ' + E.Problem;
  end;
  Repository.CloseAll();
end;

function TLogkitDatabaseTests.Refused(const Table, Column: string): string;
var
  Rows: TDatabaseAppender;
begin
  Result := 'accepted';
  try
    Rows := TDatabaseAppender.Create('rows', Table, TRecordingWriter.Create());
    if Column <> '' then
      Rows.AddColumn(Column, '%m');
  except
    on E: Exception do
      Result := E.Message;
  end;
end;

procedure TLogkitDatabaseTests.TestARowForAnEvent;
var
  Writer: TRecordingWriter;
  Rows: TDatabaseAppender;
  Event: TLogEvent;
begin
  Writer := TRecordingWriter.Create();
  Rows := NewAppender(Writer);
  Rows.Threshold := llInfo;
  Rows.Append(NewEvent(llDebug, 'under the threshold', 0));
  AssertEquals(0, Writer.Calls.Count);
  Rows.Append(NewEvent(llInfo, 'the oven is on', 0));
  AssertEquals(1, Writer.Calls.Count);
  { the moment in milliseconds, a value that is not there as NULL }
  AssertEquals('main app_logs (logged_at, level, request, message): 1797937509102, INFO, <null>, the oven is on', Writer.Calls[0]);
  Event := NewEvent(llError, 'it''s off; drop table app_logs', 1);
  Event.ContextKeys := TList<String>.Create();
  Event.ContextValues := TList<String>.Create();
  Event.ContextKeys.Add('request');
  Event.ContextValues.Add('r-17');
  Rows.Append(Event);
  { a text is a value, whatever is in it: making a parameter of it is the writer's part }
  AssertEquals('main app_logs (logged_at, level, request, message): 1797937510102, ERROR, r-17, it''s off; drop table app_logs', Writer.Calls[1]);
  AssertEquals(2, Rows.Written);
  AssertEquals(0, Rows.Failures);
  AssertEquals(2, Rows.Calls);
  AssertEquals('', Rows.LastError);
  { an empty text stays a text where NULL was not asked }
  Rows.Append(NewEvent(llInfo, '', 2));
  AssertEquals('main app_logs (logged_at, level, request, message): 1797937511102, INFO, <null>, ', Writer.Calls[2]);
  Rows.Close();
  AssertEquals(1, Writer.Forgotten.Count);
  AssertEquals('main', Writer.Forgotten[0]);
end;

procedure TLogkitDatabaseTests.TestNamesAreChecked;
var
  Rows: TDatabaseAppender;
  Twice: string;
begin
  AssertTrue(LogIsSqlName('app_logs'));
  AssertTrue(LogIsSqlName('_Logs2'));
  AssertFalse(LogIsSqlName(''));
  AssertFalse(LogIsSqlName('2logs'));
  AssertFalse(LogIsSqlName('app logs'));
  AssertFalse(LogIsSqlName('logs;'));
  AssertFalse(LogIsSqlName('"logs"'));
  AssertFalse(LogIsSqlName('caffè'));
  AssertFalse(LogIsSqlName('a123456789b123456789c123456789d123456789e123456789f123456789g123'));
  AssertEquals('accepted', Refused('app_logs', 'message'));
  AssertEquals('accepted', Refused('audit.app_logs', 'message'));
  AssertEquals('not the name of a table: app_logs; drop table users', Refused('app_logs; drop table users', ''));
  AssertEquals('not the name of a table: a.b.c', Refused('a.b.c', ''));
  AssertEquals('not the name of a table: .logs', Refused('.logs', ''));
  AssertEquals('not the name of a table: ', Refused('', ''));
  AssertEquals('not the name of a column: message) values (1', Refused('app_logs', 'message) values (1'));
  Rows := TDatabaseAppender.Create('rows', 'app_logs', TRecordingWriter.Create());
  Rows.AddColumn('message', '%m');
  Twice := 'accepted';
  try
    Rows.AddTimestamp('Message');
  except
    on E: Exception do
      Twice := E.Message;
  end;
  AssertEquals('the column Message is there twice', Twice);
  AssertEquals(1, Rows.Columns.Count);
end;

procedure TLogkitDatabaseTests.TestRowsWrittenTogether;
var
  Writer: TRecordingWriter;
  Rows: TDatabaseAppender;
begin
  Writer := TRecordingWriter.Create();
  Rows := TDatabaseAppender.Create('rows', 'app_logs', Writer);
  Rows.AddColumn('message', '%m');
  Rows.BufferSize := 3;
  Rows.BufferMillis := 60000;
  Rows.Append(NewEvent(llInfo, 'one', 0));
  Rows.Append(NewEvent(llInfo, 'two', 0));
  AssertEquals(0, Writer.Calls.Count);
  AssertEquals(2, Rows.Waiting);
  Rows.Append(NewEvent(llInfo, 'three', 0));
  AssertEquals(1, Writer.Calls.Count);
  AssertEquals(' app_logs (message): one; two; three', Writer.Calls[0]);
  AssertEquals(0, Rows.Waiting);
  AssertEquals(3, Rows.Written);
  { the time: not yet, then yes }
  Rows.Append(NewEvent(llInfo, 'four', 0));
  Rows.Idle(InstantNow());
  AssertEquals(1, Writer.Calls.Count);
  Rows.Idle(MakeInstantUnixMillis(InstantNow().ToUnixMillis() + 61000));
  AssertEquals(2, Writer.Calls.Count);
  AssertEquals(' app_logs (message): four', Writer.Calls[1]);
  { nothing waits: nothing is asked of the writer }
  Rows.Idle(MakeInstantUnixMillis(InstantNow().ToUnixMillis() + 200000));
  Rows.Flush();
  AssertEquals(2, Writer.Calls.Count);
  { what waits is written at the end }
  Rows.Append(NewEvent(llInfo, 'five', 0));
  Rows.Append(NewEvent(llInfo, 'six', 0));
  Rows.Close();
  AssertEquals(3, Writer.Calls.Count);
  AssertEquals(' app_logs (message): five; six', Writer.Calls[2]);
  AssertEquals(6, Rows.Written);
end;

procedure TLogkitDatabaseTests.TestAWriterThatFails;
var
  Writer: TRecordingWriter;
  Rows: TDatabaseAppender;
  NoWriter: TDatabaseAppender;
begin
  Writer := TRecordingWriter.Create();
  Rows := NewAppender(Writer);
  Rows.ReconnectIntervalMs := 60000;
  Writer.Refuse := True;
  Rows.Append(NewEvent(llInfo, 'one', 0));
  AssertEquals(1, Rows.Failures);
  AssertEquals(1, Rows.Calls);
  AssertEquals('connection refused', Rows.LastError);
  { the database comes back, but it is not asked again before the interval }
  Writer.Refuse := False;
  Rows.Append(NewEvent(llInfo, 'two', 0));
  Rows.Append(NewEvent(llInfo, 'three', 0));
  AssertEquals(3, Rows.Failures);
  AssertEquals(1, Rows.Calls);
  AssertEquals(0, Writer.Calls.Count);
  { told to start again (a reload, a SIGHUP): it tries at once }
  Rows.Reopen();
  Rows.Append(NewEvent(llInfo, 'four', 0));
  AssertEquals(1, Writer.Calls.Count);
  AssertEquals(1, Rows.Written);
  AssertEquals('', Rows.LastError);
  { a writer that raises does not stop the program }
  Writer.Explode := True;
  Rows.ReconnectIntervalMs := 0;
  Rows.Append(NewEvent(llInfo, 'five', 0));
  AssertEquals(4, Rows.Failures);
  AssertEquals('the database is on fire', Rows.LastError);
  { with no interval every event tries }
  Writer.Explode := False;
  Rows.Append(NewEvent(llInfo, 'six', 0));
  AssertEquals(2, Rows.Written);
  { the rows of a group are lost together }
  Rows.BufferSize := 2;
  Writer.Refuse := True;
  Rows.Append(NewEvent(llInfo, 'seven', 0));
  Rows.Append(NewEvent(llInfo, 'eight', 0));
  AssertEquals(6, Rows.Failures);
  AssertEquals(0, Rows.Waiting);
  { no writer, no columns }
  NoWriter := TDatabaseAppender.Create('rows', 'app_logs', nil);
  NoWriter.Append(NewEvent(llInfo, 'no columns', 0));
  AssertEquals(1, NoWriter.Failures);
  NoWriter.AddColumn('message', '%m');
  NoWriter.Append(NewEvent(llInfo, 'no writer', 0));
  AssertEquals(2, NoWriter.Failures);
  AssertEquals('no writer', NoWriter.LastError);
  NoWriter.Close();
end;

procedure TLogkitDatabaseTests.TestBehindAQueue;
var
  Writer: TRecordingWriter;
  Rows: TDatabaseAppender;
  Queue: TAsyncAppender;
  Repository: TLogRepository;
  Index, Total, Call: Int;
begin
  Writer := TRecordingWriter.Create();
  Rows := TDatabaseAppender.Create('rows', 'app_logs', Writer);
  Rows.AddColumn('message', '%m');
  Rows.BufferSize := 50;
  Rows.BufferMillis := 100;
  Queue := TAsyncAppender.Create('queue');
  Queue.AddTarget(Rows);
  Repository := TLogRepository.Create();
  Repository.Root().AddAppender(Queue);
  Repository.Root().SetLevel(llInfo);
  AssertEquals(1, LogDatabaseAppenders(Repository).Count);
  for Index := 1 to 120 do
    Repository.GetLogger('shop').Info('row ' + IntToStr(Index));
  { the thread of the queue writes the last ones when their time is over, with nobody logging }
  for Index := 1 to 60 do
  begin
    if Rows.Written = 120 then
      Break;
    Sleep(50);
  end;
  AssertEquals(120, Rows.Written);
  Total := 0;
  for Call := 0 to Writer.Calls.Count - 1 do
  begin
    { one row more than the separators }
    Total := Total + 1;
    for Index := 0 to Length(Writer.Calls[Call]) - 1 do
      if Writer.Calls[Call][Index] = Ord(';') then
        Total := Total + 1;
  end;
  AssertEquals(120, Total);
  AssertTrue(Writer.Calls.Count < 120);
  Repository.CloseAll();
end;

procedure TLogkitDatabaseTests.TestDatabaseFromAConfiguration;
const
  Head = 'appender.d.type = Database' + #10 + 'appender.d.tableName = app_logs' + #10;
var
  Writer: TRecordingWriter;
  Repository: TLogRepository;
  Found: TList<TDatabaseAppender>;
  Rows: TDatabaseAppender;
begin
  Writer := TRecordingWriter.Create();
  LogDatabaseUse(Writer);
  try
    Repository := TLogRepository.Create();
    LogConfigure(Repository,
      'appender.rows.type = Database' + #10
      + 'appender.rows.connection = main' + #10
      + 'appender.rows.tableName = app_logs' + #10
      + 'appender.rows.columnMapping.1.name = logged_at' + #10
      + 'appender.rows.columnMapping.1.isEventTimestamp = true' + #10
      + 'appender.rows.columnMapping.2.name = level' + #10
      + 'appender.rows.columnMapping.2.pattern = %p' + #10
      + 'appender.rows.columnMapping.3.name = request' + #10
      + 'appender.rows.columnMapping.3.pattern = %X{request}' + #10
      + 'appender.rows.columnMapping.3.nullIfEmpty = true' + #10
      + 'appender.rows.columnMapping.4.name = message' + #10
      + 'appender.rows.columnMapping.4.pattern = %c: %m' + #10
      + 'appender.rows.bufferSize = 2' + #10
      + 'appender.rows.bufferMillis = 700' + #10
      + 'appender.rows.reconnectIntervalMillis = 9000' + #10
      + 'appender.rows.filter.threshold.level = warn' + #10
      + 'appender.queue.type = Async' + #10
      + 'appender.queue.appenderRef.a.ref = rows' + #10
      + 'rootLogger = info, queue' + #10);
    Found := LogDatabaseAppenders(Repository);
    AssertEquals(1, Found.Count);
    Rows := Found[0];
    AssertEquals('app_logs', Rows.Table);
    AssertEquals('main', Rows.Connection);
    AssertEquals(4, Rows.Columns.Count);
    AssertTrue(Rows.Columns[0].Timestamp);
    AssertEquals('request', Rows.Columns[2].Name);
    AssertTrue(Rows.Columns[2].EmptyIsNull);
    AssertFalse(Rows.Columns[3].EmptyIsNull);
    AssertEquals(2, Rows.BufferSize);
    AssertEquals(700, Rows.BufferMillis);
    AssertEquals(9000, Rows.ReconnectIntervalMs);
    Repository.GetLogger('shop').Info('opened');
    Repository.GetLogger('shop').Warn('the till is short');
    Repository.GetLogger('shop').Error('the till is empty');
    Repository.GetLogger('shop').Warn('closing');
    { the queue is written, and the row that waited with it }
    Repository.CloseAll();
    AssertEquals(2, Writer.Calls.Count);
    AssertEquals(0, Pos('main app_logs (logged_at, level, request, message): ', Writer.Calls[0]));
    AssertTrue(Pos(', WARN, <null>, shop: the till is short; ', Writer.Calls[0]) > 0);
    AssertTrue(Pos(', ERROR, <null>, shop: the till is empty', Writer.Calls[0]) > 0);
    AssertTrue(Pos(', WARN, <null>, shop: closing', Writer.Calls[1]) > 0);
    { defaults }
    LogConfigure(Repository, Head + 'appender.d.columnMapping.m.name = message' + #10
      + 'appender.d.columnMapping.m.pattern = %m' + #10 + 'rootLogger = info, d' + #10);
    Rows := LogDatabaseAppenders(Repository)[0];
    AssertEquals('', Rows.Connection);
    AssertEquals(1, Rows.BufferSize);
    AssertEquals(1000, Rows.BufferMillis);
    AssertEquals(5000, Rows.ReconnectIntervalMs);
    LogDatabaseTick(Repository, InstantNow());
    Repository.CloseAll();
    { what is refused }
    AssertEquals('1 the Database appender d has no tableName', Problem('appender.d.type = Database'));
    AssertEquals('2 not the name of a table: logs; drop table users',
      Problem('appender.d.type = Database' + #10 + 'appender.d.tableName = logs; drop table users'));
    AssertEquals('1 the Database appender d has no columns (columnMapping.X.name, .pattern)', Problem(Head));
    AssertEquals('3 no literal: a text of this file never goes into a statement as it is; a constant is a pattern',
      Problem(Head + 'appender.d.columnMapping.m.literal = now()' + #10 + 'appender.d.columnMapping.m.name = logged_at'));
    AssertEquals('3 the column m has no name', Problem(Head + 'appender.d.columnMapping.m.pattern = %m'));
    AssertEquals('3 a column has a pattern, or isEventTimestamp = true: one of the two',
      Problem(Head + 'appender.d.columnMapping.m.name = message'));
    AssertEquals('3 a column has a pattern, or isEventTimestamp = true: one of the two',
      Problem(Head + 'appender.d.columnMapping.m.name = message' + #10 + 'appender.d.columnMapping.m.pattern = %m' + #10
      + 'appender.d.columnMapping.m.isEventTimestamp = true'));
    AssertEquals('3 not the name of a column: message, level',
      Problem(Head + 'appender.d.columnMapping.m.name = message, level' + #10 + 'appender.d.columnMapping.m.pattern = %m'));
    AssertEquals('5 the column message is there twice',
      Problem(Head + 'appender.d.columnMapping.a.name = message' + #10 + 'appender.d.columnMapping.a.pattern = %m' + #10
      + 'appender.d.columnMapping.b.name = message' + #10 + 'appender.d.columnMapping.b.pattern = %p'));
    AssertEquals('4 pattern, position 0: unknown conversion %q',
      Problem(Head + 'appender.d.columnMapping.m.name = message' + #10 + 'appender.d.columnMapping.m.pattern = %q'));
    AssertEquals('5 not a number from 1: 0',
      Problem(Head + 'appender.d.columnMapping.m.name = message' + #10 + 'appender.d.columnMapping.m.pattern = %m' + #10
      + 'appender.d.bufferSize = 0'));
    AssertEquals('3 a Database appender has columns (columnMapping.X.name, .pattern), not a layout',
      Problem(Head + 'appender.d.layout.pattern = %m%n' + #10 + 'appender.d.columnMapping.m.name = message' + #10
      + 'appender.d.columnMapping.m.pattern = %m'));
    { an option that does not exist (a statement in the file, as some would like) }
    AssertTrue(Pos('accepted', Problem(Head + 'appender.d.columnMapping.m.name = message' + #10
      + 'appender.d.columnMapping.m.pattern = %m' + #10 + 'appender.d.sql = insert into logs values (1)')) < 0);
  finally
    LogDatabaseUse(nil);
  end;
  AssertEquals('1 this program does not say how rows are written: no Database appender', Problem(Head));
end;

initialization
  RegisterTest(TLogkitDatabaseTests);

end.
