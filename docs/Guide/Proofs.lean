import VersoManual

import Guide.Proofs.ProveProperty

open Verso.Genre Manual

#doc (Manual) "Proofs" =>
%%%
tag := "proofs"
file := "proofs"
%%%

Workflow code is pure Lean, and the SDK's interpreter is a pure function, so properties of a Workflow can be proved about the code that runs.

{include 1 Guide.Proofs.ProveProperty}
