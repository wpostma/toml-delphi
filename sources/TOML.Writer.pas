{
    Author: PyScripter (https://github.com/pyscripter)
    
    TOML Writer
    This unit implements the TOMLWriter class		
		********************************************************************

    Permission is hereby granted, free of charge, to any person obtaining
    a copy of this software and associated documentation files (the "Software"),
    to deal in the Software without restriction, including without limitation
    the rights to use, copy, modify, merge, publish, distribute, sublicense,
    and/or sell copies of the Software, and to permit persons to whom the
    Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in
    all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
    INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
    PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
    HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
    TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE
    OR OTHER DEALINGS IN THE SOFTWARE.
}

unit TOML.Writer;

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.DateUtils,
  System.JSON,
  System.Math,
  TOML.Support;

const
  MAX_LINE_LENGTH = 100;

type
  TTOMLWriter = class
  public
    class function ToTOML(Json: TJsonObject;
      MultilineStrings: Boolean = False; Indent: Integer = 4): string;
    class procedure WriteToStream(Json: TJsonObject; Stream: TStream;
      MultilineStrings: Boolean = False; Indent: Integer = 4);
    class procedure WriteToFile(Json: TJsonObject; const FName: string;
      MultilineStrings: Boolean = False; Indent: Integer = 4);
  end;

implementation

uses
  System.StrUtils;

type
  TTOMLWriterImpl = class
  private type
    TContext = record
      AllowMultiline: Boolean;
      IndentStr: string;
      InlineTableCache: TDictionary<TJSONObject, string>;
      constructor Create(AllowMultiline: Boolean; Indent: Integer);
    end;

    TTableEntry = record
      Key: string;
      Value: TJSONValue;
      IsArrayOfTables: Boolean;
      constructor Create(AKey: string; AValue: TJSONValue; AIsArrayOfTables: Boolean);
    end;
  private
    FCxt: TContext;
    FMultiLineStrings: Boolean;
    FIndent: Integer;
    // Helper functions
    class procedure GenTableChunks(Table: TJSONObject; const Ctx: TContext; Name: string; InsideAot: Boolean;
      TextWriter: TTextWriter); static;
    class function FormatLiteral(Obj: TJSONValue; const Ctx: TContext; NestLevel: Integer = 0): string; static;
    class function FormatKeyPart(const Part: string): string; static;
    class function FormatString(const S: string; AllowMultiline: Boolean): string; static;
    class function FormatInlineTable(Obj: TJSONObject; const Ctx: TContext): string; static;
    class function FormatInlineArray(Obj: TJSONArray; const Ctx: TContext; NestLevel: Integer): string; static;
    class function FormatDecimal(const Value: Extended): string; static;
    class function IsArrayOfTables(Obj: TJSONValue): Boolean; static;
    class function IsSuitableInlineTable(Obj: TJSONObject; const Ctx: TContext): Boolean; static;
    class function AllCharsInSet(const Str: string; CharSet: TSysCharSet): Boolean; static;
    class function EscapedChar(Chr: Char): string; static;
  public
    // Main serialization functions
    procedure StreamTOML(Obj: TJSONObject; Stream: TStream);
    function ToTOML(Obj: TJSONObject): string;
    constructor Create(MultilineStrings: Boolean = False; Indent: Integer = 4);
    destructor Destroy; override;
  end;

{ TContext }

constructor TTOMLWriterImpl.TContext.Create(AllowMultiline: Boolean; Indent: Integer);
begin
  if Indent < 0 then
    raise Exception.Create('Indent width must be non-negative');
  Self.AllowMultiline := AllowMultiline;
  Self.IndentStr := StringOfChar(' ', Indent);
  Self.InlineTableCache := TDictionary<TJSONObject, string>.Create;
end;


{ TTableEntry }

constructor TTOMLWriterImpl.TTableEntry.Create(AKey: string; AValue: TJSONValue; AIsArrayOfTables: Boolean);
begin
  Key := AKey;
  Value := AValue;
  IsArrayOfTables := AIsArrayOfTables;
end;

{ Helper Functions }

class function TTOMLWriterImpl.IsArrayOfTables(Obj: TJSONValue): Boolean;
var
  Arr: TJSONArray;
  I: Integer;
begin
  Result := False;
  if Obj is TJSONArray then
  begin
    Arr := TJSONArray(Obj);
    if Arr.Count > 0 then
    begin
      Result := True;
      for I := 0 to Arr.Count - 1 do
        if not (Arr.Items[I] is TJSONObject) then
          Exit(False);
    end;
  end;
end;

class function TTOMLWriterImpl.IsSuitableInlineTable(Obj: TJSONObject; const Ctx: TContext): Boolean;
var
  Rendered: string;
begin
  Rendered := Ctx.IndentStr + FormatInlineTable(Obj, Ctx) + ',';
  Result := (Length(Rendered) <= MAX_LINE_LENGTH) and (Pos(#10, Rendered) = 0);
end;

class function TTOMLWriterImpl.FormatKeyPart(const Part: string): string;
begin
  if (Part <> '') and AllCharsInSet(Part, CharSetBareKey) then
    Result := Part
  else
    Result := FormatString(Part, False);
end;

class function TTOMLWriterImpl.FormatString(const S: string; AllowMultiline: Boolean): string;
const
  CharSetEscapedChars = [#8, #10, #12, #13, '"', '\'];
var
  DoMultiline: Boolean;
  ResultBuilder: TStringBuilder;
  Idx, SeqStart: Integer;
  C: Char;
begin
  DoMultiline := AllowMultiline and (Pos(#10, S) > 0);
  ResultBuilder := TStringBuilder.Create;
  try
    if DoMultiline then
      ResultBuilder.Append('"""'#10)
    else
      ResultBuilder.Append('"');

    Idx := 1;
    SeqStart := 1;
    while Idx <= Length(S) do
    begin
      C := S[Idx];
      // Characters that need escaping: illegal control chars, backslash,
      // and double-quote (which would terminate the string prematurely).
      // Without '"' here, a value like  "one"  writes as  ""one""  which
      // the parser reads as empty-string + bare-key + empty-string.
      if CharInSet(C, CharSetIllegalStr + ['\', '"']) then
      begin
        ResultBuilder.Append(Copy(S, SeqStart, Idx - SeqStart));
        if CharInSet(C, CharSetEscapedChars) then
        begin
          if DoMultiline and ((C = #10) or (C = #13)) then
            ResultBuilder.Append(C)
          else
            ResultBuilder.Append(EscapedChar(C));
        end
        else
          ResultBuilder.Append('\u' + IntToHex(Ord(C), 4));
        SeqStart := Idx + 1;
      end;
      Inc(Idx);
    end;
    ResultBuilder.Append(Copy(S, SeqStart, Idx - SeqStart));
    if DoMultiline then
      ResultBuilder.Append('"""')
    else
      ResultBuilder.Append('"');
    Result := ResultBuilder.ToString;
  finally
    ResultBuilder.Free;
  end;
end;

class function TTOMLWriterImpl.FormatDecimal(const Value: Extended): string;
begin
  if IsNaN(Value) then
    Result := 'nan'
  else if IsInfinite(Value) then
    if Value < 0 then
      Result := '-inf'
    else
      Result := 'inf'
  else
    Result := FloatToStr(Value).ToLower;
end;

class function TTOMLWriterImpl.FormatLiteral(Obj: TJSONValue; const Ctx: TContext; NestLevel: Integer): string;
begin
  if Obj is TJSONBool then
    Result := IfThen(TJSONBool(Obj).AsBoolean, 'true', 'false')
  else if Obj is TJSONNumber then
    Result := FormatDecimal(TJSONNumber(Obj).AsDouble)
  else if Obj is TJSONString then
    Result := FormatString(TJSONString(Obj).Value, Ctx.AllowMultiline)
  else if Obj is TJSONArray then
    Result := FormatInlineArray(TJSONArray(Obj), Ctx, NestLevel)
  else if Obj is TJSONObject then
    Result := FormatInlineTable(TJSONObject(Obj), Ctx)
  else
    raise Exception.CreateFmt('Object of type %s is not TOML serializable', [Obj.ClassName]);
end;

class function TTOMLWriterImpl.FormatInlineTable(Obj: TJSONObject; const Ctx: TContext): string;
var
  Pair: TJSONPair;
  Items: TList<string>;
  I: Integer;
begin
  if Ctx.InlineTableCache.ContainsKey(Obj) then
    Exit(Ctx.InlineTableCache[Obj]);

  if Obj.Count = 0 then
    Result := '{}'
  else
  begin
    Items := TList<string>.Create;
    try
      for I := 0 to Obj.Count - 1 do
      begin
        Pair := Obj.Pairs[I];
        Items.Add(FormatKeyPart(Pair.JsonString.Value) + ' = ' + FormatLiteral(Pair.JsonValue, Ctx));
      end;
      Result := '{ ' + String.Join(', ', Items.ToArray) + ' }';
    finally
      Items.Free;
    end;
  end;
  Ctx.InlineTableCache.AddOrSetValue(Obj, Result);
end;

class function TTOMLWriterImpl.FormatInlineArray(Obj: TJSONArray; const Ctx: TContext; NestLevel: Integer): string;
var
  ItemIndent, ClosingBracketIndent: string;
  I: Integer;
  Builder: TStringBuilder;
begin
  if Obj.Count = 0 then
    Exit('[]');

  ItemIndent := StringOfChar(' ', Length(Ctx.IndentStr) * (1 + NestLevel));
  ClosingBracketIndent := StringOfChar(' ', Length(Ctx.IndentStr) * NestLevel);
  Builder := TStringBuilder.Create;
  try
    Builder.Append('[').Append(SLineBreak);
    for I := 0 to Obj.Count - 1 do
    begin
      Builder.Append(ItemIndent).Append(FormatLiteral(Obj.Items[I], Ctx, NestLevel + 1));
      if I < Obj.Count - 1 then
        Builder.Append(',');
      Builder.Append(SLineBreak);
    end;
    Builder.Append(ClosingBracketIndent).Append(']');
    Result := Builder.ToString;
  finally
    Builder.Free;
  end;
end;

class procedure TTOMLWriterImpl.GenTableChunks(Table: TJSONObject;
  const Ctx: TContext; Name: string; InsideAot: Boolean;
  TextWriter: TTextWriter);
// ---------------------------------------------------------------------------
// Emit a TJSONObject as TOML table content.
//
//   Name      -- dotted path for this table ('' = root document)
//   InsideAot -- true when this table is an element of an array-of-tables
//
// TOML scoping rule: once a [header] is emitted, every key=value line that
// follows belongs to that header -- until another header appears.  So we
// MUST write all literal (non-table) pairs BEFORE recursing into subtables
// or array-of-tables.  The old code processed pairs in declaration order,
// which caused subtable contents and later siblings to merge incorrectly.
//
// Example of the bug this two-pass design fixes:
//
//   JSON input:
//     { "fruit": { "apple": { "smooth": true }, "orange": 2 } }
//
//   WRONG (old single-pass -- orange lands under [fruit.apple]):
//     [fruit]
//     [fruit.apple]
//     smooth = true
//     orange = 2          <-- parser reads this as fruit.apple.orange
//
//   CORRECT (two-pass -- literals first, then subtables):
//     [fruit]
//     orange = 2          <-- belongs to [fruit]
//
//     [fruit.apple]
//     smooth = true       <-- belongs to [fruit.apple]
//
// Another bug this fixes -- array-of-tables at root alongside a table:
//
//   JSON input:
//     { "owner": { "name": "admin" }, "servers": [{"ip":"10.0.0.1"}] }
//
//   WRONG (old code -- servers written inside [owner] scope):
//     [owner]
//     name = "admin"
//     servers = [{ ip = "10.0.0.1" }]   <-- parsed as owner.servers
//
//   CORRECT (two-pass -- aot emitted at correct scope):
//     [owner]
//     name = "admin"
//
//     [[servers]]
//     ip = "10.0.0.1"
// ---------------------------------------------------------------------------
var
  Pair: TJSONPair;
  Arr: TJSONArray;
  KeyPart, DisplayName: string;
  I, J: Integer;
  HasLiterals, HasSubtables, HasArrayOfTables: Boolean;
  Yielded: Boolean;
begin
  // --- Classify every pair into: literal, subtable, or array-of-tables ---

  HasLiterals := False;
  HasSubtables := False;
  HasArrayOfTables := False;

  for I := 0 to Table.Count - 1 do
  begin
    Pair := Table.Pairs[I];
    if Pair.JsonValue is TJSONNull then
      Continue
    else if Pair.JsonValue is TJSONObject then
      HasSubtables := True
    else if IsArrayOfTables(Pair.JsonValue) then
      HasArrayOfTables := True
    else
      HasLiterals := True;
  end;

  // --- Emit the table/aot header if needed ---
  //
  // A header is needed when:
  //   - We are inside an array-of-tables ([[name]])
  //   - This is a named (non-root) table that has its own literals,
  //     its own array-of-tables, or is completely empty
  //
  // A table that contains ONLY subtables (no literals, no aot, not empty)
  // does not get a header -- its subtables will emit [name.sub] directly.

  Yielded := False;

  if (InsideAot) or
     ((Name <> '') and (HasLiterals or HasArrayOfTables or (Table.Count = 0))) then
  begin
    Yielded := True;
    if InsideAot then
      TextWriter.WriteLine('[[' + Name + ']]')
    else
      TextWriter.WriteLine('[' + Name + ']');
  end;

  // === PASS 1: Emit all literal (non-table, non-aot) pairs ===
  //
  // These key=value lines belong to the current [header].  They MUST appear
  // before any subtable headers, otherwise the TOML parser would assign
  // them to the wrong table.
  //
  // Example -- for { "answer": 42, "more": [1,2], "sub": {"x":1} }
  //   Pass 1 writes:    answer = 42
  //                     more = [1, 2]
  //   Pass 2 writes:    [name.sub]
  //                     x = 1

  for I := 0 to Table.Count - 1 do
  begin
    Pair := Table.Pairs[I];
    if Pair.JsonValue is TJSONNull then
      Continue;
    if (Pair.JsonValue is TJSONObject) or IsArrayOfTables(Pair.JsonValue) then
      Continue;  // handled in pass 2 and pass 3

    Yielded := True;
    KeyPart := FormatKeyPart(Pair.JsonString.Value);
    TextWriter.WriteLine(KeyPart + ' = ' + FormatLiteral(Pair.JsonValue, Ctx));
  end;

  // === PASS 2: Recurse into subtables (TJSONObject children) ===
  //
  // Each subtable becomes a [name.key] header (or is header-less if it
  // contains only further subtables).  A blank line separates each from
  // the preceding content for readability.

  for I := 0 to Table.Count - 1 do
  begin
    Pair := Table.Pairs[I];
    if not (Pair.JsonValue is TJSONObject) then
      Continue;

    KeyPart := FormatKeyPart(Pair.JsonString.Value);
    if Name <> '' then
      DisplayName := Name + '.' + KeyPart
    else
      DisplayName := KeyPart;

    if Yielded then
      TextWriter.WriteLine;  // blank line before subtable
    Yielded := True;

    GenTableChunks(TJSONObject(Pair.JsonValue), Ctx, DisplayName, False, TextWriter);
  end;

  // === PASS 3: Emit array-of-tables ===
  //
  // Each element of an array-of-tables is emitted as a [[name.key]] block.
  // Small inline tables may be emitted as a single key = [{...}, ...] line
  // if they fit within MAX_LINE_LENGTH.
  //
  // Example -- for root-level { "servers": [{"ip":"10.0.0.1"},{"ip":"10.0.0.2"}] }
  //   [[servers]]
  //   ip = "10.0.0.1"
  //
  //   [[servers]]
  //   ip = "10.0.0.2"

  for I := 0 to Table.Count - 1 do
  begin
    Pair := Table.Pairs[I];
    if not IsArrayOfTables(Pair.JsonValue) then
      Continue;

    KeyPart := FormatKeyPart(Pair.JsonString.Value);
    if Name <> '' then
      DisplayName := Name + '.' + KeyPart
    else
      DisplayName := KeyPart;

    Arr := TJSONArray(Pair.JsonValue);

    // Inline format (key = [{ ... }, { ... }]) is ONLY safe when no [table]
    // or [[aot]] header has been emitted for this table or its subtables.
    // If any subtable header was written, the TOML parser would interpret
    // the inline line as belonging to the LAST emitted header, not to us.
    //
    // Example of when inline is safe (no subtables, aot is the only content):
    //   data = [{ x = 1 }, { x = 2 }]
    //
    // Example of when inline is WRONG (subtable header precedes the aot):
    //   [owner]               <-- header was emitted
    //   name = "admin"
    //   servers = [{ ip = "10.0.0.1" }]   <-- parser reads as owner.servers!
    //
    // So: only use inline when there are no subtables that would have
    // emitted headers before us.  HasSubtables is our signal.

    if (not HasSubtables) and (Arr.Count > 0) and
       IsSuitableInlineTable(TJSONObject(Arr.Items[0]), Ctx) then
    begin
      // Safe to use inline: key = [{ ... }, ...]
      if Yielded then
        TextWriter.WriteLine;
      Yielded := True;
      TextWriter.WriteLine(KeyPart + ' = ' + FormatLiteral(Pair.JsonValue, Ctx));
    end
    else
    begin
      // Emit each element as a [[section]] block
      for J := 0 to Arr.Count - 1 do
      begin
        if Yielded then
          TextWriter.WriteLine;
        Yielded := True;
        GenTableChunks(TJSONObject(Arr.Items[J]), Ctx, DisplayName, True, TextWriter);
      end;
    end;
  end;
end;

{ Main Serialization Functions }

procedure TTOMLWriterImpl.StreamTOML(Obj: TJSONObject; Stream: TStream);
var
  Writer: TStreamWriter;
begin
  FCxt := TContext.Create(FMultilineStrings, FIndent);

  Writer := TStreamWriter.Create(Stream);
  try
    GenTableChunks(Obj, FCxt, '', False, Writer);
  finally
    Writer.Free;
  end;
end;

function TTOMLWriterImpl.ToTOML(Obj: TJSONObject): string;
var
  Writer: TStringWriter;
begin
  FCxt := TContext.Create(FMultilineStrings, FIndent);

  Writer := TStringWriter.Create;
  try
    GenTableChunks(Obj, FCxt, '', False, Writer);
    Result := Writer.ToString;
  finally
    Writer.Free;
  end;
end;

class function TTOMLWriterImpl.AllCharsInSet(const Str: string; CharSet: TSysCharSet): Boolean;
var
  Ch: Char;
begin
  Result := True;
  for Ch in Str do
    if not CharInSet(Ch, CharSet) then
      Exit(False);
end;

class function TTOMLWriterImpl.EscapedChar(Chr: Char): string;
begin
  case Chr of
    #8:  Result := '\b';
    #10: Result := '\n';
    #12: Result := '\f';
    #13: Result := '\r';
    '"': Result := '\"';
    '\': Result := '\\';
  end;
end;

constructor TTOMLWriterImpl.Create(MultilineStrings: Boolean; Indent: Integer);
begin
  FMultiLineStrings := MultilineStrings;
  FIndent := Indent;
end;

destructor TTOMLWriterImpl.Destroy;
begin
  FCxt.InlineTableCache.Free;
  inherited;
end;


{ TTOMLWriter }

class function TTOMLWriter.ToTOML(Json: TJsonObject; MultilineStrings: Boolean;
  Indent: Integer): string;
var
  Writer: TTOMLWriterImpl;
begin
  Writer := TTOMLWriterImpl.Create(MultilineStrings, Indent);
  try
    Result := Writer.ToTOML(Json);
  finally
    Writer.Free;
  end;
end;

class procedure TTOMLWriter.WriteToFile(Json: TJsonObject; const FName: string;
    MultilineStrings: Boolean = False; Indent: Integer = 4);
var
  FileStream: TFileStream;
begin
  FileStream := TFileStream.Create(FName, fmOpenWrite);
  try
    WriteToStream(Json, FileStream);
  finally
    FileStream.Free;
  end;
end;

class procedure TTOMLWriter.WriteToStream(Json: TJsonObject; Stream: TStream;
    MultilineStrings: Boolean = False; Indent: Integer = 4);
var
  Writer: TTOMLWriterImpl;
begin
  Writer := TTOMLWriterImpl.Create(MultilineStrings, Indent);
  try
    Writer.StreamTOML(Json, Stream);
  finally
    Writer.Free;
  end;
end;

end.
