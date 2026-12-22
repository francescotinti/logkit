(* The appender that sends a mail for an error. *)
unit logkit.mail.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Generics.Collections, DateUtils,
  logkit.event, logkit.layout, logkit.appender, logkit.async, logkit.mail, logkit.logger, logkit.config;

type
  { Keeps what it is asked to send: "recipients / subject / body", the line ends as '|'. }
  TRecordingSender = class(TLogMailSender)
  public
    Mails: TList<String>;
    Refuse, Explode: Boolean;
    constructor Create;
    function Send(const Recipients, Subject, Body: string): Boolean; override;
  end;

  TLogkitMailTests = class(TTestCase)
  private
    function NewEvent(Level: TLogLevel; const Message: string; SecondsLater: Int64): TLogEvent;
    function NewAppender(Sender: TRecordingSender): TMailAppender;
    function Problem(const Text: string): string;
  published
    procedure TestAMailForAnError;
    procedure TestTheSubject;
    procedure TestRepeatedErrorsAreSummarized;
    procedure TestNotTooManyMails;
    procedure TestASenderThatFails;
    procedure TestMailFromAConfiguration;
  end;

implementation

constructor TRecordingSender.Create;
begin
  inherited Create();
  Mails := TList<String>.Create();
  Refuse := False;
  Explode := False;
end;

function TRecordingSender.Send(const Recipients, Subject, Body: string): Boolean;
begin
  if Explode then
    raise Exception.Create('the relay is on fire');
  if Refuse then
    Exit(False);
  Mails.Add(Recipients + ' / ' + Subject + ' / ' + ReplaceAll(Body, #10, '|'));
  Result := True;
end;

{ 2026-12-22 11:05:09.102 UTC, and later }
function TLogkitMailTests.NewEvent(Level: TLogLevel; const Message: string; SecondsLater: Int64): TLogEvent;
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

function TLogkitMailTests.NewAppender(Sender: TRecordingSender): TMailAppender;
begin
  Result := TMailAppender.Create('mail', TPatternLayout.Create('%p %m%n'), Sender);
  Result.Recipients := 'oncall@example.com';
  Result.LocalTime := False;
  Result.Offset := MakeOffset(0, 0);
end;

function TLogkitMailTests.Problem(const Text: string): string;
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

procedure TLogkitMailTests.TestAMailForAnError;
var
  Sender: TRecordingSender;
  Mail: TMailAppender;
begin
  Sender := TRecordingSender.Create();
  Mail := NewAppender(Sender);
  Mail.BufferSize := 3;
  Mail.Threshold := llInfo;
  Mail.Append(NewEvent(llInfo, 'one', 0));
  Mail.Append(NewEvent(llInfo, 'two', 1));
  Mail.Append(NewEvent(llDebug, 'under the threshold', 1));
  Mail.Append(NewEvent(llWarn, 'three', 2));
  Mail.Append(NewEvent(llInfo, 'four', 3));
  AssertEquals(0, Sender.Mails.Count);
  { the error, with the three lines before it }
  Mail.Append(NewEvent(llError, 'the oven is off', 4));
  AssertEquals(1, Sender.Mails.Count);
  AssertEquals('oncall@example.com / ERROR shop: the oven is off / INFO two|WARN three|INFO four|ERROR the oven is off|', Sender.Mails[0]);
  { the lines went with that mail: the next one has only what came after }
  Mail.Append(NewEvent(llFatal, 'and the fridge', 5));
  AssertEquals('oncall@example.com / FATAL shop: and the fridge / FATAL and the fridge|', Sender.Mails[1]);
  AssertEquals(2, Int(Mail.Written));
  AssertEquals(0, Int(Mail.Failures));
  { another level, no lines before }
  Mail.TriggerLevel := llWarn;
  Mail.BufferSize := 0;
  Mail.Append(NewEvent(llInfo, 'not kept', 6));
  Mail.Append(NewEvent(llWarn, 'careful', 7));
  AssertEquals('oncall@example.com / WARN shop: careful / WARN careful|', Sender.Mails[2]);
  Mail.Close();
  AssertEquals(3, Sender.Mails.Count);
end;

procedure TLogkitMailTests.TestTheSubject;
var
  Sender: TRecordingSender;
  Mail: TMailAppender;
  Long: string;
  Index: Int;
  Raised: string;
begin
  Sender := TRecordingSender.Create();
  Mail := NewAppender(Sender);
  Mail.MaxPerHour := 0;
  Mail.UseSubject('[shop, production] %m (%c)');
  AssertEquals('[shop, production] %m (%c)', Mail.SubjectPattern());
  Mail.Append(NewEvent(llError, 'no room on the disk', 0));
  AssertEquals('oncall@example.com / [shop, production] no room on the disk (shop) / ERROR no room on the disk|', Sender.Mails[0]);
  { one line whatever the message holds, and not too long }
  Mail.Append(NewEvent(llError, 'two' + #13 + #10 + 'lines', 1));
  AssertEquals('oncall@example.com / [shop, production] two??lines (shop) / ERROR two??lines|', Sender.Mails[1]);
  Long := '';
  for Index := 1 to 40 do
    Long := Long + 'abcdefghi ';
  Mail.UseSubject('%m');
  Mail.Append(NewEvent(llError, Long, 2));
  AssertEquals('oncall@example.com / ' + Trim(Copy(Long, 0, 150)) + ' / ERROR ' + Long + '|', Sender.Mails[2]);
  { a subject that would be empty }
  Mail.Append(NewEvent(llError, '', 3));
  AssertEquals('oncall@example.com / ERROR / ERROR |', Sender.Mails[3]);
  Raised := '';
  try
    Mail.UseSubject('%m %q');
  except
    on E: ELogPattern do
      Raised := E.Message;
  end;
  AssertEquals('pattern, position 3: unknown conversion %q', Raised);
end;

procedure TLogkitMailTests.TestRepeatedErrorsAreSummarized;
var
  Sender: TRecordingSender;
  Mail: TMailAppender;
begin
  Sender := TRecordingSender.Create();
  Mail := NewAppender(Sender);
  Mail.SummarySeconds := 60;
  Mail.BufferSize := 0;
  Mail.Append(NewEvent(llError, 'order 41 failed', 0));
  AssertEquals(1, Sender.Mails.Count);
  { the same but for the number: counted, not sent }
  Mail.Append(NewEvent(llError, 'order 42 failed', 10));
  Mail.Append(NewEvent(llError, 'order 1043 failed', 20));
  AssertEquals(1, Sender.Mails.Count);
  { another error is another mail }
  Mail.Append(NewEvent(llError, 'the disk is full', 25));
  AssertEquals(2, Sender.Mails.Count);
  AssertEquals('oncall@example.com / ERROR shop: the disk is full / ERROR the disk is full|', Sender.Mails[1]);
  { the minute is over: whatever arrives next makes the summary leave }
  Mail.Append(NewEvent(llInfo, 'all quiet', 61));
  AssertEquals(3, Sender.Mails.Count);
  AssertEquals('oncall@example.com / [2 more] ERROR shop: order 41 failed / '
    + 'The same was logged 2 more times, the last at 2026-12-22 11:05:29:|ERROR order 1043 failed|', Sender.Mails[2]);
  { and the same error is a mail again }
  Mail.Append(NewEvent(llError, 'order 44 failed', 70));
  AssertEquals(4, Sender.Mails.Count);
  AssertEquals('oncall@example.com / ERROR shop: order 44 failed / ERROR order 44 failed|', Sender.Mails[3]);
  { nothing else arrives: the program says what time it is }
  Mail.Append(NewEvent(llError, 'order 45 failed', 80));
  Mail.Tick(MakeInstantUnixMillis((Int64(1797937509) + 100) * 1000));
  AssertEquals(4, Sender.Mails.Count);
  Mail.Tick(MakeInstantUnixMillis((Int64(1797937509) + 131) * 1000));
  AssertEquals(5, Sender.Mails.Count);
  AssertEquals('oncall@example.com / [1 more] ERROR shop: order 44 failed / '
    + 'The same was logged 1 more times, the last at 2026-12-22 11:06:29:|ERROR order 45 failed|', Sender.Mails[4]);
  { an error alone leaves no summary }
  Mail.Append(NewEvent(llError, 'alone', 200));
  Mail.Tick(MakeInstantUnixMillis((Int64(1797937509) + 300) * 1000));
  AssertEquals(6, Sender.Mails.Count);
  { the program ends with a count open: it is sent at Close }
  Mail.Append(NewEvent(llError, 'order 50 failed', 400));
  Mail.Append(NewEvent(llError, 'order 51 failed', 401));
  AssertEquals(7, Sender.Mails.Count);
  Mail.Close();
  AssertEquals(8, Sender.Mails.Count);
  AssertEquals('oncall@example.com / [1 more] ERROR shop: order 50 failed / '
    + 'The same was logged 1 more times, the last at 2026-12-22 11:11:50:|ERROR order 51 failed|', Sender.Mails[7]);
  AssertEquals(8, Int(Mail.Written));
  { without the mask a number makes another error }
  Sender := TRecordingSender.Create();
  Mail := NewAppender(Sender);
  Mail.SummarySeconds := 60;
  Mail.MaskDigits := False;
  Mail.Append(NewEvent(llError, 'order 41 failed', 0));
  Mail.Append(NewEvent(llError, 'order 42 failed', 1));
  Mail.Append(NewEvent(llError, 'order 42 failed', 2));
  AssertEquals(2, Sender.Mails.Count);
end;

procedure TLogkitMailTests.TestNotTooManyMails;
var
  Sender: TRecordingSender;
  Mail: TMailAppender;
begin
  Sender := TRecordingSender.Create();
  Mail := NewAppender(Sender);
  Mail.MaxPerHour := 2;
  Mail.BufferSize := 0;
  Mail.Append(NewEvent(llError, 'first', 0));
  Mail.Append(NewEvent(llError, 'second', 10));
  Mail.Append(NewEvent(llError, 'third', 20));
  Mail.Append(NewEvent(llError, 'fourth', 30));
  AssertEquals(2, Sender.Mails.Count);
  AssertEquals(2, Int(Mail.HeldBack));
  { an hour after the first there is room for one, and it says what was not sent }
  Mail.Append(NewEvent(llError, 'fifth', 3599));
  AssertEquals(2, Sender.Mails.Count);
  Mail.Append(NewEvent(llError, 'sixth', 3601));
  AssertEquals(3, Sender.Mails.Count);
  AssertEquals('oncall@example.com / ERROR shop: sixth / Mails not sent before this one (more than 2 an hour): 3||ERROR sixth|', Sender.Mails[2]);
  AssertEquals(3, Int(Mail.HeldBack));
  Mail.Append(NewEvent(llError, 'seventh', 3611));
  AssertEquals('oncall@example.com / ERROR shop: seventh / ERROR seventh|', Sender.Mails[3]);
end;

procedure TLogkitMailTests.TestASenderThatFails;
var
  Sender: TRecordingSender;
  Mail: TMailAppender;
begin
  Sender := TRecordingSender.Create();
  Mail := NewAppender(Sender);
  Sender.Refuse := True;
  Mail.Append(NewEvent(llError, 'nobody hears', 0));
  AssertEquals(0, Int(Mail.Written));
  AssertEquals(1, Int(Mail.Failures));
  { a sender that raises does not stop the program that logs }
  Sender.Refuse := False;
  Sender.Explode := True;
  Mail.Append(NewEvent(llError, 'nor this', 1));
  AssertEquals(2, Int(Mail.Failures));
  Sender.Explode := False;
  Mail.Append(NewEvent(llError, 'this one yes', 2));
  AssertEquals(1, Int(Mail.Written));
  { no sender at all }
  Mail := TMailAppender.Create('nobody', TPatternLayout.Create('%m%n'), nil);
  Mail.Append(NewEvent(llError, 'into the void', 3));
  AssertEquals(1, Int(Mail.Failures));
end;

procedure TLogkitMailTests.TestMailFromAConfiguration;
const
  Console = 'appender.c.type = Console' + #10;
var
  Sender: TRecordingSender;
  Repository: TLogRepository;
  Found: TList<TMailAppender>;
  Mail: TMailAppender;
begin
  Sender := TRecordingSender.Create();
  LogMailUse(Sender);
  try
    Repository := TLogRepository.Create();
    LogConfigure(Repository,
      'appender.mail.type = SMTP' + #10
      + 'appender.mail.to = oncall@example.com, boss@example.com' + #10
      + 'appender.mail.subject = [shop] %p %m' + #10
      + 'appender.mail.layout.pattern = %p %c %m%n' + #10
      + 'appender.mail.bufferSize = 2' + #10
      + 'appender.mail.triggerLevel = warn' + #10
      + 'appender.mail.burstSummarizingSeconds = 300' + #10
      + 'appender.mail.maxPerHour = 7' + #10
      + 'appender.queue.type = Async' + #10
      + 'appender.queue.appenderRef.a.ref = mail' + #10
      + 'rootLogger = info, queue' + #10);
    Found := LogMailAppenders(Repository);
    AssertEquals(1, Found.Count);
    Mail := Found[0];
    AssertEquals('oncall@example.com, boss@example.com', Mail.Recipients);
    AssertEquals('[shop] %p %m', Mail.SubjectPattern());
    AssertEquals(2, Mail.BufferSize);
    AssertEquals('WARN', LogLevelName(Mail.TriggerLevel));
    AssertEquals(300, Mail.SummarySeconds);
    AssertEquals(7, Mail.MaxPerHour);
    Repository.GetLogger('shop').Info('opened');
    Repository.GetLogger('shop').Warn('the till is short');
    Repository.GetLogger('shop').Warn('the till is short');
    { the queue is written, and the count that was open is sent }
    Repository.CloseAll();
    AssertEquals(2, Sender.Mails.Count);
    AssertEquals('oncall@example.com, boss@example.com / [shop] WARN the till is short / INFO shop opened|WARN shop the till is short|', Sender.Mails[0]);
    AssertEquals(0, Pos('oncall@example.com, boss@example.com / [1 more] [shop] WARN the till is short / The same was logged 1 more times, the last at ', Sender.Mails[1]));
    { defaults }
    LogConfigure(Repository, 'appender.mail.type = SMTP' + #10 + 'appender.mail.to = a@example.com' + #10 + 'rootLogger = info, mail' + #10);
    Mail := LogMailAppenders(Repository)[0];
    AssertEquals('%p %c: %m', Mail.SubjectPattern());
    AssertEquals(20, Mail.BufferSize);
    AssertEquals('ERROR', LogLevelName(Mail.TriggerLevel));
    AssertEquals(0, Mail.SummarySeconds);
    AssertEquals(30, Mail.MaxPerHour);
    LogMailTick(Repository, InstantNow());
    Repository.CloseAll();
    { what is refused }
    AssertEquals('1 the SMTP appender m has no "to"', Problem('appender.m.type = SMTP'));
    AssertEquals('3 subject pattern, position 0: unknown conversion %q',
      Problem('appender.m.type = SMTP' + #10 + 'appender.m.to = a@example.com' + #10 + 'appender.m.subject = %q'));
    AssertEquals('3 not a level: sometimes',
      Problem('appender.m.type = SMTP' + #10 + 'appender.m.to = a@example.com' + #10 + 'appender.m.triggerLevel = sometimes'));
    AssertEquals('3 not a number from 0: -1',
      Problem('appender.m.type = SMTP' + #10 + 'appender.m.to = a@example.com' + #10 + 'appender.m.maxPerHour = -1'));
    { how the mail leaves is the program's business, not the file's }
    AssertEquals('3 unknown key: appender.m.smtpHost',
      Problem('appender.m.type = SMTP' + #10 + 'appender.m.to = a@example.com' + #10 + 'appender.m.smtpHost = localhost'));
  finally
    LogMailUse(nil);
  end;
  AssertEquals('1 this program does not say how mail is sent: no SMTP appender',
    Problem('appender.m.type = SMTP' + #10 + 'appender.m.to = a@example.com'));
end;

initialization
  RegisterTest(TLogkitMailTests);

end.
