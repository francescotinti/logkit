(* Layouts: how an event becomes text.

  TPatternLayout follows log4j's PatternLayout. A conversion is %[-][min][.max]name[{argument}]:

    %d            the moment: 2026-12-22 12:05:09,102
    %d{ISO8601}   2026-12-22T12:05:09,102
    %d{...}       a format of your own: yyyy MM dd HH mm ss SSS, XXX for the offset (+01:00),
                  anything else as it is
    %p  %level    the level; %-5p pads it to five on the right
    %c  %logger   the logger's name; %c{1} only its last piece, %c{2} the last two
    %m  %msg      the message
    %X{key}       a value of the event's context ('' if missing); %X all of it: key=value, …
    %ex           the exception logged with the message: Class: message ('' if none)
    %n            end of line
    %%            a percent sign

  An event with an exception and a pattern without %ex: the exception is added at the end of
  the line, so it is never lost. Control characters in the message, in the exception and in
  the context become '?' (Sanitize): what comes from outside cannot forge a line. *)
unit logkit.layout;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, logkit.event;

const
  LogDefaultPattern = '%d %-5p %c - %m%n';
  LogDefaultDateFormat = 'yyyy-MM-dd HH:mm:ss,SSS';
  LogIsoDateFormat = 'yyyy-MM-ddTHH:mm:ss,SSS';

type
  { A pattern that cannot be read. Position is where, counted from 0. }
  ELogPattern = class(Exception)
  public
    Position: Int;
    constructor CreateAt(const Problem: string; APosition: Int);
  end;

  TLogLayout = class
  public
    { The base class writes the message and an end of line. }
    function Format(Event: TLogEvent): string; virtual;
  end;

  TPatternLayout = class(TLogLayout)
  private
    FPattern: string;
    { one entry per piece: what it is, its text (a literal, or the argument in braces), widths }
    FKinds: TList<Int>;
    FTexts: TList<String>;
    FMinWidths, FMaxWidths: TList<Int>;
    FLeftAligned: TList<Boolean>;
    FHasError: Boolean;
    procedure Compile;
    procedure AddPiece(Kind: Int; const Text: string; MinWidth, MaxWidth: Int; LeftAligned: Boolean);
    function Clean(const Text: string): string;
    function PieceText(Index: Int; Event: TLogEvent): string;
  public
    { True (the default): the moment is written in the time of the place, asked of the system
      at every event (so a change of the clocks is followed). False: with Offset. }
    LocalTime: Boolean;
    Offset: TTimeZoneOffset;
    Sanitize: Boolean;
    constructor Create(const Pattern: string);
    function Format(Event: TLogEvent): string; override;
    property Pattern: string read FPattern;
  end;

{ A moment in a format made of yyyy MM dd HH mm ss SSS XXX; the rest is copied. }
function LogFormatMoment(const DateFormat: string; Moment: TInstant; Offset: TTimeZoneOffset): string;
{ Bytes under 32 and 127 become '?'. }
function LogSanitize(const Text: string): string;

implementation

const
  PieceLiteral = 0;
  PieceDate = 1;
  PieceLevel = 2;
  PieceLogger = 3;
  PieceMessage = 4;
  PieceContext = 5;
  PieceError = 6;
  PieceNewLine = 7;

constructor ELogPattern.CreateAt(const Problem: string; APosition: Int);
begin
  inherited Create('pattern, position ' + IntToStr(APosition) + ': ' + Problem);
  Position := APosition;
end;

function TLogLayout.Format(Event: TLogEvent): string;
begin
  Result := Event.Message + #10;
end;

{ Value in Width decimal digits, with zeros in front. }
procedure AppendDigits(Builder: TStringBuilder; Value, Width: Int);
var
  Divisor, Position, Rest: Int;
begin
  Divisor := 1;
  for Position := 2 to Width do
    Divisor := Divisor * 10;
  Rest := Value;
  if Rest < 0 then
    Rest := 0;
  Rest := Rest mod (Divisor * 10);
  while Divisor > 0 do
  begin
    Builder.AppendByte(48 + Rest div Divisor);
    Rest := Rest mod Divisor;
    Divisor := Divisor div 10;
  end;
end;

{ How many times the byte at Position is repeated from there on, up to Most. }
function RunLength(const Text: string; Position, Most: Int): Int;
begin
  Result := 1;
  while (Result < Most) and (Position + Result < Length(Text)) and (Text[Position + Result] = Text[Position]) do
    Result := Result + 1;
end;

function LogFormatMoment(const DateFormat: string; Moment: TInstant; Offset: TTimeZoneOffset): string;
var
  Builder: TStringBuilder;
  Local: TDateTime;
  Position, Code, Run: Int;
begin
  Local := Moment.ToLocalDateTime(Offset);
  Builder := TStringBuilder.Create();
  Position := 0;
  while Position < Length(DateFormat) do
  begin
    Code := DateFormat[Position];
    Run := 1;
    { y M d H m s S X: the only letters that may mean something }
    if (Code = 121) or (Code = 83) or (Code = 88) then
      Run := RunLength(DateFormat, Position, 4)
    else if (Code = 77) or (Code = 100) or (Code = 72) or (Code = 109) or (Code = 115) then
      Run := RunLength(DateFormat, Position, 2);
    if (Code = 121) and (Run = 4) then
      AppendDigits(Builder, Local.Date.Year, 4)
    else if (Code = 83) and (Run >= 3) then
    begin
      AppendDigits(Builder, Local.Time.Nanosecond div 1000000, 3);
      Run := 3;
    end
    else if (Code = 88) and (Run >= 3) then
    begin
      if Offset.TotalSeconds = 0 then
        Builder.Append('+00:00')
      else
        Builder.Append(Offset.ToString());
      Run := 3;
    end
    else if (Code = 77) and (Run = 2) then
      AppendDigits(Builder, Local.Date.Month, 2)
    else if (Code = 100) and (Run = 2) then
      AppendDigits(Builder, Local.Date.Day, 2)
    else if (Code = 72) and (Run = 2) then
      AppendDigits(Builder, Local.Time.Hour, 2)
    else if (Code = 109) and (Run = 2) then
      AppendDigits(Builder, Local.Time.Minute, 2)
    else if (Code = 115) and (Run = 2) then
      AppendDigits(Builder, Local.Time.Second, 2)
    else
    begin
      Builder.AppendByte(Code);
      Run := 1;
    end;
    Position := Position + Run;
  end;
  Result := Builder.ToString();
end;

function LogSanitize(const Text: string): string;
var
  Builder: TStringBuilder;
  Position: Int;
  Dirty: Boolean;
begin
  Dirty := False;
  for Position := 0 to Length(Text) - 1 do
    if (Text[Position] < 32) or (Text[Position] = 127) then
      Dirty := True;
  if not Dirty then
    Exit(Text);
  Builder := TStringBuilder.Create();
  for Position := 0 to Length(Text) - 1 do
    if (Text[Position] < 32) or (Text[Position] = 127) then
      Builder.AppendByte(63)
    else
      Builder.AppendByte(Text[Position]);
  Result := Builder.ToString();
end;

constructor TPatternLayout.Create(const Pattern: string);
begin
  inherited Create();
  FPattern := Pattern;
  FKinds := TList<Int>.Create();
  FTexts := TList<String>.Create();
  FMinWidths := TList<Int>.Create();
  FMaxWidths := TList<Int>.Create();
  FLeftAligned := TList<Boolean>.Create();
  FHasError := False;
  LocalTime := True;
  Offset.TotalSeconds := 0;
  Sanitize := True;
  Compile();
end;

procedure TPatternLayout.AddPiece(Kind: Int; const Text: string; MinWidth, MaxWidth: Int; LeftAligned: Boolean);
begin
  FKinds.Add(Kind);
  FTexts.Add(Text);
  FMinWidths.Add(MinWidth);
  FMaxWidths.Add(MaxWidth);
  FLeftAligned.Add(LeftAligned);
end;

function IsLetter(Code: Int): Boolean;
begin
  Result := ((Code >= 97) and (Code <= 122)) or ((Code >= 65) and (Code <= 90));
end;

function IsDigit(Code: Int): Boolean;
begin
  Result := (Code >= 48) and (Code <= 57);
end;

procedure TPatternLayout.Compile;
var
  Position, Start, MinWidth, MaxWidth, Kind, Closing: Int;
  LeftAligned: Boolean;
  Literal: TStringBuilder;
  Name, Argument: string;
begin
  Literal := TStringBuilder.Create();
  Position := 0;
  while Position < Length(FPattern) do
  begin
    if FPattern[Position] <> 37 then
    begin
      Literal.AppendByte(FPattern[Position]);
      Position := Position + 1;
      Continue;
    end;
    Start := Position;
    Position := Position + 1;
    if Position >= Length(FPattern) then
      raise ELogPattern.CreateAt('a % with nothing after it', Start);
    if FPattern[Position] = 37 then
    begin
      Literal.AppendByte(37);
      Position := Position + 1;
      Continue;
    end;
    LeftAligned := False;
    MinWidth := 0;
    MaxWidth := 0;
    if FPattern[Position] = 45 then
    begin
      LeftAligned := True;
      Position := Position + 1;
    end;
    while (Position < Length(FPattern)) and IsDigit(FPattern[Position]) do
    begin
      MinWidth := MinWidth * 10 + (FPattern[Position] - 48);
      Position := Position + 1;
    end;
    if (Position < Length(FPattern)) and (FPattern[Position] = 46) then
    begin
      Position := Position + 1;
      while (Position < Length(FPattern)) and IsDigit(FPattern[Position]) do
      begin
        MaxWidth := MaxWidth * 10 + (FPattern[Position] - 48);
        Position := Position + 1;
      end;
    end;
    if (MinWidth > 1000) or (MaxWidth > 100000) then
      raise ELogPattern.CreateAt('a width out of range', Start);
    Name := '';
    while (Position < Length(FPattern)) and IsLetter(FPattern[Position]) do
    begin
      Name := Name + Copy(FPattern, Position, 1);
      Position := Position + 1;
    end;
    Argument := '';
    if (Position < Length(FPattern)) and (FPattern[Position] = 123) then
    begin
      Closing := Position + 1;
      while (Closing < Length(FPattern)) and (FPattern[Closing] <> 125) do
        Closing := Closing + 1;
      if Closing >= Length(FPattern) then
        raise ELogPattern.CreateAt('a brace that is not closed', Position);
      Argument := Copy(FPattern, Position + 1, Closing - Position - 1);
      Position := Closing + 1;
    end;
    if (Name = 'd') or (Name = 'date') then
      Kind := PieceDate
    else if (Name = 'p') or (Name = 'level') then
      Kind := PieceLevel
    else if (Name = 'c') or (Name = 'logger') then
      Kind := PieceLogger
    else if (Name = 'm') or (Name = 'msg') or (Name = 'message') then
      Kind := PieceMessage
    else if Name = 'X' then
      Kind := PieceContext
    else if (Name = 'ex') or (Name = 'exception') or (Name = 'throwable') then
      Kind := PieceError
    else if Name = 'n' then
      Kind := PieceNewLine
    else if Name = '' then
      raise ELogPattern.CreateAt('a % that is not followed by a name', Start)
    else
      raise ELogPattern.CreateAt('unknown conversion %' + Name, Start);
    if Kind = PieceDate then
    begin
      if (Argument = '') or (Argument = 'DEFAULT') then
        Argument := LogDefaultDateFormat
      else if Argument = 'ISO8601' then
        Argument := LogIsoDateFormat;
    end;
    if (Kind = PieceLogger) and (Argument <> '') and (StrToIntDef(Argument, 0) < 1) then
      raise ELogPattern.CreateAt('%c{n} wants a number from 1', Start);
    if Kind = PieceError then
      FHasError := True;
    if Literal.Length > 0 then
    begin
      AddPiece(PieceLiteral, Literal.ToString(), 0, 0, False);
      Literal := TStringBuilder.Create();
    end;
    AddPiece(Kind, Argument, MinWidth, MaxWidth, LeftAligned);
  end;
  if Literal.Length > 0 then
    AddPiece(PieceLiteral, Literal.ToString(), 0, 0, False);
end;

function TPatternLayout.Clean(const Text: string): string;
begin
  if Sanitize then
    Result := LogSanitize(Text)
  else
    Result := Text;
end;

{ The last Count pieces of a dotted name. }
function LastPieces(const Name: string; Count: Int): string;
var
  Position, Seen: Int;
begin
  Seen := 0;
  for Position := Length(Name) - 1 downto 0 do
    if Name[Position] = 46 then
    begin
      Seen := Seen + 1;
      if Seen = Count then
        Exit(Copy(Name, Position + 1, Length(Name) - Position - 1));
    end;
  Result := Name;
end;

function ErrorText(Event: TLogEvent): string;
begin
  if not Event.HasError() then
    Exit('');
  if Event.ErrorClass = '' then
    Result := Event.ErrorMessage
  else if Event.ErrorMessage = '' then
    Result := Event.ErrorClass
  else
    Result := Event.ErrorClass + ': ' + Event.ErrorMessage;
end;

function TPatternLayout.PieceText(Index: Int; Event: TLogEvent): string;
var
  Argument: string;
  Used: TTimeZoneOffset;
  Entry: Int;
begin
  Argument := FTexts[Index];
  case FKinds[Index] of
    PieceLiteral: Result := Argument;
    PieceDate:
      begin
        if LocalTime then
          Used := SystemOffset()
        else
          Used := Offset;
        Result := LogFormatMoment(Argument, Event.Moment, Used);
      end;
    PieceLevel: Result := LogLevelName(Event.Level);
    PieceLogger:
      if Argument = '' then
        Result := Event.LoggerName
      else
        Result := LastPieces(Event.LoggerName, StrToIntDef(Argument, 1));
    PieceMessage: Result := Clean(Event.Message);
    PieceContext:
      if Argument <> '' then
        Result := Clean(Event.ContextValue(Argument))
      else
      begin
        Result := '';
        if Event.ContextKeys <> nil then
          for Entry := 0 to Event.ContextKeys.Count - 1 do
          begin
            if Entry > 0 then
              Result := Result + ', ';
            Result := Result + Clean(Event.ContextKeys[Entry]) + '=' + Clean(Event.ContextValues[Entry]);
          end;
      end;
    PieceError: Result := Clean(ErrorText(Event));
  else
    Result := #10;
  end;
end;

function TPatternLayout.Format(Event: TLogEvent): string;
var
  Builder: TStringBuilder;
  Index, MinWidth, MaxWidth: Int;
  Text, Tail: string;
begin
  Builder := TStringBuilder.Create();
  for Index := 0 to FKinds.Count - 1 do
  begin
    Text := PieceText(Index, Event);
    MinWidth := FMinWidths[Index];
    MaxWidth := FMaxWidths[Index];
    { as in log4j, what is too long loses its beginning }
    if (MaxWidth > 0) and (Length(Text) > MaxWidth) then
      Text := Copy(Text, Length(Text) - MaxWidth, MaxWidth);
    if Length(Text) < MinWidth then
    begin
      if FLeftAligned[Index] then
        Text := Text + DupeString(' ', MinWidth - Length(Text))
      else
        Text := DupeString(' ', MinWidth - Length(Text)) + Text;
    end;
    Builder.Append(Text);
  end;
  Result := Builder.ToString();
  if Event.HasError() and not FHasError then
  begin
    Tail := ' ' + Clean(ErrorText(Event));
    if (Length(Result) > 0) and (Result[Length(Result) - 1] = 10) then
      Result := Copy(Result, 0, Length(Result) - 1) + Tail + #10
    else
      Result := Result + Tail;
  end;
end;

end.
