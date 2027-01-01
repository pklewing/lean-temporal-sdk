import Temporal.Payload
import Protobuf.Reflection

/-!
# Payload codecs

A payload codec transforms payloads on their way to and from the server, for
example to encrypt or compress them, as the codecs of the other Temporal
SDKs do. The server then stores only encoded payloads. Codecs run in `IO`
(a cipher may need keys or randomness), at the worker and client boundary:
workflow code and the interpreter only ever see decoded payloads.

A chain of codecs (`List PayloadCodec`) encodes in list order and decodes in
reverse order, as the TypeScript SDK's `payloadCodecs`: with
`[compression, encryption]`, payloads are compressed, then encrypted.

The worker and client apply a chain to every payload of a message, found by
walking the message through its protobuf descriptor (`mapPayloads`), as the
Python SDK's payload visitor does: each repeated payload field (and each
`Payloads` message) is one call of the codec, each single payload field
(also a map value, as in a memo) one call with one payload. Search
attributes are left alone (the server indexes them), and so are headers (as
in the Python SDK's default).

Incoming payloads, after the chain's decode, also convert `json/protobuf` to
`binary/protobuf` (`Payload.protobufJsonToBinary`), so `Codec.protobuf`
reads protobuf messages as the Python SDK sends them by default. A
`json/protobuf` payload of a message type this program does not know stays
as it is; whoever decodes it gets the error.
-/

namespace Temporal

open Protobuf Protobuf.Reflection

/-- Transforms lists of payloads on their way to the server (`encode`) and
back (`decode`). `decode` must undo `encode`, and both must return as many
payloads as they get. A codec should pass payloads it did not encode through
unchanged in `decode`, so that a worker with the codec still reads payloads
written without it. Errors are `IO` errors: on a worker they fail the
workflow task or the activity attempt (which Temporal retries), on a client
the call. -/
structure PayloadCodec where
  /-- For error messages. -/
  name : String
  encode : Array Payload → IO (Array Payload)
  decode : Array Payload → IO (Array Payload)

namespace PayloadCodec

private def sameSize (c : PayloadCodec) (what : String) (inp out : Array Payload) : IO (Array Payload) := do
  unless out.size == inp.size do
    throw (IO.userError s!"payload codec {c.name}: {what} returned {out.size} payload(s) for {inp.size}")
  return out

/-- Encode with every codec of the chain, in list order. -/
def encodeChain (codecs : List PayloadCodec) (ps : Array Payload) : IO (Array Payload) :=
  codecs.foldlM (fun ps c => do sameSize c "encode" ps (← c.encode ps)) ps

/-- Decode with every codec of the chain, in reverse list order. -/
def decodeChain (codecs : List PayloadCodec) (ps : Array Payload) : IO (Array Payload) :=
  codecs.reverse.foldlM (fun ps c => do sameSize c "decode" ps (← c.decode ps)) ps

/-- A codec that wraps each payload whole, as the encryption codecs of the
other SDKs' samples do: the encoded payload is the original payload,
serialized and transformed by `encodeBytes`, with `encoding` (and
`metadata`) as its metadata; `decode` undoes this for payloads with that
encoding and passes others through. -/
def wrapping (name encoding : String) (encodeBytes decodeBytes : ByteArray → IO ByteArray)
    (metadata : List (String × ByteArray) := []) : PayloadCodec where
  name
  encode ps := ps.mapM fun p => do
    let bytes ← match Protobuf.encode p with
      | .ok b => pure b
      | .error e => throw (IO.userError s!"payload codec {name}: cannot serialize payload: {repr e}")
    let w := Payload.withEncoding encoding.toUTF8 (← encodeBytes bytes)
    return { w with metadata := metadata.foldl (fun m (k, v) => m.insert k v) w.metadata }
  decode ps := ps.mapM fun p => do
    if !p.hasEncoding encoding.toUTF8 then return p
    match Protobuf.decodeThe Payload (← decodeBytes p.data) with
    | .ok q => pure q
    | .error e => throw (IO.userError s!"payload codec {name}: cannot read wrapped payload: {repr e}")

end PayloadCodec

/-! ## Visiting every payload of a message -/

namespace PayloadVisit

private def payloadType : String := "temporal.api.common.v1.Payload"

/-- Message types whose payloads codecs leave alone. -/
private def skippedTypes : List String :=
  ["temporal.api.common.v1.SearchAttributes", "temporal.api.common.v1.Header"]

/-- Fields whose payloads codecs leave alone (Core's messages hold search
attributes and headers as plain maps too). -/
private def skippedFields : List String := ["search_attributes", "headers", "header"]

private def liftR {α : Type} (what : String) : Except ReflectionError α → IO α
  | .ok a => pure a
  | .error e => throw (IO.userError s!"payload visit, {what}: {e}")

/-- The message-typed fields of `d` that may hold payloads, with their types. -/
private def messageFields (d : MessageDescriptor) : IO (Array (FieldDescriptor × MessageDescriptor)) := do
  let mut out := #[]
  for f in ← d.fields do
    let some name ← f.name | continue
    if skippedFields.contains name then continue
    let some t ← f.messageType | continue
    if skippedTypes.contains t.fullName then continue
    out := out.push (f, t)
  return out

/-- Whether a message type can contain a payload, by full name; filled per
root type on first use. -/
initialize reachCache : IO.Ref (Std.HashMap String Bool) ← IO.mkRef {}

/-- The graph of message types reachable from `todo`, by full name. -/
private partial def graphFrom (todo : List MessageDescriptor)
    (g : Std.HashMap String (Array String)) : IO (Std.HashMap String (Array String)) := do
  match todo with
  | [] => return g
  | d :: rest =>
    if g.contains d.fullName || d.fullName == payloadType then graphFrom rest g
    else
      let children := (← messageFields d).map (·.2)
      graphFrom (children.toList ++ rest) (g.insert d.fullName (children.map (·.fullName)))

/-- Least fixpoint: a type reaches a payload if one of its fields is one or
reaches one. -/
private partial def fixpoint (g : Std.HashMap String (Array String)) (r : Std.HashMap String Bool) :
    Std.HashMap String Bool :=
  let reach (n : String) := n == payloadType || r.getD n false
  let (r', changed) := g.fold (init := (r, false)) fun (acc, ch) k cs =>
    if reach k || !cs.any reach then (acc, ch) else (acc.insert k true, true)
  if changed then fixpoint g r' else r

/-- Whether a message of type `d` can contain a payload (not counting skipped
fields). -/
def reaches (d : MessageDescriptor) : IO Bool := do
  if d.fullName == payloadType then return true
  if let some b := (← reachCache.get)[d.fullName]? then return b
  let g ← graphFrom [d] {}
  let r := fixpoint g (g.fold (fun acc k _ => acc.insert k false) {})
  reachCache.modify fun c => r.fold (fun acc k v => acc.insert k v) c
  return r.getD d.fullName false

private def toPayload (v : Value) : IO Payload := do
  match v with
  | .message _ wire =>
    match ReflectMessage.fromMessage (α := Payload) wire with
    | .ok p => pure p
    | .error e => throw (IO.userError s!"payload visit: cannot read payload: {repr e}")
  | _ => throw (IO.userError "payload visit: payload field holds no message")

private def ofPayload (p : Payload) : IO Value := do
  match ReflectMessage.toMessagePartial p with
  | .ok wire => pure (.message (messageDescriptor Payload) wire)
  | .error e => throw (IO.userError s!"payload visit: cannot write payload: {repr e}")

/-- Apply `f` to the payloads of `m`: once per payload field (all values of a
repeated field at once), in every nested message, skipping search attributes
and headers. -/
partial def visit (f : Array Payload → IO (Array Payload)) (m : DynamicMessage) : IO DynamicMessage := do
  let mut m := m
  for (field, t) in ← messageFields m.descriptor do
    if t.fullName == payloadType then
      let vals ← liftR field.fullName (← m.presentValues field)
      if vals.isEmpty then continue
      let out ← f (← vals.mapM toPayload)
      m ← liftR field.fullName (← m.setValues field (← out.mapM ofPayload))
    else if ← reaches t then
      let vals ← liftR field.fullName (← m.presentValues field)
      if vals.isEmpty then continue
      let vals ← vals.mapM fun v => match v with
        | .message d wire => do
          let sub ← visit f { descriptor := d, wire }
          pure (Value.message d sub.wire)
        | v => pure v
      m ← liftR field.fullName (← m.setValues field vals)
  return m

end PayloadVisit

/-- Apply `f` to every payload of an encoded message of type `d` (see
`PayloadVisit.visit`), and encode the result. -/
def mapPayloads (d : MessageDescriptor) (f : Array Payload → IO (Array Payload)) (bytes : ByteArray) :
    IO ByteArray := do
  let m ← match DynamicMessage.decode d bytes with
    | .ok m => pure m
    | .error e => throw (IO.userError s!"payload visit: cannot read {d.fullName}: {e}")
  match (← PayloadVisit.visit f m).encode with
  | .ok b => pure b
  | .error e => throw (IO.userError s!"payload visit: cannot write {d.fullName}: {e}")

/-- Whether `needle` occurs in `hay`. -/
def ByteArray.containsBytes (hay needle : ByteArray) : Bool := Id.run do
  if needle.size == 0 then return true
  if hay.size < needle.size then return false
  for i in [0:hay.size - needle.size + 1] do
    let mut eq := true
    for j in [0:needle.size] do
      if hay[i + j]! != needle[j]! then
        eq := false
        break
    if eq then return true
  return false

namespace PayloadCodec

/-- What an incoming payload goes through: the chain's decode, then
`json/protobuf` to `binary/protobuf` where the message type is known. -/
def decodeIncoming (codecs : List PayloadCodec) (ps : Array Payload) : IO (Array Payload) := do
  let ps ← decodeChain codecs ps
  ps.mapM fun p => do
    match ← Payload.protobufJsonToBinary p with
    | .ok q => pure q
    | .error _ => pure p

/-- Decode every payload of an encoded message of type `d` coming from the
server. Without codecs, only a message that holds `json/protobuf` is
rewritten. -/
def decodeMessage (codecs : List PayloadCodec) (d : MessageDescriptor) (bytes : ByteArray) :
    IO ByteArray :=
  if codecs.isEmpty && !ByteArray.containsBytes bytes Payload.jsonProtobuf then pure bytes
  else mapPayloads d (decodeIncoming codecs) bytes

/-- Encode every payload of an encoded message of type `d` going to the
server; without codecs, the message as it is. -/
def encodeMessage (codecs : List PayloadCodec) (d : MessageDescriptor) (bytes : ByteArray) :
    IO ByteArray :=
  if codecs.isEmpty then pure bytes else mapPayloads d (encodeChain codecs) bytes

end PayloadCodec

end Temporal

namespace Temporal.PayloadCodec

open Protobuf Protobuf.Reflection

private def viaBytes {α : Type} [ProtoMessage α] [ReflectMessage α]
    (f : MessageDescriptor → ByteArray → IO ByteArray) (x : α) : IO α := do
  let d := messageDescriptor α
  let bytes ← match Protobuf.encode x with
    | .ok b => pure b
    | .error e => throw (IO.userError s!"cannot encode {d.fullName}: {repr e}")
  match Protobuf.decodeThe α (← f d bytes) with
  | .ok y => pure y
  | .error e => throw (IO.userError s!"cannot decode {d.fullName}: {repr e}")

/-- `decodeMessage` on a message value. -/
def decodeValue {α : Type} [ProtoMessage α] [ReflectMessage α] (codecs : List PayloadCodec) (x : α) :
    IO α :=
  viaBytes (decodeMessage codecs) x

/-- `encodeMessage` on a message value; without codecs, `x` itself. -/
def encodeValue {α : Type} [ProtoMessage α] [ReflectMessage α] (codecs : List PayloadCodec) (x : α) :
    IO α :=
  if codecs.isEmpty then pure x else viaBytes (encodeMessage codecs) x

end Temporal.PayloadCodec
