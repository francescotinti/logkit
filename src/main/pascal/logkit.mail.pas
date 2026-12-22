(* An appender that sends a mail when something goes wrong.

   The library does not speak SMTP: the program gives a TLogMailSender, which sends one message
   the way the program sends its mail. The appender decides when, and what the message says.

     Mail := TMailAppender.Create('mail', TPatternLayout.Create('%d %-5p %c - %m%n'), Sender);
     Mail.Recipients := 'who-is-on-call@example.com';
     Mail.UseSubject('[shop] %p %c: %m');
     Mail.SummarySeconds := 300;
     RootLogger().AddAppender(Mail);

   - An event at TriggerLevel or above (llError if not said) sends a mail. The subject is
     composed from the event with a pattern of its own, so that in a mailbox two different
     errors are two different lines, and the same error is one conversation.
   - The events below that level are not sent: the last BufferSize of them are kept, and go in
     the mail of the next error, before its line: what happened just before.
   - With SummarySeconds, an error like one already sent in the last so many seconds is not
     sent again: it is counted, and when the time is over one mail says how many more there
     were, with the last one. "Like" means the same logger, level and class of the exception,
     and the same message once its digits are masked (MaskDigits): "order 41 failed" and "order
     42 failed" are the same error.
   - MaxPerHour is a ceiling on the mails, whatever happens; those not sent are counted and the
     next mail says how many they were.

   The appender has no thread: the time of a summary is looked at when another event arrives,
   when the program calls Tick (LogMailTick for all those of a repository; once a second is
   enough) and at Close. Sending a mail takes time: the event that causes one waits for the
   sender, so this appender belongs behind a TAsyncAppender.

   The subject from a pattern, the lines before the error and the summary of repeated errors
   are ideas of openutils-log4j (DynamicSubjectSMTPAppender, AlternateSMTPAppender,
   ExtendedSmtpAppender; Apache-2.0); nothing of its code is here. *)
unit logkit.mail;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, logkit.lock, logkit.event, logkit.layout,
  logkit.appender, logkit.async, logkit.logger;

const
  LogMailDefaultSubject = '%p %c: %m';
  LogMailMaxSubject = 150;
  LogMailDefaultBuffer = 20;
  LogMailDefaultPerHour = 30;

type
  { How the program sends a message. Recipients is what the appender was given, as it is. The
    base class sends nothing. It can be called by several threads at once. }
  TLogMailSender = class
  public
    function Send(const Recipients, Subject, Body: string): Boolean; virtual;
  end;

  TMailBurst = class
  public
    Key, Subject, LastText: string;
    FirstMillis, LastMillis: Int64;
    More: Int;
  end;

  TMailAppender = class(TLogAppender)
  private
    FSender: TLogMailSender;
    FSubject: TPatternLayout;
    FBefore: TList<String>;
    FBursts: TList<TMailBurst>;
    FSentAt: TList<Int64>;
    FHeld: Int;
    FHeldInAll: Int64;
    FLastMillis: Int64;
    function KeyOf(Event: TLogEvent): string;
    function SubjectOf(Event: TLogEvent): string;
    function MomentText(Millis: Int64): string;
    procedure Expire(NowMillis: Int64; Everything: Boolean; Subjects, Bodies: TList<String>);
    procedure Queue(NowMillis: Int64; const Subject, Body: string; Subjects, Bodies: TList<String>);
    function SendOne(const Subject, Body: string): Boolean;
    procedure Deliver(Subjects, Bodies: TList<String>);
  protected
    procedure DoClose; override;
  public
    { Who the mail is for: given to the sender as it is. }
    Recipients: string;
    TriggerLevel: TLogLevel;
    { How many lines before an error go with it (0: none). }
    BufferSize: Int;
    { 0: every error is a mail. }
    SummarySeconds: Int;
    MaskDigits: Boolean;
    { 0: no ceiling. }
    MaxPerHour: Int;
    { For the moment written in a summary: as in the layouts. }
    LocalTime: Boolean;
    Offset: TTimeZoneOffset;
    constructor Create(const AName: string; ALayout: TLogLayout; ASender: TLogMailSender);
    { The pattern of the subject (an ELogPattern if it cannot be read). The subject is one
      line, cut at LogMailMaxSubject bytes. }
    procedure UseSubject(const Pattern: string);
    function SubjectPattern: string;
    procedure Append(Event: TLogEvent); override;
    { Sends the summaries whose time is over at Moment. }
    procedure Tick(Moment: TInstant);
    { Written counts the mails sent, Failures those the sender could not send; HeldBack those
      not sent because of MaxPerHour. }
    property HeldBack: Int64 read FHeldInAll;
  end;

{ The sender that a configuration gives to its SMTP appenders: the program says it once,
  before reading a configuration. }
procedure LogMailUse(Sender: TLogMailSender);
function LogMailSender: TLogMailSender;
{ The mail appenders of a repository, also those behind an Async appender. }
function LogMailAppenders(Repository: TLogRepository): TList<TMailAppender>;
procedure LogMailTick(Repository: TLogRepository; Moment: TInstant);

implementation

var
  SharedSender: TLogMailSender;

procedure LogMailUse(Sender: TLogMailSender);
begin
  SharedSender := Sender;
end;

function LogMailSender: TLogMailSender;
begin
  Result := SharedSender;
end;

function LogMailAppenders(Repository: TLogRepository): TList<TMailAppender>;
var
  All, Behind: TList<TLogAppender>;
  Index, Position: Int;
begin
  Result := TList<TMailAppender>.Create();
  All := Repository.Appenders();
  for Index := 0 to All.Count - 1 do
    if All[Index] is TMailAppender then
      Result.Add(TMailAppender(All[Index]))
    else if All[Index] is TAsyncAppender then
    begin
      Behind := TAsyncAppender(All[Index]).Targets();
      for Position := 0 to Behind.Count - 1 do
        if Behind[Position] is TMailAppender then
          Result.Add(TMailAppender(Behind[Position]));
    end;
end;

procedure LogMailTick(Repository: TLogRepository; Moment: TInstant);
var
  All: TList<TMailAppender>;
  Index: Int;
begin
  All := LogMailAppenders(Repository);
  for Index := 0 to All.Count - 1 do
    All[Index].Tick(Moment);
end;

function TLogMailSender.Send(const Recipients, Subject, Body: string): Boolean;
begin
  Result := False;
end;

constructor TMailAppender.Create(const AName: string; ALayout: TLogLayout; ASender: TLogMailSender);
begin
  inherited Create(AName, ALayout);
  FSender := ASender;
  FSubject := TPatternLayout.Create(LogMailDefaultSubject);
  FBefore := TList<String>.Create();
  FBursts := TList<TMailBurst>.Create();
  FSentAt := TList<Int64>.Create();
  FHeld := 0;
  FHeldInAll := 0;
  FLastMillis := 0;
  Recipients := '';
  TriggerLevel := llError;
  BufferSize := LogMailDefaultBuffer;
  SummarySeconds := 0;
  MaskDigits := True;
  MaxPerHour := LogMailDefaultPerHour;
  LocalTime := True;
  Offset.TotalSeconds := 0;
end;

procedure TMailAppender.UseSubject(const Pattern: string);
var
  Made: TPatternLayout;
begin
  Made := TPatternLayout.Create(Pattern);
  FLock.Lock();
  try
    FSubject := Made;
  finally
    FLock.Unlock();
  end;
end;

function TMailAppender.SubjectPattern: string;
begin
  Result := FSubject.Pattern;
end;

function TMailAppender.MomentText(Millis: Int64): string;
begin
  if LocalTime then
    Result := LogFormatMoment('yyyy-MM-dd HH:mm:ss', MakeInstantUnixMillis(Millis), SystemOffset())
  else
    Result := LogFormatMoment('yyyy-MM-dd HH:mm:ss', MakeInstantUnixMillis(Millis), Offset);
end;

{ What makes two errors the same error. }
function TMailAppender.KeyOf(Event: TLogEvent): string;
var
  Builder: TStringBuilder;
  Index, Most: Int;
begin
  Builder := TStringBuilder.Create();
  Builder.Append(Event.LoggerName);
  Builder.AppendByte(1);
  Builder.Append(LogLevelName(Event.Level));
  Builder.AppendByte(1);
  Builder.Append(Event.ErrorClass);
  Builder.AppendByte(1);
  Most := Length(Event.Message);
  if Most > 300 then
    Most := 300;
  for Index := 0 to Most - 1 do
    if MaskDigits and (Event.Message[Index] >= 48) and (Event.Message[Index] <= 57) then
    begin
      { a number of any length is one mark }
      if (Index = 0) or (Event.Message[Index - 1] < 48) or (Event.Message[Index - 1] > 57) then
        Builder.AppendByte(35);
    end
    else
      Builder.AppendByte(Event.Message[Index]);
  Result := Builder.ToString();
end;

{ One line, not too long, never empty. }
function TMailAppender.SubjectOf(Event: TLogEvent): string;
var
  Builder: TStringBuilder;
  Text: string;
  Index, Most: Int;
begin
  Text := '';
  try
    Text := FSubject.Format(Event);
  except
    on E: Exception do
      Text := '';
  end;
  Most := Length(Text);
  if Most > LogMailMaxSubject then
  begin
    Most := LogMailMaxSubject;
    { not in the middle of a character of several bytes }
    while (Most > 0) and (Text[Most] >= 128) and (Text[Most] < 192) do
      Most := Most - 1;
  end;
  Builder := TStringBuilder.Create();
  for Index := 0 to Most - 1 do
    if Text[Index] < 32 then
      Builder.AppendByte(32)
    else
      Builder.AppendByte(Text[Index]);
  Result := Trim(Builder.ToString());
  if Result = '' then
    Result := LogLevelName(Event.Level);
end;

{ With the lock held. A mail is added to the two lists, or counted as held back. }
procedure TMailAppender.Queue(NowMillis: Int64; const Subject, Body: string; Subjects, Bodies: TList<String>);
var
  Text: string;
begin
  while (FSentAt.Count > 0) and (NowMillis - FSentAt[0] >= 3600000) do
    FSentAt.Delete(0);
  if (MaxPerHour > 0) and (FSentAt.Count >= MaxPerHour) then
  begin
    FHeld := FHeld + 1;
    FHeldInAll := FHeldInAll + 1;
    Exit;
  end;
  Text := Body;
  if FHeld > 0 then
    Text := 'Mails not sent before this one (more than ' + IntToStr(MaxPerHour) + ' an hour): ' + IntToStr(FHeld)
      + #10 + #10 + Body;
  FHeld := 0;
  FSentAt.Add(NowMillis);
  Subjects.Add(Subject);
  Bodies.Add(Text);
end;

{ With the lock held. The summaries whose time is over (or all of them) become mails. }
procedure TMailAppender.Expire(NowMillis: Int64; Everything: Boolean; Subjects, Bodies: TList<String>);
var
  Index: Int;
  Burst: TMailBurst;
begin
  Index := 0;
  while Index < FBursts.Count do
  begin
    Burst := FBursts[Index];
    if Everything or (NowMillis - Burst.FirstMillis >= Int64(SummarySeconds) * 1000) then
    begin
      if Burst.More > 0 then
        Queue(NowMillis, '[' + IntToStr(Burst.More) + ' more] ' + Burst.Subject,
          'The same was logged ' + IntToStr(Burst.More) + ' more times, the last at ' + MomentText(Burst.LastMillis)
          + ':' + #10 + Burst.LastText, Subjects, Bodies);
      FBursts.Delete(Index);
    end
    else
      Index := Index + 1;
  end;
end;

function TMailAppender.SendOne(const Subject, Body: string): Boolean;
begin
  Result := False;
  try
    if FSender <> nil then
      Result := FSender.Send(Recipients, Subject, Body);
  except
    on E: Exception do
      Result := False;
  end;
end;

{ Without the lock: sending takes time. }
procedure TMailAppender.Deliver(Subjects, Bodies: TList<String>);
var
  Index: Int;
  Sent: Boolean;
begin
  for Index := 0 to Subjects.Count - 1 do
  begin
    Sent := SendOne(Subjects[Index], Bodies[Index]);
    FLock.Lock();
    if Sent then
      FWritten := FWritten + 1
    else
      FFailures := FFailures + 1;
    FLock.Unlock();
  end;
end;

procedure TMailAppender.Append(Event: TLogEvent);
var
  Text, Key, Body: string;
  Subjects, Bodies: TList<String>;
  Burst: TMailBurst;
  NowMillis: Int64;
  Index: Int;
  Builder: TStringBuilder;
begin
  if (Event.Level = llOff) or (Ord(Event.Level) < Ord(Threshold)) then
    Exit;
  Text := '';
  try
    Text := FLayout.Format(Event);
  except
    on E: Exception do
      Text := '';
  end;
  Subjects := TList<String>.Create();
  Bodies := TList<String>.Create();
  NowMillis := Event.Moment.ToUnixMillis();
  FLock.Lock();
  try
    FLastMillis := NowMillis;
    Expire(NowMillis, False, Subjects, Bodies);
    if Ord(Event.Level) >= Ord(TriggerLevel) then
    begin
      Burst := nil;
      Key := '';
      if SummarySeconds > 0 then
      begin
        Key := KeyOf(Event);
        for Index := 0 to FBursts.Count - 1 do
          if FBursts[Index].Key = Key then
            Burst := FBursts[Index];
      end;
      if Burst <> nil then
      begin
        Burst.More := Burst.More + 1;
        Burst.LastMillis := NowMillis;
        Burst.LastText := Text;
      end
      else
      begin
        Builder := TStringBuilder.Create();
        for Index := 0 to FBefore.Count - 1 do
          Builder.Append(FBefore[Index]);
        Builder.Append(Text);
        Body := Builder.ToString();
        FBefore.Clear();
        Burst := TMailBurst.Create();
        Burst.Key := Key;
        Burst.Subject := SubjectOf(Event);
        Burst.LastText := Text;
        Burst.FirstMillis := NowMillis;
        Burst.LastMillis := NowMillis;
        Burst.More := 0;
        if SummarySeconds > 0 then
          FBursts.Add(Burst);
        Queue(NowMillis, Burst.Subject, Body, Subjects, Bodies);
      end;
    end
    else if BufferSize > 0 then
    begin
      FBefore.Add(Text);
      while FBefore.Count > BufferSize do
        FBefore.Delete(0);
    end;
  finally
    FLock.Unlock();
  end;
  Deliver(Subjects, Bodies);
end;

procedure TMailAppender.Tick(Moment: TInstant);
var
  Subjects, Bodies: TList<String>;
begin
  Subjects := TList<String>.Create();
  Bodies := TList<String>.Create();
  FLock.Lock();
  try
    Expire(Moment.ToUnixMillis(), False, Subjects, Bodies);
  finally
    FLock.Unlock();
  end;
  Deliver(Subjects, Bodies);
end;

{ The summaries that were waiting are sent now: the program is ending. Called with the lock held. }
procedure TMailAppender.DoClose;
var
  Subjects, Bodies: TList<String>;
  Index: Int;
begin
  Subjects := TList<String>.Create();
  Bodies := TList<String>.Create();
  Expire(FLastMillis, True, Subjects, Bodies);
  for Index := 0 to Subjects.Count - 1 do
    if SendOne(Subjects[Index], Bodies[Index]) then
      FWritten := FWritten + 1
    else
      FFailures := FFailures + 1;
end;

initialization
  SharedSender := nil;

end.
