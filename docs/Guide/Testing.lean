import VersoManual

import Guide.Testing.TestWithoutServer
import Guide.Testing.Replay

open Verso.Genre Manual

#doc (Manual) "Testing" =>
%%%
tag := "testing"
file := "testing"
%%%

A Workflow can be tested at three levels: through the SDK's interpreter without a server, by replaying recorded Event Histories, and against a Temporal Service. Each level checks what the one before leaves out.

{include 1 Guide.Testing.TestWithoutServer}

{include 1 Guide.Testing.Replay}
