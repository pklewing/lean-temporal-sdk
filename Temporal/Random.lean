/-!
# Deterministic randomness

Workflow code must produce the same values when its history is replayed, so
random numbers come from a generator seeded by Core (`randomness_seed` when a
run starts, `UpdateRandomSeed` when Core reseeds it), never from the system.

The generator is SplitMix64 (Steele, Lea, Flood: "Fast splittable
pseudorandom number generators", OOPSLA 2014): a 64-bit state advanced by a
constant, with a bijective mixing function on the output. It is small, fast,
passes BigCrush, and is fully specified by the few lines below, so every
platform yields the same sequence.
-/

namespace Temporal.Random

/-- SplitMix64 generator state. -/
structure Gen where
  state : UInt64
  deriving BEq, Repr, Inhabited

def Gen.ofSeed (seed : UInt64) : Gen := ⟨seed⟩

/-- Next 64-bit value and the advanced generator. -/
@[irreducible] def Gen.next (g : Gen) : UInt64 × Gen :=
  let s := g.state + 0x9E3779B97F4A7C15
  let z := (s ^^^ (s >>> 30)) * 0xBF58476D1CE4E5B9
  let z := (z ^^^ (z >>> 27)) * 0x94D049BB133111EB
  (z ^^^ (z >>> 31), ⟨s⟩)

private def hexDigit (n : UInt64) : Char :=
  let n := n.toNat
  Char.ofNat (if n < 10 then '0'.toNat + n else 'a'.toNat + (n - 10))

/-- `n` lowest hex digits of `x`, most significant first. -/
private def hex (x : UInt64) (n : Nat) : String :=
  String.ofList ((List.range n).reverse.map fun i => hexDigit ((x >>> (4 * i).toUInt64) &&& 0xF))

/-- Random (version 4, RFC 9562) UUID from two 64-bit values, in the usual
`xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx` form (`y` ∈ `8 9 a b`). -/
def uuid4 (hi lo : UInt64) : String :=
  let hi := (hi &&& 0xFFFFFFFFFFFF0FFF) ||| 0x0000000000004000  -- version 4
  let lo := (lo &&& 0x3FFFFFFFFFFFFFFF) ||| 0x8000000000000000  -- variant 10
  s!"{hex (hi >>> 32) 8}-{hex (hi >>> 16) 4}-{hex hi 4}-{hex (lo >>> 48) 4}-{hex lo 12}"

end Temporal.Random
