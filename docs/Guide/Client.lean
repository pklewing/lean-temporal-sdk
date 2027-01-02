import VersoManual

import Guide.Client.TemporalClient

open Verso.Genre Manual

#doc (Manual) "Client" =>
%%%
tag := "client"
file := "client"
%%%

A Temporal Client is how a program outside Temporal talks to the Temporal Service: it starts Workflows, waits for their results, finds them, and cancels or terminates them. See Temporal's [Temporal Client](https://docs.temporal.io/encyclopedia/temporal-sdks#temporal-client).

{include 1 Guide.Client.TemporalClient}
