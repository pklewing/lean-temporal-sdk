import Temporal.Payload
import Temporal.JsonDefaults
import Temporal.JsonRoundTrip

/-!
# Codecs

A `Codec α` converts values of `α` to and from payloads. Typed workflow and
activity definitions (`Temporal.Workflow.Definition`,
`Temporal.Activity.Definition`) carry one codec for their input and one for
their output, so the code that sends a value and the code that receives it
share a single definition.

## Round-trip laws

`Codec.Lawful c` states `c.decode (c.encode x) = .ok x`: a value sent with a
definition's codec decodes to the same value on the other side, so a decode
failure between matching definitions cannot happen.

* `Codec.payload` (no conversion), `Codec.null` (`binary/null`) and
  `Codec.bytes` (`binary/plain`) are lawful.
* `Codec.protobuf` (`binary/protobuf`) is lawful for every message type
  whose generated binary encoding round-trips; that is the protobuf library's
  property, **trusted** and unit-tested like the JSON text layer.
* `Codec.json` is lawful at the JSON level for every type with a
  `JsonRoundTrip` instance, i.e. `fromJson? (toJson x) = .ok x`
  (`Temporal.JsonRoundTrip`): proved for `String`, `Bool`, `Nat`, `Int`,
  `Option`, `List` and `Array`, and derived for structures and enums
  (`deriving Lean.ToJson, Lean.FromJson, Temporal.JsonRoundTrip`).
* `Codec.jsonDefaults` is lawful under the same conditions when filling in
  defaults, at any depth, leaves every encoded value as it is
  (`JsonDefaultsComplete`). `deriving Temporal.JsonDefaults` proves that
  next to the instance when `ToJson` is derived before it: Lean's derived
  `ToJson` writes every field, except a field named `f?` that is `none`,
  whose default must therefore be `none` (any other is refused at derive
  time).
* Between JSON and bytes, `json/plain` payloads go through `Json.compress` and
  `Json.parse`. That `parse ∘ compress` is the identity is **trusted**, not
  proved (it is a property of Lean's JSON library); unit tests check it for
  sample values.
-/

namespace Temporal

/-- Converts `α` to and from payloads. -/
structure Codec (α : Type) where
  encode : α → Payload
  decode : Payload → Except String α

namespace Codec

/-- `decode` inverts `encode`. -/
structure Lawful {α : Type} (c : Codec α) : Prop where
  decode_encode : ∀ x, c.decode (c.encode x) = .ok x

/-- Payloads as they are, for code that handles encodings itself. -/
def payload : Codec Payload where
  encode := id
  decode := .ok

theorem payload_lawful : payload.Lawful := ⟨fun _ => rfl⟩

end Codec

theorem Payload.hasEncoding_withEncoding (enc data : ByteArray) :
    (Payload.withEncoding enc data).hasEncoding enc = true := by
  simp only [Payload.hasEncoding, Payload.withEncoding, Std.HashMap.get?_eq_getElem?,
    Std.HashMap.getElem?_insert]
  simp

theorem Payload.hasEncoding_ofProtobuf (enc : ByteArray) (name : String) (data : ByteArray) :
    (Payload.ofProtobuf enc name data).hasEncoding enc = true := by
  simp only [Payload.hasEncoding, Payload.ofProtobuf, Payload.withEncoding,
    Std.HashMap.get?_eq_getElem?, Std.HashMap.getElem?_insert]
  simp [Payload.encodingKey, Payload.messageTypeKey]

namespace Codec

/-- For a `Unit` input that callers may leave out: sends `binary/null`,
accepts any payload (also none). -/
def ignore : Codec Unit where
  encode _ := Payload.null
  decode _ := .ok ()

theorem ignore_lawful : ignore.Lawful := ⟨fun _ => rfl⟩

/-- `json/plain` encoding via `ToJson`/`FromJson`, as used by the other
Temporal SDKs' default data converter and the `temporal` CLI. -/
def json (α : Type) [Lean.ToJson α] [Lean.FromJson α] : Codec α where
  encode := Payload.ofValue
  decode := Payload.toValue

/-- `binary/null` only: what the other SDKs send for `None`/`nil`/`null` or
no value. Unlike `Codec.ignore`, any other payload is an error. -/
def null : Codec Unit where
  encode _ := Payload.null
  decode p := if p.hasEncoding Payload.binaryNull then .ok () else .error (p.unsupported "binary/null")

/-- `binary/plain`: bytes as they are, as the other SDKs send `bytes`/`[]byte`. -/
def bytes : Codec ByteArray where
  encode := Payload.ofBytes
  decode p := if p.hasEncoding Payload.binaryPlain then .ok p.data else .error (p.unsupported "binary/plain")

/-- `binary/protobuf`: a message type generated with `protoc-gen-lean4`, in
the protobuf wire format, with its full name as `messageType`, as the other
SDKs write it. Decoding does not check `messageType`, as in the other SDKs
(the type is known here). A `json/protobuf` payload has to be converted with
`Payload.protobufJsonToBinary` (`IO`) first. A message that cannot be encoded
(a proto2 message missing a required field) becomes a payload of encoding
`binary/encoding-error` with the error as data, which every codec rejects. -/
def protobuf (α : Type) [Protobuf.ProtoMessage α] [Protobuf.Reflection.ReflectMessage α] : Codec α where
  encode x :=
    match Protobuf.ProtoMessage.encode x with
    | .ok b => Payload.ofProtobuf Payload.binaryProtobuf (Protobuf.Reflection.messageDescriptor α).fullName b
    | .error e => Payload.withEncoding "binary/encoding-error".toUTF8 e.toString.toUTF8
  decode p :=
    if p.hasEncoding Payload.binaryProtobuf then
      (Protobuf.ProtoMessage.decode p.data).mapError (·.toString)
    else if p.hasEncoding Payload.jsonProtobuf then
      .error "json/protobuf payload: convert it with Payload.protobufJsonToBinary first"
    else .error (p.unsupported "binary/protobuf")

end Codec

namespace Codec

/-- `json/plain` like `Codec.json`, but a JSON object may leave out the fields
that have a default in the structure (`JsonDefaults`, derived): they take
that value, so a caller can send `{"left": 2}` for
`structure Countdown where left : Nat; runs : Nat := 1`. Fields without a
default are still required, and a field that is given is decoded as usual,
so a wrong type is still an error. Defaults inside nested structures are
filled in too, at any depth (`JsonDefaults.fill`). Encoding is
`Codec.json`'s: every field is written. -/
def jsonDefaults (α : Type) [Lean.ToJson α] [Lean.FromJson α] [JsonDefaults α] : Codec α where
  encode := Payload.ofValue
  decode p := p.toJson >>= fun j => Lean.fromJson? (JsonDefaults.fill α j)

end Codec

/-- `Codec.json` decodes what it encodes, provided the JSON text layer
round-trips for `α`'s JSON values (`Json.parse` inverts `Json.compress`, see
the module doc). -/
theorem Codec.json_lawful {α : Type} [Lean.ToJson α] [Lean.FromJson α] [JsonRoundTrip α]
    (text : ∀ x : α, Payload.toJson (Payload.ofJson (Lean.toJson x)) = .ok (Lean.toJson x)) :
    (Codec.json α).Lawful :=
  ⟨fun x => by
    show Payload.toJson (Payload.ofJson (Lean.toJson x)) >>= Lean.fromJson? = .ok x
    rw [text x]
    exact JsonRoundTrip.fromJson_toJson x⟩

theorem Codec.null_lawful : Codec.null.Lawful :=
  ⟨fun _ => by simp only [Codec.null, Payload.null, Payload.hasEncoding_withEncoding, if_true]⟩

theorem Codec.bytes_lawful : Codec.bytes.Lawful :=
  ⟨fun _ => by simp only [Codec.bytes, Payload.ofBytes, Payload.hasEncoding_withEncoding, if_true]; rfl⟩

/-- `Codec.protobuf` decodes what it encodes, provided the generated binary
encoding round-trips for `α` (a property of the protobuf library and its
generated code, which it does not prove; trusted like the JSON text layer
and checked by unit tests). -/
theorem Codec.protobuf_lawful {α : Type} [Protobuf.ProtoMessage α]
    [Protobuf.Reflection.ReflectMessage α]
    (wire : ∀ x : α, ∃ b, Protobuf.ProtoMessage.encode x = .ok b ∧ Protobuf.ProtoMessage.decode b = .ok x) :
    (Codec.protobuf α).Lawful :=
  ⟨fun x => by
    obtain ⟨b, he, hd⟩ := wire x
    simp only [Codec.protobuf, he, Payload.hasEncoding_ofProtobuf, if_true]
    show Except.mapError _ (Protobuf.ProtoMessage.decode b) = _
    rw [hd]; rfl⟩

/-- `Codec.jsonDefaults` decodes what it encodes, under `Codec.json_lawful`'s
conditions: filling in the defaults changes no encoded value
(`JsonDefaultsComplete`), which `deriving Temporal.JsonDefaults` proves for a
structure whose `ToJson` is derived (see `Temporal.JsonDefaults`). -/
theorem Codec.jsonDefaults_lawful {α : Type} [Lean.ToJson α] [Lean.FromJson α] [JsonRoundTrip α]
    [JsonDefaults α] [JsonDefaultsComplete α]
    (text : ∀ x : α, Payload.toJson (Payload.ofJson (Lean.toJson x)) = .ok (Lean.toJson x)) :
    (Codec.jsonDefaults α).Lawful :=
  ⟨fun x => by
    show Payload.toJson (Payload.ofJson (Lean.toJson x)) >>= _ = .ok x
    rw [text x]
    show Lean.fromJson? (JsonDefaults.fill α (Lean.toJson x)) = .ok x
    rw [JsonDefaultsComplete.fill_toJson x]
    exact JsonRoundTrip.fromJson_toJson x⟩

end Temporal
