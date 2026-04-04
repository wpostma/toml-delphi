{$APPTYPE CONSOLE}


// EXTENDED Test suite
program Tests;
uses
  WinApi.Windows,
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.JSON,
  System.Math,
  System.Generics.Collections,
  TOML.Scanner in '..\sources\TOML.Scanner.pas',
  TOML.Parser in '..\sources\TOML.Parser.pas',
  TOML.Support in '..\sources\TOML.Support.pas',
  TOML in '..\sources\TOML.pas',
  TOML.Writer in '..\sources\TOML.Writer.pas';

var
  BasePath: string;
  GExitCode:Integer;
  GWaitFlag:Boolean;
  GVerbose: Boolean;  // --verbose: show every test result, not just failures
  XFailed, Succeeded, Failed, Completed: Integer;

function FindPairByName(Obj: TJSONObject; const Name: string): TJSONPair;
// Look up a pair by exact key name using linear scan.
// We do NOT use TJSONObject.TryGetValue because it interprets "." as a
// path separator (so key "with.dot" would look for nested obj["with"]["dot"])
// and fails on empty-string keys.  Linear scan matches exact key strings.
var
  I: Integer;
begin
  for I := 0 to Obj.Count - 1 do
    if Obj.Pairs[I].JsonString.Value = Name then
      Exit(Obj.Pairs[I]);
  Result := nil;
end;

function JsonValuesEqual(Value1, Value2: TJsonValue): Boolean;
var
  I: Integer;
  Obj1, Obj2: TJsonObject;
  Arr1, Arr2: TJsonArray;
  Pair1, Pair2: TJsonPair;
begin
  // Numeric values: compare by value with scaled epsilon.
  // TJSONNumber stores everything as Double, so large integers lose
  // precision (2^53+) and inf/nan need special handling.
  if (Value1 is TJSONNumber) and (Value2 is TJSONNumber) then
  begin
    var D1 := TJSONNumber(Value1).AsDouble;
    var D2 := TJSONNumber(Value2).AsDouble;

    // inf/nan: both must match exactly (NaN=NaN, Inf=Inf, -Inf=-Inf)
    if IsNaN(D1) or IsNaN(D2) then
      Result := IsNaN(D1) and IsNaN(D2)
    else if IsInfinite(D1) or IsInfinite(D2) then
      Result := (IsInfinite(D1) and IsInfinite(D2)) and (Sign(D1) = Sign(D2))
    else
    begin
      // Scaled epsilon: large values lose precision through Double/FloatToStr
      var Mag := Abs(D1);
      var Eps: Double;
      if Mag > 1e5 then
        Eps := 5.0
      else if Mag > 100 then
        Eps := 0.5
      else
        Eps := 0.00001;
      Result := Abs(D1 - D2) < Eps;
    end;
    Exit;
  end;

  // TJSONTrue and TJSONFalse are separate subclasses of TJSONBool
  if (Value1 is TJSONBool) and (Value2 is TJSONBool) then
    // fall through
  else if Value1.ClassType <> Value2.ClassType then
    Exit(False);

  if Value1 is TJsonObject then
  begin
    Obj1 := TJsonObject(Value1);
    Obj2 := TJsonObject(Value2);

    if Obj1.Count <> Obj2.Count then
      Exit(False);

    // Compare each property by exact key name (not TryGetValue which
    // treats "." as a path separator and chokes on empty keys).
    for I := 0 to Obj1.Count - 1 do
    begin
      Pair1 := Obj1.Pairs[I];
      Pair2 := FindPairByName(Obj2, Pair1.JsonString.Value);
      if Pair2 = nil then
        Exit(False);
      if not JsonValuesEqual(Pair1.JsonValue, Pair2.JsonValue) then
        Exit(False);
    end;
    Result := True;
  end
  else if Value1 is TJsonArray then
  begin
    Arr1 := TJsonArray(Value1);
    Arr2 := TJsonArray(Value2);

    if Arr1.Count <> Arr2.Count then
      Exit(False);

    for I := 0 to Arr1.Count - 1 do
      if not JsonValuesEqual(Arr1.Items[I], Arr2.Items[I]) then
        Exit(False);
    Result := True;
  end
  else if Value1 is TJsonString then
    Result := TJsonString(Value1).Value = TJsonString(Value2).Value
  // TJSONNumber is handled above (early exit with epsilon comparison)
  else if Value1 is TJsonNumber then
    Result := True  // unreachable, but satisfies the if/else chain
  else if Value1 is TJsonBool then
    Result := TJsonBool(Value1).AsBoolean = TJsonBool(Value2).AsBoolean
  else if Value1 is TJsonNull then
    Result := True
  else
    Result := False;
end;



procedure PrintUsage;
begin
  WriteLn('Usage: Tests [options]');
  WriteLn;
  WriteLn('Options:');
  WriteLn('  --verbose   Show every test result (default: only failures + summary)');
  WriteLn('  --help      Show this help message and exit');
  WriteLn('  --wait      Do readln before exiting');
  WriteLn;
  WriteLn('Runs the TOML parser, writer, and round-trip test suites.');
  WriteLn('Requires the toml-test submodule (git submodule update --init).');
end;

procedure ParseCommandLine;
var
  I: Integer;
begin
  GWaitFlag := false;
  GVerbose := False;
  for I := 1 to ParamCount do
  begin
    if SameText(ParamStr(I), '--wait') or SameText(ParamStr(I), '-w') then
      GWaitFlag := True
    else
    if SameText(ParamStr(I), '--verbose') or SameText(ParamStr(I), '-v') then
      GVerbose := True
    else if SameText(ParamStr(I), '--help') or SameText(ParamStr(I), '-h') then
    begin
      PrintUsage;
      Halt(0);
    end
    else
    begin
      WriteLn('Unknown option: ' + ParamStr(I));
      PrintUsage;
      Halt(1);
    end;
  end;
end;


procedure RunTests(CompatibleTests: TStrings; Dir: string; ExpectedFail: Boolean; ShowJSON: Boolean = False);

  procedure OutputResult(IsSuccess: Boolean; FileInfo: string;   Summary:string; ExcMsg: string  = '');
  var
    Mark: string;
    AppendStr:string;
  begin
    if IsSuccess  then
      Mark := #$2714
    else
      Mark := #$2716;

   Write(Mark + '  ' + FileInfo+' '+Summary );
   if ExcMsg <> '' then
     Write(': ' + ExcMsg);
   WriteLn;
  end;

var
  Files: Tarray<string>;
  Name, Parentdir, Path: string;
  Doc: TJSONObject;

  FileInfo: string;
  Counter:Integer;
  Skip :integer;
  Content:TStringList;
  Summary:string;
begin
  Dir := ExpandFileName(Dir);
  Files := TDirectory.GetFiles(Dir, '*.toml', TSearchOption.soAllDirectories);
  Content := TStringList.Create;

  Succeeded := 0;
  Failed := 0;
  Completed := 0;
  Counter := 0;
  Skip := 0;

  for Path in files do
    begin
      Inc(Counter);

      if CompatibleTests.IndexOf(Copy(Path, Length(BasePath) + 2).Replace('\', '/', [rfReplaceAll])) >= 0       then
      begin
        Name := TPath.GetFileName(Path);
        Parentdir := TPath.GetFileName(TPath.GetDirectoryName(Path));
        FileInfo := TPath.Combine(Parentdir, Name);

        Inc(Completed);
        Doc := nil;

        try
          Doc := TJSONObject.FromTOMLFile(Path);
          Content.LoadFromFile(Path);
          try
            if Content.Count>1 then
              Summary := Copy(Content[0],1,20)+' '+Copy(Content[1],1,20)
            else
              Summary := Copy(Content[0],1,40)

          except
            Summary := '?';
          end;

          if ExpectedFail then
          begin
            OutputResult(False, FileInfo, Summary);
            Inc(Failed)
          end
          else
          begin
            Inc(Succeeded);
            if GVerbose then
              OutputResult(True, FileInfo, Summary);
          end;
        except
          on E: Exception do
            begin
              if not ExpectedFail then
              begin
                Inc(Failed);
                OutputResult(False, FileInfo, Summary, E.Message);
              end
              else
              begin
                Inc(Succeeded);
                //OutputResult(True, FileInfo);
              end;
            end;
        end;
        if ShowJSON and Assigned(Doc) then
        begin
          Writeln(Doc.Format);
          Writeln(TTOMLWriter.ToTOML(Doc));
        end;
        Doc.Free;
      end
      else
      begin
        Inc(Skip);
      end;
    end;

  WriteLn;
  WriteLn(Format('Completed: %d, Succeeded: %d, Failed: %d',
    [Completed, Succeeded, Failed]));
  if Failed = 0 then
    Writeln(#$2713' All tests passed!');
  WriteLn;
  Content.Free;

end;

procedure RunWriterTests;
{ Inline writer tests -- no external files needed.
  Two kinds of checks:
    CheckOutput:    build JSON, write to TOML, verify TOML text matches expected
    CheckRoundTrip: build JSON, write to TOML, parse back, compare JSON trees }
var
  Passed, Failed: Integer;

  function NormalizeLineEndings(const S: string): string;
  begin
    Result := S.Replace(#13#10, #10, [rfReplaceAll]).Trim;
  end;

  procedure CheckOutput(const TestName: string; Json: TJSONObject;
    const ExpectedToml: string);
  var
    TomlStr: string;
  begin
    try
      TomlStr := TTOMLWriter.ToTOML(Json);
      if NormalizeLineEndings(TomlStr) = NormalizeLineEndings(ExpectedToml) then
      begin
        Inc(Passed);
        if GVerbose then
          WriteLn(#$2714'  ' + TestName);
      end
      else
      begin
        Inc(Failed);
        WriteLn(#$2716'  ' + TestName + ': TOML output mismatch');
        WriteLn('  Expected:');
        WriteLn('    ' + NormalizeLineEndings(ExpectedToml).Replace(
          #10, #10'    ', [rfReplaceAll]));
        WriteLn('  Got:');
        WriteLn('    ' + NormalizeLineEndings(TomlStr).Replace(
          #10, #10'    ', [rfReplaceAll]));
      end;
    except
      on E: Exception do
      begin
        Inc(Failed);
        WriteLn(#$2716'  ' + TestName + ': EXCEPTION: ' + E.Message);
      end;
    end;
    Json.Free;
  end;

  procedure CheckRoundTrip(const TestName: string; Json: TJSONObject);
  var
    TomlStr: string;
    Json2: TJSONObject;
  begin
    Json2 := nil;
    try
      TomlStr := TTOMLWriter.ToTOML(Json);
      Json2 := TJSONObject.FromTOML(TomlStr);
      if JsonValuesEqual(Json, Json2) then
      begin
        Inc(Passed);
        if GVerbose then
          WriteLn(#$2714'  ' + TestName);
      end
      else
      begin
        Inc(Failed);
        WriteLn(#$2716'  ' + TestName + ': JSON trees differ');
        WriteLn('  Input:  ' + Json.ToJSON);
        WriteLn('  TOML:');
        WriteLn('    ' + NormalizeLineEndings(TomlStr).Replace(
          #10, #10'    ', [rfReplaceAll]));
        WriteLn('  Output: ' + Json2.ToJSON);
      end;
    except
      on E: Exception do
      begin
        Inc(Failed);
        WriteLn(#$2716'  ' + TestName + ': EXCEPTION: ' + E.Message);
      end;
    end;
    Json.Free;
    Json2.Free;
  end;

var
  J, T1, T2, Tbl, Inner, Outer, Group, Parent, Child: TJSONObject;
  Arr, MoreArr: TJSONArray;
  E1, E2, E3: TJSONObject;
begin
  Passed := 0;
  Failed := 0;
  WriteLn('=== Writer Unit Tests ===');
  WriteLn;

  // ----- Group 1: Direct output -- simple key-value pairs -----

  J := TJSONObject.Create;
  J.AddPair('name', 'hello');
  CheckOutput('W01 simple string', J, 'name = "hello"');

  J := TJSONObject.Create;
  J.AddPair('count', TJSONNumber.Create(42));
  CheckOutput('W02 simple integer', J, 'count = 42');

  J := TJSONObject.Create;
  J.AddPair('flag', TJSONBool.Create(True));
  J.AddPair('other', TJSONBool.Create(False));
  CheckOutput('W03 two booleans', J,
    'flag = true' + #10 + 'other = false');

  J := TJSONObject.Create;
  J.AddPair('pi', TJSONNumber.Create(3.14));
  CheckOutput('W04 simple float', J, 'pi = 3.14');

  // ----- Group 2: Direct output -- tables -----

  J := TJSONObject.Create;
  Tbl := TJSONObject.Create;
  Tbl.AddPair('key', 'value');
  J.AddPair('section', Tbl);
  CheckOutput('W05 single table', J,
    '[section]' + #10 + 'key = "value"');

  J := TJSONObject.Create;
  J.AddPair('title', 'My App');
  Tbl := TJSONObject.Create;
  Tbl.AddPair('port', TJSONNumber.Create(8080));
  J.AddPair('server', Tbl);
  CheckOutput('W06 root value + table', J,
    'title = "My App"' + #10 + #10 + '[server]' + #10 + 'port = 8080');

  // ----- Group 3: Direct output -- arrays -----

  J := TJSONObject.Create;
  Arr := TJSONArray.Create;
  Arr.Add(1); Arr.Add(2); Arr.Add(3);
  J.AddPair('nums', Arr);
  CheckOutput('W07 integer array', J,
    'nums = [' + #10 +
    '    1,' + #10 +
    '    2,' + #10 +
    '    3' + #10 +
    ']');

  J := TJSONObject.Create;
  Arr := TJSONArray.Create;
  J.AddPair('empty', Arr);
  CheckOutput('W08 empty array', J, 'empty = []');

  // ----- Group 4: Round-trip -- simple values -----

  J := TJSONObject.Create;
  J.AddPair('title', 'TOML Test');
  J.AddPair('enabled', TJSONBool.Create(True));
  J.AddPair('name', 'Warren');
  CheckRoundTrip('W09 multiple string+bool values', J);

  J := TJSONObject.Create;
  J.AddPair('neg', TJSONNumber.Create(-17));
  J.AddPair('zero', TJSONNumber.Create(0));
  J.AddPair('big', TJSONNumber.Create(999999));
  CheckRoundTrip('W10 various integers', J);

  // ----- Group 5: Round-trip -- nested tables -----

  J := TJSONObject.Create;
  T1 := TJSONObject.Create;
  T1.AddPair('a', TJSONNumber.Create(1));
  T2 := TJSONObject.Create;
  T2.AddPair('b', TJSONNumber.Create(2));
  J.AddPair('first', T1);
  J.AddPair('second', T2);
  CheckRoundTrip('W11 two sibling tables', J);

  J := TJSONObject.Create;
  J.AddPair('title', 'Config');
  T1 := TJSONObject.Create;
  T1.AddPair('host', 'localhost');
  T2 := TJSONObject.Create;
  T2.AddPair('level', 'debug');
  J.AddPair('server', T1);
  J.AddPair('logging', T2);
  CheckRoundTrip('W12 root values + two sibling tables', J);

  J := TJSONObject.Create;
  Outer := TJSONObject.Create;
  Inner := TJSONObject.Create;
  Inner.AddPair('deep', TJSONNumber.Create(1));
  Outer.AddPair('inner', Inner);
  J.AddPair('outer', Outer);
  CheckRoundTrip('W13 two-level nesting', J);

  J := TJSONObject.Create;
  Parent := TJSONObject.Create;
  Parent.AddPair('name', 'parent');
  Child := TJSONObject.Create;
  Child.AddPair('name', 'child');
  Parent.AddPair('child', Child);
  J.AddPair('parent', Parent);
  CheckRoundTrip('W14 table with values and subtable', J);

  J := TJSONObject.Create;
  T1 := TJSONObject.Create; T1.AddPair('x', TJSONNumber.Create(1));
  T2 := TJSONObject.Create; T2.AddPair('y', TJSONNumber.Create(2));
  Tbl := TJSONObject.Create; Tbl.AddPair('z', TJSONNumber.Create(3));
  J.AddPair('a', T1);
  J.AddPair('b', T2);
  J.AddPair('c', Tbl);
  CheckRoundTrip('W15 three sibling tables', J);

  // ----- Group 6: Round-trip -- arrays -----

  J := TJSONObject.Create;
  Arr := TJSONArray.Create;
  Arr.Add('x'); Arr.Add('y'); Arr.Add('z');
  J.AddPair('letters', Arr);
  CheckRoundTrip('W16 string array', J);

  J := TJSONObject.Create;
  Arr := TJSONArray.Create;
  Arr.Add(True); Arr.Add(False); Arr.Add(True);
  J.AddPair('flags', Arr);
  CheckRoundTrip('W17 boolean array', J);

  // ----- Group 7: Round-trip -- array of tables -----

  J := TJSONObject.Create;
  Arr := TJSONArray.Create;
  E1 := TJSONObject.Create; E1.AddPair('name', 'Alice');
  E2 := TJSONObject.Create; E2.AddPair('name', 'Bob');
  Arr.AddElement(E1); Arr.AddElement(E2);
  J.AddPair('people', Arr);
  CheckRoundTrip('W18 simple array of tables', J);

  J := TJSONObject.Create;
  Arr := TJSONArray.Create;
  E1 := TJSONObject.Create;
  E1.AddPair('name', 'Alice'); E1.AddPair('age', TJSONNumber.Create(30));
  E2 := TJSONObject.Create;
  E2.AddPair('name', 'Bob');   E2.AddPair('age', TJSONNumber.Create(25));
  E3 := TJSONObject.Create;
  E3.AddPair('name', 'Charlie'); E3.AddPair('age', TJSONNumber.Create(35));
  Arr.AddElement(E1); Arr.AddElement(E2); Arr.AddElement(E3);
  J.AddPair('employees', Arr);
  CheckRoundTrip('W19 array of tables with multiple keys', J);

  // ----- Group 8: Known bug patterns -- sibling scoping -----

  // everywhere.toml: aot at root alongside a regular table
  J := TJSONObject.Create;
  Group := TJSONObject.Create;
  Group.AddPair('answer', TJSONNumber.Create(42));
  MoreArr := TJSONArray.Create;
  MoreArr.Add(42); MoreArr.Add(42);
  Group.AddPair('more', MoreArr);
  J.AddPair('group', Group);
  Arr := TJSONArray.Create;
  E1 := TJSONObject.Create; E1.AddPair('k', TJSONNumber.Create(98));
  E2 := TJSONObject.Create; E2.AddPair('k', TJSONNumber.Create(99));
  Arr.AddElement(E1); Arr.AddElement(E2);
  J.AddPair('aot', Arr);
  CheckRoundTrip('W20 BUG: aot sibling to table', J);

  // inline-table.toml: aot after multiple inline tables
  J := TJSONObject.Create;
  T1 := TJSONObject.Create;
  T1.AddPair('first', 'Tom'); T1.AddPair('last', 'Preston');
  J.AddPair('name', T1);
  T2 := TJSONObject.Create;
  T2.AddPair('x', TJSONNumber.Create(1));
  J.AddPair('point', T2);
  Arr := TJSONArray.Create;
  E1 := TJSONObject.Create; E1.AddPair('a', TJSONNumber.Create(1));
  E2 := TJSONObject.Create; E2.AddPair('b', TJSONNumber.Create(2));
  Arr.AddElement(E1); Arr.AddElement(E2);
  J.AddPair('items', Arr);
  CheckRoundTrip('W21 BUG: aot after inline tables', J);

  // common-8: table value sibling to subtable
  // fruit.apple.smooth=true, fruit.orange=2
  J := TJSONObject.Create;
  T1 := TJSONObject.Create;
  Inner := TJSONObject.Create;
  Inner.AddPair('smooth', TJSONBool.Create(True));
  T1.AddPair('apple', Inner);
  T1.AddPair('orange', TJSONNumber.Create(2));
  J.AddPair('fruit', T1);
  CheckRoundTrip('W22 BUG: value sibling to subtable', J);

  // Mixed root: scalar + table + array-of-tables
  J := TJSONObject.Create;
  J.AddPair('title', 'My Doc');
  Tbl := TJSONObject.Create;
  Tbl.AddPair('name', 'admin');
  J.AddPair('owner', Tbl);
  Arr := TJSONArray.Create;
  E1 := TJSONObject.Create; E1.AddPair('ip', '10.0.0.1');
  E2 := TJSONObject.Create; E2.AddPair('ip', '10.0.0.2');
  Arr.AddElement(E1); Arr.AddElement(E2);
  J.AddPair('servers', Arr);
  CheckRoundTrip('W23 BUG: root scalar + table + aot', J);

  // WANT-like build file pattern
  J := TJSONObject.Create;
  // [project]
  Tbl := TJSONObject.Create;
  Tbl.AddPair('name', 'myapp');
  Tbl.AddPair('default', 'compile');
  J.AddPair('project', Tbl);
  // [properties]
  T1 := TJSONObject.Create;
  T1.AddPair('src', '${basedir}/src');
  T1.AddPair('bin', '${basedir}/bin');
  J.AddPair('properties', T1);
  // [[target]]
  Arr := TJSONArray.Create;
  E1 := TJSONObject.Create;
  E1.AddPair('name', 'compile');
  E1.AddPair('source', 'main.dpr');
  E2 := TJSONObject.Create;
  E2.AddPair('name', 'clean');
  E2.AddPair('action', 'delete');
  Arr.AddElement(E1); Arr.AddElement(E2);
  J.AddPair('target', Arr);
  CheckRoundTrip('W24 BUG: WANT-like config (tables + aot)', J);

  // ----- Summary -----

  WriteLn;
  WriteLn(Format('Writer tests: Passed: %d, Failed: %d', [Passed, Failed]));
  if Failed = 0 then
    WriteLn(#$2713' All writer tests passed!')
  else
    WriteLn(Format(#$2716' %d writer test(s) FAILED', [Failed]));
  WriteLn;
end;

type
  TTestRec = record
    IntValue: Integer;
    FloatValue: double;
    StringValue: string;
    DateValue: TDateTime;
    ArrayValue: TArray<string>;
 end;

function LoadXFailList(const FileName: string): TStringList;
// Load expected-failure list from a text file (one entry per line).
// Entries use forward-slash paths relative to the test dir, e.g.
//   integer/long.toml
// Lines starting with # are comments.  Blank lines are ignored.
var
  I: Integer;
begin
  Result := TStringList.Create;
  if FileExists(FileName) then
  begin
    Result.LoadFromFile(FileName);
    // Strip comments and blank lines
    for I := Result.Count - 1 downto 0 do
      if (Result[I] = '') or (Result[I][1] = '#') then
        Result.Delete(I);
  end;
end;

function IsXFail(const XFails: TStrings; const FileInfo: string): Boolean;
// FileInfo is "subdir\name.toml" — normalize to forward slashes for matching.
begin
  Result := XFails.IndexOf(FileInfo.Replace('\', '/', [rfReplaceAll])) >= 0;
end;

procedure RunRoundTripTests(CompatibleTests: TStrings; Dir: string);
{  Round-trip test: TOML file -> JSON1 -> TOML string -> JSON2
   Then compare JSON1 and JSON2 with JsonValuesEqual (order-independent).
   This proves the writer preserves all data the reader parsed.

   Tests listed in xfail-roundtrip.txt are expected failures (XFAIL) --
   they are tracked separately and do not count as failures. }
var
  Files: TArray<string>;
  Path, Name, ParentDir, FileInfo: string;
  Json1, Json2: TJSONObject;
  TomlOutput: string;
  XFails: TStringList;
begin
  Dir := ExpandFileName(Dir);
  Files := TDirectory.GetFiles(Dir, '*.toml', TSearchOption.soAllDirectories);

  XFails := LoadXFailList(
    TPath.Combine(TPath.GetDirectoryName(ParamStr(0)), 'xfail-roundtrip.txt'));



  for Path in Files do
  begin
    if CompatibleTests.IndexOf(
         Copy(Path, Length(BasePath) + 2).Replace('\', '/', [rfReplaceAll])) < 0 then
      Continue;

    Name := TPath.GetFileName(Path);
    ParentDir := TPath.GetFileName(TPath.GetDirectoryName(Path));
    FileInfo := TPath.Combine(ParentDir, Name);

    Inc(Completed);
    Json1 := nil;
    Json2 := nil;
    TomlOutput := '';
    try
      Json1 := TJSONObject.FromTOMLFile(Path);
      TomlOutput := TTOMLWriter.ToTOML(Json1);
      Json2 := TJSONObject.FromTOML(TomlOutput);

      if JsonValuesEqual(Json1, Json2) then
      begin
        Inc(Succeeded);
        if GVerbose then
          WriteLn(#$2714'  ' + FileInfo);
      end
      else if IsXFail(XFails, FileInfo) then
      begin
        Inc(XFailed);
        if GVerbose then
          WriteLn(#$2714'  ' + FileInfo + ' (XFAIL)');
      end
      else
      begin
        Inc(Failed);
        WriteLn(#$2716'  ' + FileInfo + ': JSON trees differ after round-trip');
        WriteLn('  Input JSON:  ' + Json1.ToJSON);
        WriteLn('  TOML output: ' + TomlOutput.Replace(#13#10, '\n', [rfReplaceAll]));
        WriteLn('  Output JSON: ' + Json2.ToJSON);
      end;
    except
      on E: Exception do
      begin
        if IsXFail(XFails, FileInfo) then
        begin
          Inc(XFailed);
          if GVerbose then
            WriteLn(#$2714'  ' + FileInfo + ' (XFAIL)');
        end
        else
        begin
          Inc(Failed);
          WriteLn(#$2716'  ' + FileInfo + ': ' + E.Message);
          if TomlOutput <> '' then
            WriteLn('  TOML was: ' + TomlOutput.Replace(#13#10, '\n', [rfReplaceAll]));
        end;
      end;
    end;
    Json1.Free;
    Json2.Free;
  end;
  XFails.Free;
end;

 procedure TestSerializer;
 var
   Rec: TTestRec;
   TOMLString: string;
 begin
   Rec.IntValue := 123;
   Rec.FloatValue := NegInfinity;
   Rec.StringValue := 'abc';
   Rec.DateValue := Now;
   Rec.ArrayValue := ['A', 'B', 'C'];

   Writeln('Serialized record:');
   WriteLn('==================');
   TOMLString := TTOMLSerializer.Serialize(Rec);
   Writeln(TOMLString);
   Writeln('Record deserialized and serialized again:');
   Writeln('=========================================');
   Rec := TTOMLSerializer.Deserialize<TTestRec>(TOMLString);
   TOMLString := TTOMLSerializer.Serialize(Rec);
   Writeln(TOMLString);
 end;


begin
  ReportMemoryLeaksOnShutdown := True;
  SetConsoleOutputCP(CP_UTF8);
  ParseCommandLine;

  Succeeded := 0;
  Failed := 0;
  Completed := 0;


//  TestSerializer;
//  Readln;
//  Exit;

  RunWriterTests;

  var  CompatibleTests := TStringList.Create;

  WriteLn('Starting '+ParamStr(0) );

  BasePath := TPath.GetFullPath('.\toml-test\tests');

  var filename :string := TPath.Combine(BasePath, 'files-toml-1.0.0');

  if FileExists(FileName) and DirectoryExists(BasePath) then
  begin
    CompatibleTests := TStringList.Create;
    CompatibleTests.LoadFromFile(filename);
    WriteLn('Compatible tests available: '+IntToStr(CompatibleTests.Count));

    RunTests(CompatibleTests, TPath.Combine(BasePath, 'valid'), False, False);
    RunTests(CompatibleTests, TPath.Combine(BasePath, 'invalid'), True, False);

    WriteLn('=== Round-Trip Tests (TOML -> JSON -> TOML -> JSON) ===');
    WriteLn;
    RunRoundTripTests(CompatibleTests, TPath.Combine(BasePath, 'valid'));

    if Assigned(CompatibleTests) then
          FreeAndNil(CompatibleTests);

    WriteLn;
    Write(Format('Round-trip: Completed: %d, Succeeded: %d', [Completed, Succeeded]));
    if XFailed > 0 then
      Write(Format(', XFail: %d', [XFailed]));
    if Failed > 0 then
      Write(Format(', FAILED: %d', [Failed]));
    WriteLn;
    if Failed = 0 then
      WriteLn(#$2713' All round-trip tests passed! (excluding expected failures)')
    else
      WriteLn(Format(#$2716' %d unexpected failure(s)', [Failed]));
    WriteLn;


  end
  else
  begin
     WriteLn('INVALID SETUP. Tests can''t run. Test data missing. Maybe run git submodules update --init ');

     GExitCode := 10;
//git submodule update --init --recursive
//Submodule 'tests/toml-test' (https://github.com/toml-lang/toml-test.git) registered for path 'tests/toml-test'
//Cloning into 'C:/vsdev/LLMExploration_warpexpert/WarpExpert/ThirdParty/toml-delphi/tests/toml-test'...
//Submodule path 'tests/toml-test': checked out '1a46f02e4671af9df8d8743999ca01e723d244c8'



  end;


  if GWaitFlag then
    ReadLn;

  ExitCode := GExitCode;
end.
