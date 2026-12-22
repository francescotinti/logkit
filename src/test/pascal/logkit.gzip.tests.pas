(* The files put aside, compressed. *)
unit logkit.gzip.tests;

interface

uses
  blaise.testing, SysUtils, StrUtils, Classes, Streams, Generics.Collections, DateUtils, IO.Files, Compression.Gzip,
  logkit.event, logkit.layout, logkit.appender, logkit.gzip;

type
  TLogkitGzipTests = class(TTestCase)
  private
    FFolder: string;
    function NewEvent(const Message: string; SecondsLater: Int64): TLogEvent;
    function Exists(const Name: string): Boolean;
    function Content(const Name: string): string;
    function Unzipped(const Name: string): string;
    procedure Save(const Name, Text: string);
    function Names(const Folder: string): string;
    function Numbered(const Pattern: string): TRollingFileAppender;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure TestAFileCompressed;
    procedure TestFilesPutAsideAreCompressed;
    procedure TestTheNumberAtTheEnd;
    procedure TestTheOldestStillGo;
    procedure TestWhatAStoppedProgramLeft;
  end;

implementation

procedure TLogkitGzipTests.SetUp;
begin
  FFolder := ExcludeTrailingPathDelimiter(GetTempDir()) + '/logkit-gzip-' + IntToStr(GetProcessID());
  ForceDirectories(FFolder + '/arch');
end;

procedure TLogkitGzipTests.TearDown;
begin
  DeleteTree(FFolder);
end;

{ 2026-12-22 11:05:09.102 UTC, and later }
function TLogkitGzipTests.NewEvent(const Message: string; SecondsLater: Int64): TLogEvent;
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

function TLogkitGzipTests.Exists(const Name: string): Boolean;
begin
  Result := GetFileKind(FFolder + '/' + Name) = fkFile;
end;

function TLogkitGzipTests.Content(const Name: string): string;
begin
  if Exists(Name) then
    Result := ReplaceAll(ReadFile(FFolder + '/' + Name), #10, '|')
  else
    Result := '(missing)';
end;

function TLogkitGzipTests.Unzipped(const Name: string): string;
begin
  if Exists(Name) then
    Result := ReplaceAll(GzipDecompress(ReadFile(FFolder + '/' + Name)), #10, '|')
  else
    Result := '(missing)';
end;

procedure TLogkitGzipTests.Save(const Name, Text: string);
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

{ The names of the files of a folder, in order, with a space after each. }
function TLogkitGzipTests.Names(const Folder: string): string;
var
  Entries: TList<TDirEntry>;
  Sorted: TList<String>;
  Index, Position: Int;
  Name: string;
begin
  Entries := ListDirectory(FFolder + '/' + Folder);
  Sorted := TList<String>.Create();
  for Index := 0 to Entries.Count - 1 do
  begin
    Name := Entries[Index].Name;
    Position := Sorted.Count;
    Sorted.Add(Name);
    while (Position > 0) and (Sorted[Position - 1] > Name) do
    begin
      Sorted[Position] := Sorted[Position - 1];
      Position := Position - 1;
    end;
    Sorted[Position] := Name;
  end;
  Result := '';
  for Index := 0 to Sorted.Count - 1 do
    Result := Result + Sorted[Index] + ' ';
end;

{ Every line makes the file too large: each Append after the first puts a file aside. }
function TLogkitGzipTests.Numbered(const Pattern: string): TRollingFileAppender;
begin
  Result := TRollingFileAppender.Create('zipped', FFolder + '/app.log', TPatternLayout.Create('%m%n'));
  Result.UsePattern(FFolder + '/' + Pattern);
  Result.MaxBytes := 1;
  Result.LocalTime := False;
  Result.Offset := MakeOffset(0, 0);
end;

procedure TLogkitGzipTests.TestAFileCompressed;
var
  Builder: TStringBuilder;
  Index: Int;
  Text, Zipped: string;
  Refused: Boolean;
begin
  { larger than two pieces: three members in the file }
  Builder := TStringBuilder.Create();
  Index := 0;
  while Builder.Length < 2 * LogGzipPiece + 5000 do
  begin
    Builder.Append('2026-12-22 11:05:09,102 INFO  shop.orders - order ' + IntToStr(Index * 7919 mod 100003) + ' received, line ' + IntToStr(Index) + #10);
    Index := Index + 1;
  end;
  Text := Builder.ToString();
  Save('big.log', Text);
  SetModifiedMillis(FFolder + '/big.log', Int64(1797937509) * 1000);
  LogGzipFile(FFolder + '/big.log', FFolder + '/big.log.gz');
  Zipped := ReadFile(FFolder + '/big.log.gz');
  AssertTrue(IsGzip(Zipped));
  AssertTrue(Length(Zipped) * 4 < Length(Text));
  AssertTrue(GzipDecompress(Zipped) = Text);
  { the source is left alone, nothing else is left, and the time of the file is kept }
  AssertEquals(Length(Text), Int(FileSize(FFolder + '/big.log')));
  AssertFalse(Exists('big.log.gz.tmp'));
  AssertTrue(GetModifiedMillis(FFolder + '/big.log.gz') div 1000 = Int64(1797937509));
  { exactly one piece, and nothing at all }
  Save('piece.log', Copy(Text, 0, LogGzipPiece));
  LogGzipFile(FFolder + '/piece.log', FFolder + '/piece.log.gz');
  AssertTrue(GzipDecompress(ReadFile(FFolder + '/piece.log.gz')) = Copy(Text, 0, LogGzipPiece));
  Save('empty.log', '');
  LogGzipFile(FFolder + '/empty.log', FFolder + '/empty.log.gz');
  AssertTrue(IsGzip(ReadFile(FFolder + '/empty.log.gz')));
  AssertEquals('', GzipDecompress(ReadFile(FFolder + '/empty.log.gz')));
  { bytes of every value }
  Builder := TStringBuilder.Create();
  for Index := 0 to 70000 do
    Builder.AppendByte((Index * 131 + Index div 256) mod 256);
  Save('bytes.bin', Builder.ToString());
  LogGzipFile(FFolder + '/bytes.bin', FFolder + '/bytes.bin.gz');
  AssertTrue(GzipDecompress(ReadFile(FFolder + '/bytes.bin.gz')) = Builder.ToString());
  Refused := False;
  try
    LogGzipFile(FFolder + '/missing.log', FFolder + '/missing.log.gz');
  except
    on Problem: Exception do
      Refused := True;
  end;
  AssertTrue(Refused);
  AssertFalse(Exists('missing.log.gz'));
end;

procedure TLogkitGzipTests.TestFilesPutAsideAreCompressed;
var
  Appender: TRollingFileAppender;
  Round: Int;
begin
  Appender := Numbered('arch/app.%i.log.gz');
  AssertTrue(Appender.Compressed);
  AssertEquals(FFolder + '/arch/app.%i.log.gz', Appender.FilePattern);
  for Round := 0 to 3 do
    Appender.Append(NewEvent('n' + IntToStr(Round), 0));
  Appender.WaitForCompression();
  AssertEquals(3, Appender.Rolls);
  AssertEquals(3, Appender.CompressedFiles());
  AssertEquals(0, Appender.CompressFailures());
  AssertEquals('app.1.log.gz app.2.log.gz app.3.log.gz ', Names('arch'));
  AssertEquals('n0|', Unzipped('arch/app.1.log.gz'));
  AssertEquals('n1|', Unzipped('arch/app.2.log.gz'));
  AssertEquals('n2|', Unzipped('arch/app.3.log.gz'));
  AssertEquals('n3|', Content('app.log'));
  Appender.Close();
  { another program, later: the numbers go on from the compressed files }
  Appender := Numbered('arch/app.%i.log.gz');
  Appender.Append(NewEvent('n4', 0));
  Appender.Append(NewEvent('n5', 0));
  Appender.WaitForCompression();
  AssertEquals('app.1.log.gz app.2.log.gz app.3.log.gz app.4.log.gz app.5.log.gz ', Names('arch'));
  AssertEquals('n3|', Unzipped('arch/app.4.log.gz'));
  AssertEquals('n4|', Unzipped('arch/app.5.log.gz'));
  { without waiting, many in a row: none is lost, each is whole }
  for Round := 6 to 30 do
    Appender.Append(NewEvent('n' + IntToStr(Round), 0));
  Appender.WaitForCompression();
  AssertEquals(0, Appender.CompressFailures());
  for Round := 6 to 29 do
    AssertEquals('n' + IntToStr(Round) + '|', Unzipped('arch/app.' + IntToStr(Round + 1) + '.log.gz'));
  AssertEquals('n30|', Content('app.log'));
  Appender.Close();
  { a pattern without .gz compresses nothing; the other endings are refused }
  Appender := Numbered('plain/app.%i.log');
  AssertFalse(Appender.Compressed);
  Appender.Append(NewEvent('p0', 0));
  Appender.Append(NewEvent('p1', 0));
  Appender.WaitForCompression();
  { app.log still held the last line of before: two files put aside }
  AssertEquals('app.1.log app.2.log ', Names('plain'));
  Appender.Close();
end;

procedure TLogkitGzipTests.TestTheNumberAtTheEnd;
var
  Appender: TRollingFileAppender;
  Day: Int64;
begin
  Day := 24 * 3600;
  Appender := TRollingFileAppender.Create('dated', FFolder + '/day.log', TPatternLayout.Create('%m%n'));
  Appender.UsePattern(FFolder + '/arch/day.%d{yyyy-MM-dd}.log.GZ');
  Appender.Daily := True;
  Appender.MaxBytes := 1;
  Appender.LocalTime := False;
  Appender.Offset := MakeOffset(0, 0);
  Appender.Append(NewEvent('a', 0));
  Appender.Append(NewEvent('b', 10));
  Appender.WaitForCompression();
  Appender.Append(NewEvent('c', 20));
  Appender.WaitForCompression();
  Appender.Append(NewEvent('d', Day));
  { not waited for: the name of the third of the day is taken while the second is still plain }
  Appender.Append(NewEvent('e', Day + 10));
  Appender.WaitForCompression();
  AssertEquals('day.2026-12-22.log.2.gz day.2026-12-22.log.3.gz day.2026-12-22.log.gz day.2026-12-23.log.gz ', Names('arch'));
  AssertEquals('a|', Unzipped('arch/day.2026-12-22.log.gz'));
  AssertEquals('b|', Unzipped('arch/day.2026-12-22.log.2.gz'));
  AssertEquals('c|', Unzipped('arch/day.2026-12-22.log.3.gz'));
  AssertEquals('d|', Unzipped('arch/day.2026-12-23.log.gz'));
  AssertEquals('e|', Content('day.log'));
  Appender.Close();
end;

procedure TLogkitGzipTests.TestTheOldestStillGo;
var
  Appender: TRollingFileAppender;
  Round: Int;
begin
  Save('arch/notes.gz', 'mine');
  Save('arch/app.x.log.gz', 'mine');
  Save('arch/app.3.log.gz.bak', 'mine');
  Appender := Numbered('arch/app.%i.log.gz');
  Appender.MaxFiles := 2;
  for Round := 0 to 5 do
  begin
    Appender.Append(NewEvent('n' + IntToStr(Round), 0));
    Appender.WaitForCompression();
  end;
  AssertEquals('app.3.log.gz.bak app.4.log.gz app.5.log.gz app.x.log.gz notes.gz ', Names('arch'));
  AssertEquals('n3|', Unzipped('arch/app.4.log.gz'));
  AssertEquals('n4|', Unzipped('arch/app.5.log.gz'));
  AssertEquals('mine', Content('arch/notes.gz'));
  AssertEquals('mine', Content('arch/app.x.log.gz'));
  AssertEquals('mine', Content('arch/app.3.log.gz.bak'));
  Appender.Close();
end;

procedure TLogkitGzipTests.TestWhatAStoppedProgramLeft;
var
  Appender: TRollingFileAppender;
begin
  { a program stopped while it compressed: a file still plain, and half a copy of another }
  Save('arch/app.7.log', 'old' + #10);
  Save('arch/app.8.log.gz.tmp', 'half');
  Save('arch/app.old.log', 'mine');
  Appender := Numbered('arch/app.%i.log.gz');
  Appender.Append(NewEvent('x', 0));
  Appender.Append(NewEvent('y', 0));
  Appender.WaitForCompression();
  AssertEquals('app.7.log.gz app.8.log.gz app.old.log ', Names('arch'));
  AssertEquals('old|', Unzipped('arch/app.7.log.gz'));
  AssertEquals('x|', Unzipped('arch/app.8.log.gz'));
  AssertEquals('mine', Content('arch/app.old.log'));
  AssertEquals(2, Appender.CompressedFiles());
  Appender.Close();
end;

initialization
  RegisterTest(TLogkitGzipTests);

end.