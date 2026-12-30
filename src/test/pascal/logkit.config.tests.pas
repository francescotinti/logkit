(* Rolling files, the JSON layout, the context and the configuration from a text. *)
unit logkit.config.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Classes, Streams, Generics.Collections, DateUtils, IO.Files,
  logkit.event, logkit.layout, logkit.json, logkit.appender, logkit.logger, logkit.context, logkit.config;

type
  TLogkitConfigTests = class(TTestCase)
  private
    FFolder: string;
    function NewEvent(const Message: string; SecondsLater: Int64): TLogEvent;
    function Content(const Name: string): string;
    function Exists(const Name: string): Boolean;
    procedure Save(const Name, Text: string);
    function Problem(const Text: string): string;
    function AppenderNames(Logger: TLogger): string;
    function PatternProblem(const Pattern: string): string;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestRollingBySize;
    procedure TestRollingByDay;
    procedure TestFilePattern;
    procedure TestFilePatternByHour;
    procedure TestOtherFilesAreLeftAlone;
    procedure TestAFileThatCannotBePutAside;
    procedure TestFilePatternErrors;
    procedure TestJsonLayout;
    procedure TestContext;
    procedure TestSizes;
    procedure TestConfiguration;
    procedure TestConfigurationWritesWhereItSays;
    procedure TestProperties;
    procedure TestConfigurationErrors;
    procedure TestAWrongTextChangesNothing;
    procedure TestConfigFile;
    procedure TestManyThreads;
  end;

  { Logs Lines lines through a logger of its own, child of "load". }
  TWriterThread = class(TThread)
  public
    Repository: TLogRepository;
    Number, Lines: Int;
  protected
    procedure Execute; override;
  end;

implementation

procedure TLogkitConfigTests.SetUp;
begin
  FFolder := ExcludeTrailingPathDelimiter(GetTempDir()) + '/logkit-config-' + IntToStr(GetProcessID());
  ForceDirectories(FFolder);
end;

procedure TLogkitConfigTests.TearDown;
begin
  DeleteTree(FFolder);
end;

{ 2026-12-22 11:05:09.102 UTC, and later }
function TLogkitConfigTests.NewEvent(const Message: string; SecondsLater: Int64): TLogEvent;
begin
  Result := TLogEvent.Create();
  Result.Level := llInfo;
  Result.LoggerName := 'shop';
  Result.Message := Message;
  Result.Moment := MakeInstantUnixMillis((Int64(1797937509) + SecondsLater) * 1000 + 102);
  Result.ErrorClass := '';
  Result.ErrorMessage := '';
  Result.ContextKeys := nil;
  Result.ContextValues := nil;
end;

function TLogkitConfigTests.Exists(const Name: string): Boolean;
begin
  Result := GetFileKind(FFolder + '/' + Name) = fkFile;
end;

function TLogkitConfigTests.Content(const Name: string): string;
begin
  if Exists(Name) then
    Result := ReplaceAll(ReadFile(FFolder + '/' + Name), #10, '|')
  else
    Result := '(missing)';
end;

procedure TLogkitConfigTests.Save(const Name, Text: string);
var
  Output: TFileOutputStream;
begin
  Output := TFileOutputStream.Create(FFolder + '/' + Name);
  try
    Output.Write(Pointer(Text), Length(Text));
  finally
    Output.Close();
  end;
end;

procedure TLogkitConfigTests.TestRollingBySize;
var
  Appender: TRollingFileAppender;
  Index: Int;
begin
  { each line is 9 bytes: two fit in 20 }
  Appender := TRollingFileAppender.Create('rolling', FFolder + '/site.log', TPatternLayout.Create('%m%n'));
  Appender.MaxBytes := 20;
  Appender.MaxFiles := 2;
  Appender.Append(NewEvent('message1', 0));
  Appender.Append(NewEvent('message2', 0));
  AssertEquals('message1|message2|', Content('site.log'));
  AssertFalse(Exists('site.log.1'));
  Appender.Append(NewEvent('message3', 0));
  AssertEquals('message3|', Content('site.log'));
  AssertEquals('message1|message2|', Content('site.log.1'));
  for Index := 4 to 7 do
    Appender.Append(NewEvent('message' + IntToStr(Index), 0));
  { .1 is the newest of those put aside; the third is not kept }
  AssertEquals('message7|', Content('site.log'));
  AssertEquals('message5|message6|', Content('site.log.1'));
  AssertEquals('message3|message4|', Content('site.log.2'));
  AssertFalse(Exists('site.log.3'));
  AssertEquals(3, Appender.Rolls);
  AssertEquals(7, Int(Appender.Written));
  { a line longer than the limit goes in a file of its own, whole }
  Appender.Append(NewEvent('a line that is longer than twenty bytes', 0));
  AssertEquals('a line that is longer than twenty bytes|', Content('site.log'));
  AssertEquals('message7|', Content('site.log.1'));
  Appender.Close();
  { another appender on a file that is already there: what it holds counts }
  Save('old.log', 'eighteen bytes..' + #10 + 'x');
  Appender := TRollingFileAppender.Create('again', FFolder + '/old.log', TPatternLayout.Create('%m%n'));
  Appender.MaxBytes := 20;
  Appender.Append(NewEvent('message1', 0));
  AssertEquals('message1|', Content('old.log'));
  AssertEquals('eighteen bytes..|x', Content('old.log.1'));
  { no limit on how many: all are kept }
  for Index := 2 to 9 do
    Appender.Append(NewEvent('message' + IntToStr(Index), 0));
  AssertEquals('message9|', Content('old.log'));
  AssertEquals('message7|message8|', Content('old.log.1'));
  AssertEquals('eighteen bytes..|x', Content('old.log.5'));
  AssertFalse(Exists('old.log.6'));
end;

procedure TLogkitConfigTests.TestRollingByDay;
var
  Appender: TRollingFileAppender;
  HalfDay: Int64;
begin
  HalfDay := 12 * 3600;
  Appender := TRollingFileAppender.Create('daily', FFolder + '/site.log', TPatternLayout.Create('%m%n'));
  Appender.Daily := True;
  Appender.LocalTime := False;
  Appender.Offset := MakeOffset(1, 0);
  { 12:05 of the 22nd, then five past midnight of the 23rd }
  Appender.Append(NewEvent('tuesday1', 0));
  Appender.Append(NewEvent('tuesday2', 60));
  AssertFalse(Exists('site.log.2026-12-22'));
  Appender.Append(NewEvent('wednesd1', HalfDay));
  AssertEquals('tuesday1|tuesday2|', Content('site.log.2026-12-22'));
  AssertEquals('wednesd1|', Content('site.log'));
  { in universal time it would still be the 22nd: the day is the one of the offset }
  AssertEquals(1, Appender.Rolls);
  Appender.Append(NewEvent('thursda1', 3 * HalfDay));
  AssertEquals('wednesd1|', Content('site.log.2026-12-23'));
  { by day and by size together: the second of the same day takes a number }
  Appender.MaxBytes := 20;
  Appender.Append(NewEvent('thursda2', 3 * HalfDay));
  Appender.Append(NewEvent('thursda3', 3 * HalfDay));
  AssertEquals('thursda1|thursda2|', Content('site.log.2026-12-24'));
  Appender.Append(NewEvent('thursda4', 3 * HalfDay));
  Appender.Append(NewEvent('thursda5', 3 * HalfDay));
  AssertEquals('thursda3|thursda4|', Content('site.log.2026-12-24.2'));
  AssertEquals('thursda5|', Content('site.log'));
  AssertTrue(Exists('site.log.2026-12-22'));
  { only the three most recent are kept }
  Appender.MaxFiles := 3;
  Appender.Append(NewEvent('friday.1', 5 * HalfDay));
  AssertEquals('thursda5|', Content('site.log.2026-12-24.3'));
  AssertEquals('friday.1|', Content('site.log'));
  AssertFalse(Exists('site.log.2026-12-22'));
  AssertFalse(Exists('site.log.2026-12-23'));
  AssertTrue(Exists('site.log.2026-12-24'));
  AssertTrue(Exists('site.log.2026-12-24.2'));
end;

function TLogkitConfigTests.PatternProblem(const Pattern: string): string;
var
  Appender: TRollingFileAppender;
begin
  Appender := TRollingFileAppender.Create('problem', FFolder + '/problem.log', TPatternLayout.Create('%m%n'));
  Result := 'accepted';
  try
    Appender.UsePattern(Pattern);
  except
    on E: ELogPattern do
      Result := E.Message;
  end;
  Appender.Close();
end;

(* The files put aside go to another folder, with the day and a number in the name. *)
procedure TLogkitConfigTests.TestFilePattern;
var
  Appender: TRollingFileAppender;
  HalfDay: Int64;
begin
  HalfDay := 12 * 3600;
  Appender := TRollingFileAppender.Create('pattern', FFolder + '/site.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/archive/site.%d{yyyy-MM-dd}.%i.log');
  Appender.Daily := True;
  Appender.MaxBytes := 20;
  Appender.LocalTime := False;
  Appender.Offset := MakeOffset(1, 0);
  Appender.Append(NewEvent('tuesday1', 0));
  Appender.Append(NewEvent('tuesday2', 60));
  Appender.Append(NewEvent('tuesday3', 120));
  { the folder was not there }
  AssertEquals('tuesday1|tuesday2|', Content('archive/site.2026-12-22.1.log'));
  Appender.Append(NewEvent('tuesday4', 180));
  Appender.Append(NewEvent('wednesd1', HalfDay));
  AssertEquals('tuesday3|tuesday4|', Content('archive/site.2026-12-22.2.log'));
  Appender.Append(NewEvent('thursda1', 3 * HalfDay));
  AssertEquals('wednesd1|', Content('archive/site.2026-12-23.1.log'));
  AssertEquals('thursda1|', Content('site.log'));
  AssertEquals(3, Appender.Rolls);
  AssertEquals(0, Appender.RollFailures);
  { the two most recent are kept; after that the number goes on from the highest left }
  Appender.MaxFiles := 2;
  Appender.Append(NewEvent('thursda2', 3 * HalfDay));
  Appender.Append(NewEvent('thursda3', 3 * HalfDay));
  AssertEquals('thursda1|thursda2|', Content('archive/site.2026-12-24.1.log'));
  AssertFalse(Exists('archive/site.2026-12-22.1.log'));
  AssertFalse(Exists('archive/site.2026-12-22.2.log'));
  AssertTrue(Exists('archive/site.2026-12-23.1.log'));
  Appender.Append(NewEvent('thursda4', 3 * HalfDay));
  Appender.Append(NewEvent('thursda5', 3 * HalfDay));
  AssertEquals('thursda3|thursda4|', Content('archive/site.2026-12-24.2.log'));
  Appender.Append(NewEvent('thursda6', 3 * HalfDay));
  Appender.Append(NewEvent('thursda7', 3 * HalfDay));
  AssertEquals('thursda5|thursda6|', Content('archive/site.2026-12-24.3.log'));
  AssertFalse(Exists('archive/site.2026-12-24.1.log'));
  AssertTrue(Exists('archive/site.2026-12-24.2.log'));
  Appender.Close();
  { another program later: the number goes on from what is in the folder }
  Appender := TRollingFileAppender.Create('later', FFolder + '/site.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/archive/site.%d{yyyy-MM-dd}.%i.log');
  Appender.MaxBytes := 20;
  Appender.LocalTime := False;
  Appender.Offset := MakeOffset(1, 0);
  AssertEquals(FFolder + '/archive/site.%d{yyyy-MM-dd}.%i.log', Appender.FilePattern);
  Appender.Close();
end;

(* The date of the pattern says what a period is; a folder can carry a date too; without %i
   the second file of a period takes a number at the end. *)
procedure TLogkitConfigTests.TestFilePatternByHour;
var
  Appender: TRollingFileAppender;
begin
  Appender := TRollingFileAppender.Create('hours', FFolder + '/site.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/old/%d{yyyy-MM}/site-%d{dd-HH}.log');
  Appender.Daily := True;
  Appender.LocalTime := False;
  Appender.Offset := MakeOffset(0, 0);
  Appender.Append(NewEvent('a', 0));
  Appender.Append(NewEvent('b', 600));
  AssertEquals(0, Appender.Rolls);
  { 12:05: another hour }
  Appender.Append(NewEvent('c', 3600));
  AssertEquals('a|b|', Content('old/2026-12/site-22-11.log'));
  Appender.MaxBytes := 4;
  Appender.Append(NewEvent('d', 3600));
  Appender.Append(NewEvent('e', 3600));
  AssertEquals('c|d|', Content('old/2026-12/site-22-12.log'));
  Appender.Append(NewEvent('f', 3600));
  Appender.Append(NewEvent('g', 3600));
  AssertEquals('e|f|', Content('old/2026-12/site-22-12.log.2'));
  Appender.Append(NewEvent('h', 3600));
  Appender.Append(NewEvent('i', 3600));
  AssertEquals('g|h|', Content('old/2026-12/site-22-12.log.3'));
  { ten days and some hours later: another month, another folder }
  Appender.Append(NewEvent('j', 11 * 24 * 3600));
  AssertEquals('i|', Content('old/2026-12/site-22-12.log.4'));
  Appender.Append(NewEvent('k', 11 * 24 * 3600 + 3600));
  AssertEquals('j|', Content('old/2027-01/site-02-11.log'));
  AssertEquals('k|', Content('site.log'));
  AssertEquals(6, Appender.Rolls);
  Appender.Close();
end;

(* Keeping the last ones never deletes a file that is not a log put aside, even when the name
   of the pattern begins with the date and the folder is shared with other things. *)
procedure TLogkitConfigTests.TestOtherFilesAreLeftAlone;
var
  Appender: TRollingFileAppender;
  Day: Int64;
  Round: Int;
begin
  Day := 24 * 3600;
  ForceDirectories(FFolder + '/shared');
  Save('shared/notes.txt', 'mine');
  Save('shared/report.log', 'mine');
  Save('shared/2026.log', 'mine');
  Save('shared/2026-12-xx.log', 'mine');
  Save('shared/2026-12-22.log.old', 'mine');
  Save('shared/2026-12-22.log.2b', 'mine');
  Save('shared/x2026-12-22.log', 'mine');
  Appender := TRollingFileAppender.Create('dated', FFolder + '/shared/site.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/shared/%d{yyyy-MM-dd}.log');
  Appender.Daily := True;
  Appender.MaxFiles := 2;
  Appender.LocalTime := False;
  Appender.Offset := MakeOffset(0, 0);
  for Round := 0 to 5 do
    Appender.Append(NewEvent('day' + IntToStr(Round), Round * Day));
  AssertEquals(5, Appender.Rolls);
  AssertFalse(Exists('shared/2026-12-22.log'));
  AssertFalse(Exists('shared/2026-12-24.log'));
  AssertEquals('day3|', Content('shared/2026-12-25.log'));
  AssertEquals('day4|', Content('shared/2026-12-26.log'));
  AssertEquals('day5|', Content('shared/site.log'));
  AssertEquals('mine', Content('shared/notes.txt'));
  AssertEquals('mine', Content('shared/report.log'));
  AssertEquals('mine', Content('shared/2026.log'));
  AssertEquals('mine', Content('shared/2026-12-xx.log'));
  AssertEquals('mine', Content('shared/2026-12-22.log.old'));
  AssertEquals('mine', Content('shared/2026-12-22.log.2b'));
  AssertEquals('mine', Content('shared/x2026-12-22.log'));
  Appender.Close();
  { the same with a number in the name, and with the names without a pattern }
  Save('shared/app.1.log.txt', 'mine');
  Save('shared/app.one.log', 'mine');
  Save('shared/app.log.backup', 'mine');
  Save('shared/app.log.2026-12-22.tar', 'mine');
  Appender := TRollingFileAppender.Create('numbered', FFolder + '/shared/app.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/shared/app.%i.log');
  Appender.MaxBytes := 1;
  Appender.MaxFiles := 1;
  for Round := 0 to 3 do
    Appender.Append(NewEvent('n' + IntToStr(Round), 0));
  AssertEquals('n2|', Content('shared/app.3.log'));
  AssertFalse(Exists('shared/app.2.log'));
  Appender.UsePattern('');
  Appender.Daily := True;
  Appender.MaxBytes := 0;
  Appender.LocalTime := False;
  { the file there before the first day takes its name from the clock, not from the events: the
    files must not be of the same millisecond, or the one to keep would be chosen by name }
  for Round := 1 to 4 do
  begin
    Sleep(3);
    Appender.Append(NewEvent('d' + IntToStr(Round), Round * Day));
  end;
  AssertEquals('d3|', Content('shared/app.log.2026-12-25'));
  AssertFalse(Exists('shared/app.log.2026-12-24'));
  AssertEquals('mine', Content('shared/app.1.log.txt'));
  AssertEquals('mine', Content('shared/app.one.log'));
  AssertEquals('mine', Content('shared/app.log.backup'));
  AssertEquals('mine', Content('shared/app.log.2026-12-22.tar'));
  AssertEquals('mine', Content('shared/notes.txt'));
  Appender.Close();
end;

(* The folder of the pattern cannot be made: the lines stay in the file, none is lost. *)
procedure TLogkitConfigTests.TestAFileThatCannotBePutAside;
var
  Appender: TRollingFileAppender;
begin
  Save('in-the-way', 'a file where a folder is wanted');
  Appender := TRollingFileAppender.Create('stuck', FFolder + '/stuck.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/in-the-way/old/stuck.%i.log');
  Appender.MaxBytes := 4;
  Appender.Append(NewEvent('a', 0));
  Appender.Append(NewEvent('b', 0));
  Appender.Append(NewEvent('c', 0));
  AssertEquals(1, Appender.RollFailures);
  AssertEquals(0, Appender.Rolls);
  { not at every line: when as much again has been written }
  Appender.Append(NewEvent('d', 0));
  AssertEquals(1, Appender.RollFailures);
  Appender.Append(NewEvent('e', 0));
  AssertEquals(2, Appender.RollFailures);
  AssertEquals('a|b|c|d|e|', Content('stuck.log'));
  AssertEquals(5, Int(Appender.Written));
  AssertEquals(0, Int(Appender.Failures));
  { the obstacle goes away: the file is put aside at last }
  DeleteTree(FFolder + '/in-the-way');
  Appender.Append(NewEvent('f', 0));
  Appender.Append(NewEvent('g', 0));
  Appender.Append(NewEvent('h', 0));
  AssertEquals(1, Appender.Rolls);
  AssertTrue(Exists('in-the-way/old/stuck.1.log'));
  Appender.Close();
end;

procedure TLogkitConfigTests.TestFilePatternErrors;
const
  Rolling = 'appender.r.type = RollingFile' + #10 + 'appender.r.policies.size.size = 1KB' + #10;
begin
  AssertEquals('pattern, position 0: a file pattern needs %d{format}, %i or both', PatternProblem('archive/site.log'));
  AssertEquals('accepted', PatternProblem('a.%d{yyyy-MM-dd}.log.gz'));
  AssertEquals('pattern, position 23: of the compressed endings only .gz is there', PatternProblem('a.%d{yyyy-MM-dd}.log.zip'));
  AssertEquals('pattern, position 7: of the compressed endings only .gz is there', PatternProblem('a.%i.bz2'));
  AssertEquals('pattern, position 0: a file pattern needs %d{format}, %i or both', PatternProblem('.gz'));
  AssertEquals('pattern, position 13: the name of the file wants some fixed text at its start or at its end', PatternProblem('%d{yyyy-MM-dd}.gz'));
  AssertEquals('pattern, position 5: %i can be there once only', PatternProblem('a.%i.%i'));
  AssertEquals('pattern, position 0: %i goes in the name of the file, not in a folder', PatternProblem('%i/a.%d.log'));
  AssertEquals('pattern, position 2: the date of a file pattern is made of yyyy MM dd HH mm ss', PatternProblem('a.%d{yy}.log'));
  AssertEquals('pattern, position 2: the date of a file pattern is made of yyyy MM dd HH mm ss', PatternProblem('a.%d{HH:mm:ss.SSS}'));
  AssertEquals('pattern, position 13: the name of the file wants some fixed text at its start or at its end', PatternProblem('%d{yyyy-MM-dd}'));
  AssertEquals('pattern, position 9: the name of the file wants some fixed text at its start or at its end', PatternProblem('archive/%i'));
  AssertEquals('pattern, position 7: the name of the file, after the last slash, needs %d{format} or %i', PatternProblem('%d/a.log'));
  AssertEquals('pattern, position 2: in a file pattern only %d{format}, %i and %% mean something', PatternProblem('a.%m.log'));
  AssertEquals('pattern, position 5: a date format in a file name cannot hold a slash or a space: put the slash outside the braces',
    PatternProblem('arch/%d{yyyy/MM}.log'));
  AssertEquals('pattern, position 2: a %d{ that is not closed', PatternProblem('a.%d{yyyy'));
  AssertEquals('pattern, position 2: a % at the end', PatternProblem('a.%'));
  AssertEquals('accepted', PatternProblem('archive/100%%.%d.%i.log'));
  AssertEquals('accepted', PatternProblem(''));
  { from a configuration: the line of the key }
  AssertEquals('4 file pattern, position 6: of the compressed endings only .gz is there',
    Problem(Rolling + 'appender.r.fileName = ' + FFolder + '/r.log' + #10 + 'appender.r.filePattern = x.%i.xz'));
  AssertEquals('accepted',
    Problem(Rolling + 'appender.r.fileName = ' + FFolder + '/r.log' + #10 + 'appender.r.filePattern = ' + FFolder + '/x.%i.log.gz'));
  AssertEquals('accepted',
    Problem(Rolling + 'appender.r.fileName = ' + FFolder + '/r.log' + #10 + 'appender.r.filePattern = ' + FFolder + '/x.%i.log'));
  AssertEquals('1 unknown key: appender.f.filePattern',
    Problem('appender.f.filePattern = x.%i.log' + #10 + 'appender.f.type = File' + #10 + 'appender.f.fileName = ' + FFolder + '/f.log'));
end;

procedure TLogkitConfigTests.TestJsonLayout;
var
  Layout: TJsonLayout;
  Event: TLogEvent;
begin
  Layout := TJsonLayout.Create();
  Event := NewEvent('paid', 0);
  AssertEquals('{"time":"2026-12-22T11:05:09.102Z","level":"INFO","logger":"shop","message":"paid"}' + #10, Layout.Format(Event));
  Event.Message := 'he said "no"' + #10 + 'c:\temp' + #9 + 'è' + #1 + #127;
  Event.ErrorClass := 'EDbError';
  Event.ErrorMessage := 'locked';
  Event.ContextKeys := TList<String>.Create();
  Event.ContextValues := TList<String>.Create();
  Event.ContextKeys.Add('request');
  Event.ContextValues.Add('7f3a');
  Event.ContextKeys.Add('user "x"');
  Event.ContextValues.Add('');
  Layout.Fixed('app', 'shop');
  Layout.Fixed('host', 'web-1');
  AssertEquals('{"time":"2026-12-22T11:05:09.102Z","level":"INFO","logger":"shop","app":"shop","host":"web-1",'
    + '"message":"he said \"no\"\nc:\\temp\tè\' + 'u0001\' + 'u007f","error":{"class":"EDbError","message":"locked"},'
    + '"context":{"request":"7f3a","user \"x\"":""}}' + #10, Layout.Format(Event));
  AssertEquals('""', LogJsonString(''));
end;

procedure TLogkitConfigTests.TestContext;
var
  Repository: TLogRepository;
  Memory: TMemoryAppender;
  Context: TLogContext;
  Orders, Mail: TBoundLogger;
begin
  Repository := TLogRepository.Create();
  Memory := TMemoryAppender.Create('memory', TPatternLayout.Create('%c %m [%X{request}] {%X}%n'));
  Repository.Root().AddAppender(Memory);
  Context := TLogContext.Create();
  Orders := TBoundLogger.Create(Repository.GetLogger('shop.orders'), Context);
  Mail := TBoundLogger.Create(Repository.GetLogger('shop.mail'), Context);
  Orders.Info('before');
  Context.Put('request', '7f3a');
  Orders.Info('started');
  Context.Put('user', 'ada');
  Context.Put('request', '7f3b');
  Mail.Warn('slow');
  Orders.Debug('not wanted');
  AssertFalse(Orders.IsDebugEnabled());
  AssertTrue(Orders.IsInfoEnabled());
  AssertTrue(Orders.IsEnabled(llError));
  Context.Remove('request');
  Context.Remove('never there');
  Mail.Error('refused');
  AssertEquals('shop.orders before [] {}' + #10 + 'shop.orders started [7f3a] {request=7f3a}' + #10
    + 'shop.mail slow [7f3b] {request=7f3b, user=ada}' + #10 + 'shop.mail refused [] {user=ada}' + #10, Memory.Text());
  AssertEquals('ada', Context.Get('user'));
  AssertEquals('', Context.Get('request'));
  AssertTrue(Context.Has('user'));
  AssertFalse(Context.Has('request'));
  AssertEquals(1, Context.Count());
  Context.Clear();
  AssertEquals(0, Context.Count());
  { with an exception, and a logger bound to no context of anyone's }
  Memory.Clear();
  try
    raise ELogFile.CreateFor('/x');
  except
    on E: Exception do
      Orders.LogError(llFatal, 'stopped', E);
  end;
  TBoundLogger.Create(Repository.GetLogger('alone'), nil).Trace('not wanted');
  TBoundLogger.Create(Repository.GetLogger('alone'), nil).Fatal('alone');
  AssertEquals('shop.orders stopped [] {} ELogFile: the log file cannot be opened: /x' + #10 + 'alone alone [] {}' + #10, Memory.Text());
  AssertTrue(GetBoundLogger('logkit.tests.bound', Context).Logger = GetLogger('logkit.tests.bound'));
  AssertTrue(Orders.Context = Context);
end;

procedure TLogkitConfigTests.TestSizes;
var
  Bytes: Int64;
begin
  AssertTrue(LogParseSize('10MB', Bytes));
  AssertEquals(10485760, Int(Bytes));
  AssertTrue(LogParseSize(' 500 kb ', Bytes));
  AssertEquals(512000, Int(Bytes));
  AssertTrue(LogParseSize('2G', Bytes));
  AssertTrue(Bytes = Int64(2) * 1024 * 1024 * 1024);
  AssertTrue(LogParseSize('4096', Bytes));
  AssertEquals(4096, Int(Bytes));
  AssertFalse(LogParseSize('', Bytes));
  AssertFalse(LogParseSize('MB', Bytes));
  AssertFalse(LogParseSize('10 TB', Bytes));
  AssertFalse(LogParseSize('-1', Bytes));
  AssertFalse(LogParseSize('1.5MB', Bytes));
end;

function TLogkitConfigTests.AppenderNames(Logger: TLogger): string;
var
  All: TList<TLogAppender>;
  Index: Int;
begin
  Result := '';
  All := Logger.Appenders();
  for Index := 0 to All.Count - 1 do
  begin
    if Index > 0 then
      Result := Result + ',';
    Result := Result + All[Index].Name;
  end;
end;

procedure TLogkitConfigTests.TestConfiguration;
var
  Repository: TLogRepository;
  Orders: TLogger;
  All: TList<TLogAppender>;
  Rolling: TRollingFileAppender;
begin
  Repository := TLogRepository.Create();
  { someone already holds a logger, with a setting the text does not repeat }
  Orders := Repository.GetLogger('shop.orders');
  Repository.GetLogger('shop.mail').SetLevel(llTrace);
  LogConfigure(Repository,
    '# the shop' + #10
    + '! another kind of comment' + #10
    + 'status = warn' + #10
    + #13 + #10
    + 'appender.console.type = Console' + #10
    + 'appender.console.target = SYSTEM_OUT' + #10
    + 'appender.console.layout.type = PatternLayout' + #10
    + 'appender.console.layout.pattern = %-5p %c{1}: %m%n' + #10
    + 'appender.file.type = RollingFile' + #10
    + 'appender.file.name = main' + #10
    + 'appender.file.fileName = ' + FFolder + '/shop.log' + #10
    + 'appender.file.layout.type = JsonLayout' + #10
    + 'appender.file.layout.fixed.app = shop' + #10
    + 'appender.file.policies.type = Policies' + #10
    + 'appender.file.policies.size.type = SizeBasedTriggeringPolicy' + #10
    + 'appender.file.policies.size.size = 10MB' + #10
    + 'appender.file.policies.time.interval = 1' + #10
    + 'appender.file.strategy.max = 14' + #10
    + 'appender.file.filter.threshold.type = ThresholdFilter' + #10
    + 'appender.file.filter.threshold.level = warn' + #10
    + 'appender.plain.type : File' + #10
    + 'appender.plain.fileName : ' + FFolder + '/plain.log' + #10
    + 'appender.last.type = Memory' + #10
    + 'appender.last.maxLines = 50' + #10
    + 'rootLogger.level = error' + #10
    + 'rootLogger.appenderRef.one.ref = console' + #10
    + 'rootLogger.appenderRef.two.ref = main' + #10
    + 'logger.orders.name = shop.orders' + #10
    + 'logger.orders.level = DEBUG' + #10
    + 'logger.orders.additivity = false' + #10
    + 'logger.orders.appenderRef.a.ref = last' + #10
    + 'logger.orders.appenderRef.b.ref = plain' + #10
    + 'logger.db.name = shop.db' + #10
    + 'logger.db.level = off');
  AssertEquals('ERROR', LogLevelName(Repository.Root().Level()));
  AssertEquals('console,main', AppenderNames(Repository.Root()));
  AssertTrue(Repository.GetLogger('shop.orders') = Orders);
  AssertEquals('DEBUG', LogLevelName(Orders.Level()));
  AssertFalse(Orders.Additive());
  AssertEquals('last,plain', AppenderNames(Orders));
  AssertEquals('DEBUG', LogLevelName(Repository.GetLogger('shop.orders.payment').Level()));
  AssertEquals('OFF', LogLevelName(Repository.GetLogger('shop.db').Level()));
  AssertEquals('', AppenderNames(Repository.GetLogger('shop.db')));
  { what was set before and the text does not say is gone }
  AssertEquals('ERROR', LogLevelName(Repository.GetLogger('shop.mail').Level()));
  AssertFalse(Repository.GetLogger('shop.mail').HasOwnLevel());
  All := Repository.Root().Appenders();
  AssertTrue(All[0] is TConsoleAppender);
  AssertTrue(All[1] is TRollingFileAppender);
  AssertTrue(All[1].Layout is TJsonLayout);
  AssertTrue(All[0].Layout is TPatternLayout);
  AssertEquals('WARN', LogLevelName(All[1].Threshold));
  AssertEquals('TRACE', LogLevelName(All[0].Threshold));
  Rolling := TRollingFileAppender(All[1]);
  AssertEquals(10485760, Int(Rolling.MaxBytes));
  AssertEquals(14, Rolling.MaxFiles);
  AssertTrue(Rolling.Daily);
  AssertEquals(FFolder + '/shop.log', Rolling.FileName);
  All := Orders.Appenders();
  AssertTrue(All[0] is TMemoryAppender);
  AssertEquals(50, TMemoryAppender(All[0]).MaxLines);
  AssertTrue(All[1] is TFileAppender);
  AssertFalse(All[1] is TRollingFileAppender);
  Repository.CloseAll();
end;

procedure TLogkitConfigTests.TestConfigurationWritesWhereItSays;
var
  Repository: TLogRepository;
  Orders, Mail: TLogger;
begin
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    'appender.all.type = File' + #10
    + 'appender.all.fileName = ' + FFolder + '/all.log' + #10
    + 'appender.all.layout.pattern = %p %c %m%n' + #10
    + 'appender.errors.type = File' + #10
    + 'appender.errors.fileName = ' + FFolder + '/errors.log' + #10
    + 'appender.errors.layout.pattern = %m%n' + #10
    + 'appender.errors.filter.threshold.level = error' + #10
    + 'appender.orders.type = File' + #10
    + 'appender.orders.fileName = ' + FFolder + '/orders.log' + #10
    + 'appender.orders.layout.pattern = %m%n' + #10
    + 'rootLogger = info, all, errors' + #10
    + 'logger.o.name = shop.orders' + #10
    + 'logger.o.level = debug' + #10
    + 'logger.o.appenderRef.x.ref = orders');
  Orders := Repository.GetLogger('shop.orders');
  Mail := Repository.GetLogger('shop.mail');
  Orders.Debug('basket');
  Orders.Error('refused');
  Mail.Debug('not wanted');
  Mail.Info('sent');
  AssertEquals('DEBUG shop.orders basket|ERROR shop.orders refused|INFO shop.mail sent|', Content('all.log'));
  AssertEquals('refused|', Content('errors.log'));
  AssertEquals('basket|refused|', Content('orders.log'));
  { configured again: the files are added to, and what the new text does not name is silent }
  LogConfigure(Repository,
    'appender.all.type = File' + #10
    + 'appender.all.fileName = ' + FFolder + '/all.log' + #10
    + 'appender.all.layout.pattern = %m%n' + #10
    + 'rootLogger = warn, all');
  Orders.Info('not wanted now');
  Orders.Warn('late');
  AssertEquals('DEBUG shop.orders basket|ERROR shop.orders refused|INFO shop.mail sent|late|', Content('all.log'));
  AssertEquals('basket|refused|', Content('orders.log'));
  Repository.CloseAll();
end;

procedure TLogkitConfigTests.TestProperties;
var
  Repository: TLogRepository;
  All: TList<TLogAppender>;
begin
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    'property.folder = ' + FFolder + #10
    + 'property.name = ${env:LOGKIT_TEST_NOT_SET:-fallback}' + #10
    + 'property.file = ${folder}/${name}.log' + #10
    + 'property.empty = ${env:LOGKIT_TEST_NOT_SET:-}' + #10
    + 'appender.a.type = File' + #10
    + 'appender.a.fileName = ${file}' + #10
    + 'appender.a.layout.pattern = ${empty}%m ${env:HOME}%n' + #10
    + 'rootLogger = ${env:LOGKIT_TEST_NOT_SET:-debug}, a');
  All := Repository.Root().Appenders();
  AssertEquals(FFolder + '/fallback.log', TFileAppender(All[0]).FileName);
  AssertEquals('DEBUG', LogLevelName(Repository.Root().Level()));
  Repository.Root().Info('home is');
  AssertEquals('home is ' + GetEnvironmentVariable('HOME') + '|', Content('fallback.log'));
  Repository.CloseAll();
end;

function TLogkitConfigTests.Problem(const Text: string): string;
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

procedure TLogkitConfigTests.TestConfigurationErrors;
var
  Console: string;
begin
  Console := 'appender.c.type = Console' + #10;
  AssertEquals('accepted', Problem(''));
  AssertEquals('accepted', Problem(Console + 'rootLogger = , c'));
  AssertEquals('accepted', Problem(Console + 'rootLogger.level = info'));
  AssertEquals('2 expected key = value', Problem('# x' + #10 + 'rootLogger'));
  AssertEquals('1 expected key = value', Problem('= info'));
  AssertEquals('2 the key rootLogger.level is there twice', Problem('rootLogger.level = info' + #10 + 'rootLogger.level = warn'));
  AssertEquals('1 unknown key: rootLoger.level', Problem('rootLoger.level = info'));
  AssertEquals('2 unknown key: appender.c.colour', Problem(Console + 'appender.c.colour = red'));
  AssertEquals('2 unknown key: appender.c.fileName', Problem(Console + 'appender.c.fileName = /x'));
  AssertEquals('1 not a level: verbose', Problem('rootLogger.level = verbose'));
  AssertEquals('1 not a level: verbose', Problem('rootLogger = verbose'));
  AssertEquals('2 no appender is called d', Problem(Console + 'rootLogger = info, c, d'));
  AssertEquals('2 no appender is called d', Problem(Console + 'rootLogger.appenderRef.x.ref = d'));
  AssertEquals('2 an appenderRef is written rootLogger.appenderRef.x.ref = name of the appender', Problem(Console + 'rootLogger.appenderRef.x = c'));
  AssertEquals('1 the appender c has no type', Problem('appender.c.layout.pattern = %m'));
  AssertEquals('1 unknown appender type: Kafka', Problem('appender.c.type = Kafka'));
  AssertEquals('2 the target is SYSTEM_ERR or SYSTEM_OUT', Problem(Console + 'appender.c.target = printer'));
  AssertEquals('2 unknown layout type: XmlLayout', Problem(Console + 'appender.c.layout.type = XmlLayout'));
  AssertEquals('2 pattern, position 3: unknown conversion %q', Problem(Console + 'appender.c.layout.pattern = %m %q'));
  AssertEquals('2 not a level: loud', Problem(Console + 'appender.c.filter.threshold.level = loud'));
  AssertEquals('3 two appenders are called c', Problem(Console + 'appender.d.name = c' + #10 + 'appender.d.type = Console'));
  AssertEquals('1 the appender f has no fileName', Problem('appender.f.type = File'));
  AssertEquals('2 the log file cannot be opened: ' + FFolder + '/no/such/folder/x.log',
    Problem('appender.f.type = File' + #10 + 'appender.f.fileName = ' + FFolder + '/no/such/folder/x.log'));
  AssertEquals('1 a RollingFile wants policies.size.size, policies.time.interval or both',
    Problem('appender.r.type = RollingFile' + #10 + 'appender.r.fileName = ' + FFolder + '/r.log'));
  AssertEquals('3 not a size (10MB, 500KB, 1GB)',
    Problem('appender.r.type = RollingFile' + #10 + 'appender.r.fileName = ' + FFolder + '/r.log' + #10 + 'appender.r.policies.size.size = big'));
  AssertEquals('3 the only interval is 1: one file a day, or a period of the filePattern',
    Problem('appender.r.type = RollingFile' + #10 + 'appender.r.fileName = ' + FFolder + '/r.log' + #10 + 'appender.r.policies.time.interval = 7'));
  AssertEquals('4 not a number from 1: 0',
    Problem('appender.r.type = RollingFile' + #10 + 'appender.r.fileName = ' + FFolder + '/r.log' + #10
      + 'appender.r.policies.time.interval = 1' + #10 + 'appender.r.strategy.max = 0'));
  AssertEquals('2 not a number from 1: many', Problem('appender.m.type = Memory' + #10 + 'appender.m.maxLines = many'));
  AssertEquals('1 the logger o has no name (logger.o.name = …)', Problem('logger.o.level = debug'));
  AssertEquals('1 a logger with an empty name', Problem('logger.o.name ='));
  AssertEquals('2 additivity is true or false', Problem('logger.o.name = shop' + #10 + 'logger.o.additivity = no'));
  AssertEquals('1 unknown property ${folder}', Problem('rootLogger.level = ${folder}'));
  AssertEquals('1 the environment variable LOGKIT_TEST_NOT_SET is not set', Problem('rootLogger.level = ${env:LOGKIT_TEST_NOT_SET}'));
  AssertEquals('1 a ${ that is not closed', Problem('rootLogger.level = ${env:HOME'));
  { a property is known from its line on }
  AssertEquals('1 unknown property ${level}', Problem('rootLogger.level = ${level}' + #10 + 'property.level = info'));
end;

procedure TLogkitConfigTests.TestAWrongTextChangesNothing;
var
  Repository: TLogRepository;
  Refused: string;
begin
  Repository := TLogRepository.Create();
  LogConfigure(Repository,
    'appender.a.type = File' + #10
    + 'appender.a.fileName = ' + FFolder + '/kept.log' + #10
    + 'appender.a.layout.pattern = %m%n' + #10
    + 'rootLogger = debug, a');
  Refused := '';
  try
    LogConfigure(Repository,
      'appender.b.type = File' + #10
      + 'appender.b.fileName = ' + FFolder + '/never.log' + #10
      + 'rootLogger = error, b' + #10
      + 'logger.x.name = shop' + #10
      + 'logger.x.level = nonsense');
  except
    on E: ELogConfig do
      Refused := E.Message;
  end;
  AssertEquals('log configuration, line 5: not a level: nonsense', Refused);
  AssertEquals('DEBUG', LogLevelName(Repository.Root().Level()));
  AssertEquals('a', AppenderNames(Repository.Root()));
  Repository.Root().Debug('still here');
  AssertEquals('still here|', Content('kept.log'));
  AssertEquals(0, Int(FileSize(FFolder + '/never.log')));
  Repository.CloseAll();
end;

procedure TLogkitConfigTests.TestConfigFile;
var
  Repository: TLogRepository;
  Config: TLogConfigFile;
  Refused: string;
begin
  Repository := TLogRepository.Create();
  Config := TLogConfigFile.Create(Repository, FFolder + '/log.properties');
  AssertEquals(FFolder + '/log.properties', Config.FileName);
  Refused := '';
  try
    Config.Load();
  except
    on E: ELogConfig do
      Refused := E.Message;
  end;
  AssertEquals('log configuration: the file is not there: ' + FFolder + '/log.properties', Refused);
  AssertFalse(Config.ReloadIfChanged());
  Save('log.properties', 'rootLogger.level = warn' + #10);
  Config.Load();
  AssertEquals('WARN', LogLevelName(Repository.Root().Level()));
  AssertFalse(Config.ReloadIfChanged());
  { changed: read again }
  Save('log.properties', 'rootLogger.level = trace' + #10 + '# longer now' + #10);
  AssertTrue(Config.ReloadIfChanged());
  AssertEquals('TRACE', LogLevelName(Repository.Root().Level()));
  AssertFalse(Config.ReloadIfChanged());
  { changed into something wrong: said once, and what was in force stays }
  Save('log.properties', 'rootLogger.level = everything, really' + #10);
  Refused := '';
  try
    Config.ReloadIfChanged();
  except
    on E: ELogConfig do
      Refused := E.Problem;
  end;
  AssertEquals('not a level: everything, really', Refused);
  AssertEquals('TRACE', LogLevelName(Repository.Root().Level()));
  AssertFalse(Config.ReloadIfChanged());
  { put right }
  Save('log.properties', 'rootLogger.level = info' + #10 + '# right again, and longer than before' + #10);
  AssertTrue(Config.ReloadIfChanged());
  AssertEquals('INFO', LogLevelName(Repository.Root().Level()));
  LogConfigureFile(Repository, FFolder + '/log.properties');
end;

procedure TWriterThread.Execute;
var
  Logger: TLogger;
  Context: TLogContext;
  Bound: TBoundLogger;
  Index: Int;
begin
  Context := TLogContext.Create();
  Context.Put('thread', IntToStr(Number));
  Bound := TBoundLogger.Create(Repository.GetLogger('load.writer' + IntToStr(Number)), Context);
  for Index := 1 to Lines do
  begin
    Bound.Info('line ' + IntToStr(Index) + ' of the thread, with some text to make it longer');
    Bound.Debug('never wanted');
    { loggers asked for and levels set while the others log }
    if Index mod 50 = 0 then
    begin
      Logger := Repository.GetLogger('load.writer' + IntToStr(Number) + '.child' + IntToStr(Index));
      Logger.SetLevel(llWarn);
      Logger.Info('never wanted');
      Repository.GetLogger('other' + IntToStr(Number)).SetLevel(llError);
    end;
  end;
end;

(* Eight threads, a rolling file small enough to be put aside many times: every line arrives,
   whole, once. *)
procedure TLogkitConfigTests.TestManyThreads;
const
  ThreadCount = 8;
  LinesEach = 500;
var
  Repository: TLogRepository;
  Rolling: TRollingFileAppender;
  Threads: TList<TWriterThread>;
  Writer: TWriterThread;
  Entries: TList<TDirEntry>;
  AllLines: TList<String>;
  Seen: TList<Int>;
  Index, Position, Total, Broken, Thread, Marker: Int;
  Row: string;
begin
  Repository := TLogRepository.Create();
  Rolling := TRollingFileAppender.Create('load', FFolder + '/load.log', TPatternLayout.Create('%X{thread};%m;end%n'));
  Rolling.MaxBytes := 20000;
  Repository.GetLogger('load').AddAppender(Rolling);
  Threads := TList<TWriterThread>.Create();
  for Index := 1 to ThreadCount do
  begin
    Writer := TWriterThread.Create(True);
    Writer.Repository := Repository;
    Writer.Number := Index;
    Writer.Lines := LinesEach;
    Threads.Add(Writer);
  end;
  for Index := 0 to Threads.Count - 1 do
    Threads[Index].Start();
  for Index := 0 to Threads.Count - 1 do
    Threads[Index].WaitFor();
  Repository.CloseAll();
  AssertEquals(ThreadCount * LinesEach, Int(Rolling.Written));
  AssertEquals(0, Int(Rolling.Failures));
  AssertTrue(Rolling.Rolls > 5);
  Seen := TList<Int>.Create();
  for Index := 0 to ThreadCount do
    Seen.Add(0);
  Total := 0;
  Broken := 0;
  Entries := ListDirectory(FFolder);
  for Index := 0 to Entries.Count - 1 do
    if Copy(Entries[Index].Name, 0, 8) = 'load.log' then
    begin
      AllLines := SplitChar(ReadFile(FFolder + '/' + Entries[Index].Name), 10);
      for Position := 0 to AllLines.Count - 1 do
      begin
        Row := AllLines[Position];
        if Row = '' then
          Continue;
        Total := Total + 1;
        Marker := Pos(';line ', Row);
        Thread := StrToIntDef(Copy(Row, 0, Marker), 0);
        if (Marker < 1) or (Thread < 1) or (Thread > ThreadCount)
          or (Copy(Row, Length(Row) - 4, 4) <> ';end') or (Pos(';end', Row) <> Length(Row) - 4) then
          Broken := Broken + 1
        else
          Seen[Thread] := Seen[Thread] + 1;
      end;
    end;
  AssertEquals(ThreadCount * LinesEach, Total);
  AssertEquals(0, Broken);
  for Index := 1 to ThreadCount do
    AssertEquals(LinesEach, Seen[Index]);
end;

initialization
  RegisterTest(TLogkitConfigTests);

end.
