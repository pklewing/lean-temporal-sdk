import VersoManual

import Guide.Workflows.Basics
import Guide.Workflows.MessagePassing

open Verso.Genre Manual

#doc (Manual) "Workflows" =>
%%%
tag := "workflows"
file := "workflows"
%%%

A Workflow is a durable program: a `Wf` program of steps that Temporal records in an Event History and that a Worker replays from it. See Temporal's [Workflows](https://docs.temporal.io/workflows).

{include 1 Guide.Workflows.Basics}

{include 1 Guide.Workflows.MessagePassing}
