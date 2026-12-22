(* A layout that writes each event as one line of JSON, for the programs that collect logs:

     {"time":"2026-12-22T11:05:09.102Z","level":"INFO","logger":"shop.orders","message":"paid",
      "error":{"class":"EDbError","message":"database is locked"},"context":{"request":"7f3a"}}

   (on one line). The moment is in universal time. "error" and "context" are there only when the
   event has them. Fixed adds members that every line carries (the name of the program, of the
   machine). Text is taken as UTF-8; control characters are escaped, so a line is always one line. *)
unit logkit.json;

interface

uses
  SysUtils, StrUtils, Generics.Collections, DateUtils, logkit.event, logkit.layout;

type
  TJsonLayout = class(TLogLayout)
  private
    FFixedKeys, FFixedValues: TList<String>;
  public
    constructor Create;
    { A member added to every line, after "logger". }
    procedure Fixed(const Key, Value: string);
    function Format(Event: TLogEvent): string; override;
  end;

{ A text as a JSON string, with its quotes. }
function LogJsonString(const Text: string): string;

implementation

const
  HexDigits = '0123456789abcdef';

function LogJsonString(const Text: string): string;
var
  Builder: TStringBuilder;
  Position, Code: Int;
begin
  Builder := TStringBuilder.Create();
  Builder.AppendByte(34);
  for Position := 0 to Length(Text) - 1 do
  begin
    Code := Text[Position];
    if Code = 34 then
      Builder.Append('\"')
    else if Code = 92 then
      Builder.Append('\\')
    else if Code = 10 then
      Builder.Append('\n')
    else if Code = 13 then
      Builder.Append('\r')
    else if Code = 9 then
      Builder.Append('\t')
    else if (Code < 32) or (Code = 127) then
    begin
      Builder.Append('\u00');
      Builder.AppendByte(HexDigits[Code div 16]);
      Builder.AppendByte(HexDigits[Code mod 16]);
    end
    else
      Builder.AppendByte(Code);
  end;
  Builder.AppendByte(34);
  Result := Builder.ToString();
end;

constructor TJsonLayout.Create;
begin
  inherited Create();
  FFixedKeys := TList<String>.Create();
  FFixedValues := TList<String>.Create();
end;

procedure TJsonLayout.Fixed(const Key, Value: string);
begin
  FFixedKeys.Add(Key);
  FFixedValues.Add(Value);
end;

function TJsonLayout.Format(Event: TLogEvent): string;
var
  Builder: TStringBuilder;
  Universal: TTimeZoneOffset;
  Index: Int;
begin
  Universal.TotalSeconds := 0;
  Builder := TStringBuilder.Create();
  Builder.Append('{"time":"' + LogFormatMoment('yyyy-MM-ddTHH:mm:ss.SSS', Event.Moment, Universal) + 'Z"');
  Builder.Append(',"level":"' + LogLevelName(Event.Level) + '"');
  Builder.Append(',"logger":' + LogJsonString(Event.LoggerName));
  for Index := 0 to FFixedKeys.Count - 1 do
    Builder.Append(',' + LogJsonString(FFixedKeys[Index]) + ':' + LogJsonString(FFixedValues[Index]));
  Builder.Append(',"message":' + LogJsonString(Event.Message));
  if Event.HasError() then
    Builder.Append(',"error":{"class":' + LogJsonString(Event.ErrorClass) + ',"message":' + LogJsonString(Event.ErrorMessage) + '}');
  if (Event.ContextKeys <> nil) and (Event.ContextKeys.Count > 0) then
  begin
    Builder.Append(',"context":{');
    for Index := 0 to Event.ContextKeys.Count - 1 do
    begin
      if Index > 0 then
        Builder.AppendByte(44);
      Builder.Append(LogJsonString(Event.ContextKeys[Index]) + ':' + LogJsonString(Event.ContextValues[Index]));
    end;
    Builder.AppendByte(125);
  end;
  Builder.AppendByte(125);
  Builder.AppendByte(10);
  Result := Builder.ToString();
end;

end.
