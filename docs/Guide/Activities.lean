import VersoManual

import Guide.Activities.Basics
import Guide.Activities.Execution

open Verso.Genre Manual

#doc (Manual) "Activities" =>
%%%
tag := "activities"
file := "activities"
%%%

An Activity is ordinary `IO` code that a Workflow calls by name: it may call services, read and write files, and fail. Temporal records its result in the Workflow's Event History and retries a failed attempt by the Activity's retry policy. See Temporal's [Activities](https://docs.temporal.io/activities).

{include 1 Guide.Activities.Basics}

{include 1 Guide.Activities.Execution}
