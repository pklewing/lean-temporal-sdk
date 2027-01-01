import Lean.Data.Json
import Temporal.Proto
import Protobuf.Json

/-!
# Payloads

Values cross Temporal as `temporal.api.common.v1.Payload`. This module
writes and reads the encodings of the other Temporal SDKs' default data
converter, with the metadata they write: `binary/null`, `binary/plain`,
`json/plain` (also the `temporal` CLI's), and `binary/protobuf` and
`json/protobuf` with the message's full name in `messageType`.

`json/protobuf` (the Python SDK's default for protobuf messages) needs the
proto3 JSON mapping, which the protobuf library offers only in `IO` (it looks
up descriptors in its pool). Codecs are pure, so `json/protobuf` payloads are
converted to and from `binary/protobuf` by the `IO` functions
`Payload.protobufJsonToBinary` and `Payload.protobufBinaryToJson`, at the
worker and client boundary.
-/

namespace Temporal

abbrev Payload := temporal.api.common.v1.Payload

namespace Payload

def encodingKey : String := "encoding"
def messageTypeKey : String := "messageType"
def jsonPlain : ByteArray := "json/plain".toUTF8
def binaryNull : ByteArray := "binary/null".toUTF8
def binaryPlain : ByteArray := "binary/plain".toUTF8
def binaryProtobuf : ByteArray := "binary/protobuf".toUTF8
def jsonProtobuf : ByteArray := "json/protobuf".toUTF8

def withEncoding (enc data : ByteArray) : Payload :=
  { metadata := (∅ : Std.HashMap String ByteArray).insert encodingKey enc, data := data }

/-- Whether `p`'s `encoding` metadata is `enc`. -/
def hasEncoding (p : Payload) (enc : ByteArray) : Bool :=
  match p.metadata.get? encodingKey with
  | some e => e.data == enc.data
  | none => false

/-- The error for a payload that a decoder does not accept. -/
def unsupported (p : Payload) (expected : String) : String :=
  match p.metadata.get? encodingKey with
  | some enc => s!"unsupported payload encoding {(String.fromUTF8? enc).getD "?"} (expected {expected})"
  | none => "payload has no encoding"

/-- The `messageType` metadata of a protobuf payload. -/
def messageType? (p : Payload) : Option String :=
  p.metadata.get? messageTypeKey >>= String.fromUTF8?

def ofJson (j : Lean.Json) : Payload :=
  withEncoding jsonPlain j.compress.toUTF8

/-- `binary/null`, as the other SDKs write `None`/`nil`/`null`. -/
def null : Payload := withEncoding binaryNull ByteArray.empty

/-- `binary/plain`: bytes as they are. -/
def ofBytes (b : ByteArray) : Payload := withEncoding binaryPlain b

/-- A protobuf payload (`binary/protobuf` or `json/protobuf`) of the message
type `name` (its full name, as `messageType`). -/
def ofProtobuf (enc : ByteArray) (name : String) (data : ByteArray) : Payload :=
  let p := withEncoding enc data
  { p with metadata := p.metadata.insert messageTypeKey name.toUTF8 }

def ofString (s : String) : Payload := ofJson (.str s)

/-- Decode a `json/plain` or `binary/null` payload as JSON. -/
def toJson (p : Payload) : Except String Lean.Json :=
  match p.metadata.get? encodingKey with
  | some enc =>
    if enc.data == jsonPlain.data then
      match String.fromUTF8? p.data with
      | some s => Lean.Json.parse s
      | none => .error "payload is not valid UTF-8"
    else if enc.data == binaryNull.data then
      .ok .null
    else
      .error (unsupported p "json/plain or binary/null")
  | none => .error "payload has no encoding"

def toString? (p : Payload) : Option String :=
  match p.toJson with
  | .ok (.str s) => some s
  | _ => none

def ofValue {α : Type} [Lean.ToJson α] (a : α) : Payload := ofJson (Lean.toJson a)

def toValue {α : Type} [Lean.FromJson α] (p : Payload) : Except String α :=
  p.toJson >>= Lean.fromJson?

/-! ### `json/protobuf`, in `IO`

The protobuf library maps proto3 JSON through descriptors in its pool, in
`IO`. The message types it knows are those generated with `protoc-gen-lean4`
and linked into the program: the Temporal API types and the user's own. -/

open Protobuf Protobuf.Reflection in
private def descriptor (p : Payload) : IO (Except String MessageDescriptor) := do
  let some name := p.messageType?
    | return .error "protobuf payload has no messageType"
  let some d ← generatedPool.findMessageByName name
    | return .error s!"unknown protobuf message type {name} (not generated into this program)"
  return .ok d

/-- A `json/protobuf` payload as `binary/protobuf`, with the same message
type and other metadata; any other payload as it is. Reads the proto3 JSON
mapping as the Python SDK writes it (`json_format`); unknown fields are an
error, as in the Python SDK's default. -/
def protobufJsonToBinary (p : Payload) : IO (Except String Payload) := do
  if !p.hasEncoding jsonProtobuf then return .ok p
  match ← descriptor p with
  | .error e => return .error e
  | .ok d =>
    let some text := String.fromUTF8? p.data
      | return .error "json/protobuf payload is not valid UTF-8"
    match ← Protobuf.Json.dynamicOfJsonString d text (Protobuf.Json.ParseOptions.withGeneratedPool) with
    | .error e => return .error s!"json/protobuf payload of {d.fullName}: {e}"
    | .ok m =>
      match m.encode with
      | .error e => return .error s!"json/protobuf payload of {d.fullName}: {e}"
      | .ok bytes =>
        return .ok { p with metadata := p.metadata.insert encodingKey binaryProtobuf, data := bytes }

/-- A `binary/protobuf` payload as `json/protobuf` (proto3 JSON mapping,
compact, as the Python SDK writes it), with the same message type and other
metadata; any other payload as it is. -/
def protobufBinaryToJson (p : Payload) : IO (Except String Payload) := do
  if !p.hasEncoding binaryProtobuf then return .ok p
  match ← descriptor p with
  | .error e => return .error e
  | .ok d =>
    match Protobuf.Reflection.DynamicMessage.decode d p.data with
    | .error e => return .error s!"binary/protobuf payload of {d.fullName}: {e}"
    | .ok m =>
      match ← Protobuf.Json.dynamicToJsonString m (Protobuf.Json.PrintOptions.withGeneratedPool) with
      | .error e => return .error s!"binary/protobuf payload of {d.fullName}: {e}"
      | .ok text =>
        return .ok { p with metadata := p.metadata.insert encodingKey jsonProtobuf, data := text.toUTF8 }

end Payload

/-! ## Memo, headers and search attributes -/

/-- Named payloads: a memo (shown with a run, not indexed) or the headers of a
call (passed through unchanged). Later entries win over earlier ones with
the same name. -/
abbrev Fields := List (String × Payload)

abbrev Memo := Fields
abbrev Headers := Fields

/-- A search attribute's value, typed as the server indexes it. A custom
attribute must be registered with its type first (`temporal operator
search-attribute create`). -/
inductive SearchValue where
  | text (s : String)
  | keyword (s : String)
  | int (i : Int)
  | double (f : Float)
  | bool (b : Bool)
  /-- RFC 3339, e.g. `2026-12-28T12:00:00Z`. -/
  | datetime (s : String)
  | keywordList (l : List String)
  deriving Repr, BEq, Inhabited

/-- Search attributes by name. -/
abbrev SearchAttributes := List (String × SearchValue)

namespace SearchValue

private def typeKey : String := "type"

/-- Index type name, as the server and the other SDKs write it in the
payload's `type` metadata. -/
def typeName : SearchValue → String
  | .text _ => "Text" | .keyword _ => "Keyword" | .int _ => "Int" | .double _ => "Double"
  | .bool _ => "Bool" | .datetime _ => "Datetime" | .keywordList _ => "KeywordList"

def toJson : SearchValue → Lean.Json
  | .text s | .keyword s | .datetime s => .str s
  | .int i => Lean.toJson i
  | .double f => Lean.toJson f
  | .bool b => .bool b
  | .keywordList l => Lean.toJson l

def toPayload (v : SearchValue) : Payload :=
  let p := Payload.ofJson v.toJson
  { p with metadata := p.metadata.insert typeKey v.typeName.toUTF8 }

/-- Read a value by its `type` metadata, or from the JSON shape if there is
none (string = keyword, whole number = int, other number = double). -/
def ofPayload? (p : Payload) : Option SearchValue := do
  let j ← p.toJson.toOption
  let ty := (p.metadata.get? typeKey >>= String.fromUTF8?).getD ""
  match ty, j with
  | "Text", .str s => some (.text s)
  | "Keyword", .str s => some (.keyword s)
  | "Datetime", .str s => some (.datetime s)
  | "Bool", .bool b => some (.bool b)
  | "Int", j => (Lean.fromJson? j : Except String Int).toOption.map .int
  | "Double", .num n => some (.double n.toFloat)
  | "KeywordList", j => (Lean.fromJson? j : Except String (List String)).toOption.map .keywordList
  | "", .str s => some (.keyword s)
  | "", .bool b => some (.bool b)
  | "", .num n => if n.exponent == 0 then some (.int n.mantissa) else some (.double n.toFloat)
  | "", j => (Lean.fromJson? j : Except String (List String)).toOption.map .keywordList
  | _, _ => none

end SearchValue

namespace Fields

/-- `new` over `old`: entries of `new` replace those of `old` with the same
name; sorted by name. -/
def merge (old new : Fields) : Fields :=
  let ks := new.map (·.1)
  (new ++ old.filter (fun e => !ks.contains e.1)).toArray.qsort (·.1 < ·.1) |>.toList

def toMap (l : Fields) : Std.HashMap String Payload :=
  l.foldl (fun m e => m.insert e.1 e.2) ∅

/-- Sorted by name. -/
def ofMap (m : Std.HashMap String Payload) : Fields :=
  m.toList.toArray.qsort (·.1 < ·.1) |>.toList

def toMemo (l : Fields) : temporal.api.common.v1.Memo := { fields := toMap l }
def toHeader (l : Fields) : temporal.api.common.v1.Header := { fields := toMap l }

end Fields

namespace SearchAttributes

/-- `new` over `old`, sorted by name (as `Fields.merge`). -/
def merge (old new : SearchAttributes) : SearchAttributes :=
  let ks := new.map (·.1)
  (new ++ old.filter (fun e => !ks.contains e.1)).toArray.qsort (·.1 < ·.1) |>.toList

def toProto (l : SearchAttributes) : temporal.api.common.v1.SearchAttributes :=
  { indexed_fields := l.foldl (fun m e => m.insert e.1 e.2.toPayload) ∅ }

/-- Sorted by name; values that cannot be read are left out. -/
def ofProto (p : temporal.api.common.v1.SearchAttributes) : SearchAttributes :=
  (p.indexed_fields.toList.filterMap fun (k, v) => (k, ·) <$> SearchValue.ofPayload? v)
    |>.toArray.qsort (·.1 < ·.1) |>.toList

end SearchAttributes

end Temporal
