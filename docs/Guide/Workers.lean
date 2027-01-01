import VersoManual

import Guide.Workers.WorkerProcess

open Verso.Genre Manual

#doc (Manual) "Workers" =>
%%%
tag := "workers"
file := "workers"
%%%

A Worker is your program that runs Workflows and Activities: it polls a Task Queue on the Temporal Service and runs the tasks it gets. See Temporal's [Workers](https://docs.temporal.io/workers).

{include 1 Guide.Workers.WorkerProcess}
