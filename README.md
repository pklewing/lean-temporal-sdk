# lean-temporal-sdk

A prototype [Temporal](https://temporal.io) SDK for [Lean 4](https://lean-lang.org),
built on Temporal's Rust **Core SDK**, the same engine underneath the official
TypeScript, Python, .NET and Ruby SDKs.

> **Status: preview (0.3.0).** Workflows, activities (also local), timers,
> child workflows, signals, queries, updates, cancellation, continue-as-new,
> worker deployment versioning, payload codecs and a client run against a
> real Temporal server; see [Supported so far](#supported-so-far) for what is
> missing. Until 1.0, minor versions may change APIs; new
> workflow steps are additive ([`#check_workflow_api`](#why-lean)). Changes are in
> [CHANGELOG.md](CHANGELOG.md).
>
> This is an independent project. It is not affiliated with or endorsed by
> Temporal Technologies, Inc. "Temporal" is a trademark of Temporal
> Technologies, Inc.

## Why Lean

In Temporal, workflow code must be deterministic so that it can be replayed
from history. Other SDKs enforce this with sandboxes, lint rules and
discipline. Here a workflow is a **pure Lean value**: it cannot perform IO,
so replay determinism holds by construction. And because the code that runs
is the code you reason about, properties of a workflow can be **proved**:
which step comes first, that an input codec decodes what it encodes, what a
handler may change.

The interpreter that runs every workflow is proved too
(`Temporal/MachineTheorems.lean`):
- a step issues one numbered command per started operation, and a final
  command only when the run ends;
- every operation a run started is, exactly once, either pending or resolved,
  and operations are numbered `1, 2, …` (strictly increasing);
- after an eviction, replaying a run's history yields exactly the original
  completions.

"Cannot perform IO" has exceptions in any Lean program (`unsafe` code,
`@[implemented_by]`, `@[extern]`, `dbg_trace`, …). `#check_workflow_purity`
fails the build when workflow code reaches one of them, and
`#check_workflow_api` when code takes a workflow program apart, so that new
workflow steps in later versions stay additive. The guide's quickstart
[Prove a property](https://pklewing.github.io/lean-temporal-sdk/proofs/prove-a-property/) shows a theorem about a
workflow's steps, a derived codec law and both checks.

## Quickstart

```lean
import Temporal
open Temporal

-- Typed definitions: name and JSON codecs, shared by callers and implementations
def composeGreetingDef : Activity.Definition String String :=
  { name := "compose_greeting", input := .json String, output := .json String,
    options := { startToCloseMs := 10000 } }

def greetingDef : Workflow.Definition String String :=
  { name := "greeting", input := .json String, output := .json String }

def greeting : Workflow := greetingDef.impl fun name => do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000                        -- durable timer
  return greeting

def composeGreeting : Activity :=        -- activities are ordinary IO
  composeGreetingDef.impl fun name => return s!"Hello, {name}!"

def main : IO Unit :=
  runWorker { taskQueue := "hello-temporal" } #[greeting] #[composeGreeting]
```

```bash
temporal server start-dev &
lake exe worker &
temporal workflow execute --type greeting --task-queue hello-temporal --input '"Lean"'
# Result: "Hello, Lean!"
```

The [developer guide](https://pklewing.github.io/lean-temporal-sdk/) is organized like Temporal's SDK guides,
with links to Lean's and Temporal's own documentation:

- [Quickstart](https://pklewing.github.io/lean-temporal-sdk/quickstart/): install Lean, Rust and the Temporal CLI,
  add the SDK, run a Worker and a Client (the package:
  [`docs/quickstart`](docs/quickstart));
- [Activities](https://pklewing.github.io/lean-temporal-sdk/activities/), [Workflows](https://pklewing.github.io/lean-temporal-sdk/workflows/) and
  [Workers](https://pklewing.github.io/lean-temporal-sdk/workers/): the basics of each;
- [Testing](https://pklewing.github.io/lean-temporal-sdk/testing/): without a server, with stubbed Activities and a
  simulated clock, and by replaying recorded histories;
- [Proofs](https://pklewing.github.io/lean-temporal-sdk/proofs/): theorems about a Workflow and its codecs, and the
  purity check.

To build the guide locally, run `scripts/docs.sh`
(see [`docs/README.md`](docs/README.md)).

## Install

The package is `lean-temporal-sdk`. `require` is all a package needs:

```lean
require «lean-temporal-sdk» from git
  "https://github.com/pklewing/lean-temporal-sdk" @ "v0.3.0"
```

(or the same in `lakefile.toml`, as in the
[Quickstart](https://pklewing.github.io/lean-temporal-sdk/quickstart/)). Requirements: Lean via
`elan`, at the version in `lean-toolchain`; a Rust toolchain (`cargo`), since
Lake builds the SDK's Rust bridge in the package's checkout (the first time
a few minutes) and links it into every executable that imports `Temporal`;
on macOS the Xcode command line tools. The first build takes about ten
minutes (generated protobuf types).

| Platform | Status |
|---|---|
| Linux x86-64 | ✓ tested in CI |
| macOS arm64 (Apple Silicon) | ✓ was tested in CI until 22.12.2026 |
| macOS x86-64 (Intel) | ✓ tested locally |
| Windows | – |

[Reservoir](https://reservoir.lean-lang.org) lists public Lean packages that
meet its [inclusion criteria](https://reservoir.lean-lang.org/inclusion-criteria),
among them at least two GitHub stars; until it lists this one, `require` it
from git as above.

## Feature tour

What the SDK does beyond the quickstarts, in short examples. Most come from
the example workflows in
[`Examples/GreetingWorkflows.lean`](Examples/GreetingWorkflows.lean) (task
queue `lean-greeting`). These sections move into the guide, with compiled
examples, as use cases come up.

### Parallel activities and timers

Activities and timers can run in parallel: `Wf.startActivity` and
`Wf.startTimer` return a `Future` without waiting, and `Wf.all`, `Wf.race`,
`Wf.both` and `Future.await` wait for them. `Wf.executeAll` runs one activity
for many inputs at once. The workflow itself stays a sequential, pure
program; the operations run in parallel on the server and the workers, and a
single Lean worker runs up to `maxConcurrentActivities` (default 100)
activities at the same time, each on its own thread.

```lean
def deadlineBody (ms : Nat) : Wf String := do
  let work ← Wf.startActivity pauseDef ms       -- both start at once
  let timer ← Wf.startTimer 2000
  let (_, winner) ← Wf.race [work.map fun _ => "activity", timer.map fun _ => "timer"]
  return s!"winner={winner.toOption.getD "error"}"
```

### Child workflows

Child workflows are futures too: `Wf.startChild greetingDef "A"` starts a
child from its typed definition, and `Wf.all` or `Wf.race` waits for it. A
sequence of steps that should run as one parallel branch becomes a child
workflow. Without an explicit id, a child gets a UUID from the run's
deterministic generator, so a replay issues the same id.

### Signals, queries and updates

Signals, queries and updates are handlers over the workflow's state. A
workflow with state `σ` is a `StWf σ α` program (`Wf α` is `StWf Unit α`);
handlers are pure functions on `σ`, and the program waits for them with
`Wf.waitUntil`:

```lean
structure Order where
  items : List String := []
  approved : Bool := false

def orderHandlers : Handlers Order :=
  { signals := [addItem.handle fun s item => { s with items := s.items ++ [item] }]
    queries := [itemsQuery.handle fun s _ => s.items]
    updates := [approve.handle (fun s _ => ({ s with approved := true }, s.items.length))
      (validate := fun s _ => if s.items.isEmpty then .error "the order has no items" else .ok ())] }

def orderBody (_ : Unit) : StWf Order String := do
  Wf.waitUntil (·.approved)
  let s ← Wf.get
  let gs ← Wf.executeAll composeGreetingDef s.items
  return String.intercalate " " gs

def order : Workflow := orderDef.implWith {} orderHandlers orderBody
```

A query handler's type gives it no way to change the state, and an update's
validator runs before the update changes anything; a rejected update leaves
the run as it was (proved: `applyUpdate_rejected`). Queries and validators
are answered at once, even while the program waits on a timer.

### Failures

Errors are Temporal's structured failures (`Temporal.Failure`): a message,
a kind (application error with a type, non-retryable flag and details;
activity, child workflow, timeout, cancellation) and a cause. They travel
between SDKs intact: a Python `ApplicationError(type="ValueError",
non_retryable=True)` reaches a Lean workflow with its type and details, and a
Lean activity's failure reaches a Python workflow as an `ApplicationError`
(tested both ways against the Python SDK).

```lean
-- An activity that fails for good: no retries, whatever the policy says.
def reserve : Activity := reserveDef.implExcept fun item =>
  throw (.application s!"{item} is out of stock" "OutOfStock" (nonRetryable := true))

-- A workflow that looks at why an activity failed.
match ← Wf.tryExecuteActivity reserveDef item with
| .ok n => ...
| .error f => match f.applicationCause? with
  | some { info := .application "OutOfStock" .., .. } => Wf.failWith "sold out" "SoldOut"
  | _ => Wf.throw f
```

### Cancellation

Cancellation works as in the Python SDK: a request (`h.cancel` from the
client) cancels everything the workflow is waiting for, the waiting step sees
a cancellation, and the workflow decides what to do next, e.g. clean up and
close as Canceled. `Wf.first` races futures and cancels the losers. An
activity learns of a cancellation through its heartbeats:

```lean
def slowWork : Activity := slowWorkDef.implWith fun ctx ms => do
  for step in [0:ms / 100] do
    ctx.heartbeat #[Payload.ofValue step]   -- progress, and the way to hear about a cancel
    ctx.checkCancelled                       -- stops with a cancellation once asked to
    IO.sleep 100
  return s!"worked {ms} ms"

def cancellableBody (ms : Nat) : Wf String := do
  match ← Wf.tryExecuteActivity slowWorkDef ms with
  | .ok r => return r
  | .error f =>
    if f.isCanceled then
      let _ ← Wf.executeActivity cleanupDef "slow_work"   -- cleanup still runs
      Wf.cancelled                                        -- close as Canceled
    else Wf.throw f
```

### Local activities

A short step can run as a *local activity*: in the worker that runs the
workflow, from the same registered activity, without an activity task on the
server. Its result is recorded as a marker, and replay reads it from there.
Core retries failed attempts in the worker; a wait longer than
`localRetryThresholdMs` becomes a durable timer in the workflow, after which
the next attempt is scheduled:

```lean
let hello ← Wf.executeLocalActivity composeGreetingDef name     -- options from the definition
let again ← Wf.executeLocalActivity flakyGreetingDef name
  { startToCloseMs := 5000, localRetryThresholdMs := some 1000,
    retry := { initialIntervalMs := some 1500 } }
```

### Continue-as-new

A long-running workflow keeps its history bounded by continuing as new: the
run ends and a new run of the same workflow id starts with a fresh history and
the given input. `Wf.info` says when: the server suggests it once the history
grows large. State kept by signal or update handlers goes into the input:

```lean
-- An entity workflow: items arrive by signal; the next run gets them as input.
def inboxBody (carried : List String) : StWf Inbox Unit := do
  Wf.modify fun s => { s with items := carried ++ s.items }
  Wf.waitUntil fun s => s.closed || s.items.length ≥ 100
  let s ← Wf.get
  if s.closed then return ()
  let i ← Wf.info                                   -- ids, attempt, history length and size
  if i.continueAsNewSuggested || i.historyLength > 10000 then
    Wf.continueAsNew inboxDef s.items               -- same workflow type; nothing after this runs
  ...
```

A client's `result` follows the chain to the last run. A signal that arrives
while the run ends is not lost: the server rejects the final command, and the
replayed run sees the signal and carries it over.

### Changing workflow code: patching and versioning

Changing a workflow while runs of the old code are still open needs a patch,
or those runs no longer replay. `Wf.patched id` is `true` in new runs, which
write a marker into their history, and when replaying a run that has the
marker; runs started by the old code replay without it and keep the old path:

```lean
def greetingV2Body (name : String) : Wf String := do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  if ← Wf.patched "farewell" then                        -- new code
    let again ← Wf.executeActivity composeGreetingDef s!"{name} again"
    return s!"{greeting} {again}"
  return greeting                                       -- old code
```

A rollout has three steps:

1. **Patch:** branch on `Wf.patched "farewell"`, keeping the old code.
2. **Deprecate:** once no run started before step 1 is open, keep only the
   new code and call `Wf.deprecatePatch "farewell"` where the branch was. It
   still writes the marker, so runs from steps 1 and 2 replay alike.
3. **Remove:** once no run started before step 2 is open, drop that call.

Check each step by replaying recorded histories (`lake exe replay-test`): the
replay tests run version-1 histories of `greeting` against version 2 (they
replay), against version 2 without the patch and against version 3 (both
reported as nondeterministic), and version-2 histories against version 3
(they replay).

Worker deployment versioning is the other way to change workflow code: each
worker runs one version (deployment name and build id) of a deployment, the
server routes each run's tasks to a version, and which version new runs start
on is set on the server (`temporal worker deployment set-current-version`).
Each workflow type says what happens to its open runs when a new version
becomes current: `pinned` runs finish on the version they started on, so the
old code keeps serving them and the change needs no patch; `autoUpgrade` runs
move to the new version with their next task, so the change needs a patch as
above. Without a behavior, a type gets the worker's `defaultBehavior`; with
neither, the worker refuses to start.

```lean
def releasePinned : Workflow :=
  { releasePinnedDef.implWith false releaseHandlers releaseBody with versioning := .pinned }

runWorker { taskQueue := "orders", deployment := some { deploymentName := "orders", buildId := "2026-12-29.1" } }
  #[releasePinned] activities
```

Which one: patching needs no server feature and suits small changes to
workflows of any length; old versions' workers need not be kept. Pinning suits
short workflows and larger changes: no patch, no branches in the code, but
every version keeps workers until its last pinned run has closed. Long-running
workflows (entities, schedules) auto-upgrade and are patched.

### Search attributes, memo and headers

Search attributes make runs findable by visibility queries; a memo is shown
with a run but not indexed. Both are set at the start (client, child,
continue-as-new) and can be changed by the workflow; `Wf.info` shows the
current values. Headers on starts and activity calls are passed through
unchanged:

```lean
let h ← client.start orderDef () { id := "order-7", taskQueue := "lean-greeting"
  searchAttributes := [("CustomerId", .keyword "c-42")]   -- registered on the server first
  memo := [("note", Payload.ofString "priority")] }

-- In the workflow:
Wf.upsertSearchAttributes [("OrderState", .keyword "approved")]
Wf.upsertMemo [("approvedBy", Payload.ofString user)]

-- Later, from any client:
let open ← client.list "CustomerId = 'c-42' AND OrderState = 'approved'"
```

### Payloads and codecs

Codecs come with a round-trip law (`Codec.Lawful`), proved at the JSON level
for `String`, `Bool`, `Nat`, `Int`, `Option`, `List` and `Array`, so a value
sent with a definition's codec decodes to the same value on the other side
(`Temporal/Codec.lean`). Your own structures and enums get the law by
deriving it, with no proof to write; the JSON stays that of Lean's derived
instances:

```lean
structure Shipment where
  orderId : String
  items : List String
  note : Option String
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonRoundTrip
```

It covers structures and enums without parameters that are not recursive
(`Temporal/JsonRoundTrip.lean`). The raw payload API (`Wf.executeActivityRaw`, `Workflow` and `Activity` over
`Array Payload`) is still available.

The codecs write the encodings of the other SDKs' default converter, with the
same metadata, so payloads interoperate:

| Codec | Encoding | Values |
|---|---|---|
| `Codec.json α` | `json/plain` (`binary/null` decodes as JSON `null`) | `ToJson`/`FromJson` types |
| `Codec.null` | `binary/null` | `Unit`; other payloads are an error (`Codec.ignore` accepts any) |
| `Codec.bytes` | `binary/plain` | `ByteArray` |
| `Codec.protobuf α` | `binary/protobuf`, `messageType` = full name | messages generated with `protoc-gen-lean4` |

The Python SDK sends protobuf messages as `json/protobuf` by default. The
proto3 JSON mapping of the protobuf library runs in `IO`, so codecs cannot
read it; the worker and client convert incoming `json/protobuf` payloads to
`binary/protobuf` (`Payload.protobufJsonToBinary`) before workflow code, an
activity or `result` sees them, so `Codec.protobuf` reads what Python sends.

### Payload codecs: encryption, compression

A `PayloadCodec` transforms payloads on their way to and from the server,
like the codecs of the other SDKs: the server then only stores encoded
payloads. Codecs run in `IO` at the boundary; workflow code and the
interpreter only see decoded payloads. Give the same chain to the workers
and the clients:

```lean
let codecs := [compression, encryption]   -- encode in this order, decode in reverse
runWorker { taskQueue := "orders", codecs } workflows activities
let client ← Client.connect (codecs := codecs)
```

The worker decodes every payload of an activation and an activity task and
encodes every payload of a completion and a heartbeat; the client encodes
requests (start, signal, query, update, memo) and decodes responses
(results, failures, memo). Payloads inside failures (details, encoded
attributes) are included. Search attributes are not encoded (the server
indexes them), and neither are headers, as in the Python SDK's default.
Replay a history recorded with codecs by passing them to
`replayHistory (codecs := …)`. A codec that cannot decode fails the
workflow task or the activity attempt, which Temporal retries.

`PayloadCodec.wrapping` builds the usual shape of an encryption codec: the
payload is serialized whole, transformed, and wrapped in a payload with its
own `encoding`; payloads with another encoding pass through `decode`
unchanged. `xorCodec` in `Examples/GreetingWorkflows.lean` is an example
(XOR is not encryption: put a real cipher, through FFI, in its place), and
`Tests/python/codec.py` has the same codec for the Python SDK; the
integration test runs both against each other.

The Temporal UI and CLI show encoded payloads as they are. To read them
there, run a *codec server*: an HTTP service with `POST /encode` and
`POST /decode` that take and return `{"payloads": [...]}` (payloads in
proto3 JSON) and apply the same chain, with CORS for the UI's origin; the UI
and `temporal --codec-endpoint` call it. This SDK does not ship one; any
SDK's sample codec server works if it has the same codec.

### Inputs with default fields

Lean's derived `FromJson` needs every field. For inputs that callers may
leave fields out of, derive `JsonDefaults` and use `Codec.jsonDefaults`: a
missing field takes its default from the structure, fields without a
default stay required, and a field that is given still has to have the right
type. Encoding is unchanged (every field is written, as the other SDKs do):

```lean
structure Countdown where
  left : Nat
  runs : Nat := 1
  firstRunId : String := ""
  deriving Lean.ToJson, Lean.FromJson, JsonDefaults

def countdownDef : Workflow.Definition Countdown CountdownReport :=
  { name := "countdown", input := .jsonDefaults Countdown, output := .json CountdownReport }
```

```bash
temporal workflow start --type countdown --task-queue lean-greeting --input '{"left": 2}'
```

Nested structures are covered too, at any depth: when a field's type also
derives `JsonDefaults` (directly, or as an `Option`, `List` or `Array` of
it), the defaults inside that field are filled in as well, so
`{"order": {"id": "o-1"}}` works when `Order` has defaults. A field that is
left out entirely takes its own default as a whole, or is required if it has
none. Only defaults that do not refer to other fields are used
(`later : Nat := left + 1` stays required), and a field type's own
`JsonDefaults` must be derived before the structure that uses it.

Deriving `JsonDefaults` after `ToJson` also proves that filling in changes
nothing that `ToJson` wrote, so with `JsonRoundTrip` the codec decodes what
it encodes (`Codec.jsonDefaults_lawful`, no condition to discharge; see
`countdown_input_lawful` in the examples, and the guide's
[Prove a property](https://pklewing.github.io/lean-temporal-sdk/proofs/prove-a-property/)). A field named `f?`, which
`ToJson` leaves out when it is `none`, may only have `none` as its default.

### Client

The client (`Temporal.Client`) starts workflows and waits for their
results, typed by the same definitions as the workers:

```lean
let client ← Client.connect                       -- localhost:7233, namespace "default"
let h ← client.start greetingDef "Lean" { id := "greet-1", taskQueue := "lean-greeting" }
match ← h.result with                             -- waits; follows continue-as-new and retries
| .ok greeting => IO.println greeting            -- "Hello, Lean!"
| .error f => IO.eprintln s!"failed: {f}"         -- failure, timeout, cancel, terminate
let d ← h.describe                                -- status, type, queue, times, history length
```

`list` and `count` find runs by a visibility query, as in the `temporal`
CLI and the other SDKs:

```lean
let n ← client.count "WorkflowType = 'order' AND ExecutionStatus = 'Running'"
for d in ← client.list "WorkflowType = 'order' AND ExecutionStatus = 'Running'" do
  (client.handle orderDef d.workflowId d.runId).terminate "cleanup"
let page ← client.listPage "WorkflowType = 'greeting'" (pageSize := 50)   -- or page by page
```

The handle also talks to the running workflow, typed by the same signal,
query and update definitions its handlers use:

```lean
let h ← client.start orderDef () { id := "order-1", taskQueue := "lean-greeting" }
h.signal addItem "tea"                            -- recorded; handled at the next workflow task
let items ← h.query itemsQuery ()                 -- .ok ["tea"]
match ← h.update approve () with                  -- waits for the update's result
| .ok n => IO.println s!"approved {n} items"
| .error f => IO.eprintln s!"rejected: {f}"       -- the validator's reason, or the handler's failure
```

`signalWithStart` signals a running workflow or starts it first, in one
call, so one workflow per entity (customer, order, …) needs no check for
whether it is running:

```lean
let h ← client.signalWithStart orderDef () { id := "order-7", taskQueue := "lean-greeting" }
  addItem "tea"                                   -- starts order-7 if needed; the signal comes first

let (h, n) ← client.updateWithStart orderDef () { id := "order-7", taskQueue := "lean-greeting" }
  approve ()                                      -- the same for an update, with its result
```

A failed query (`QueryFailed`), a rejected update and an answer that does
not decode (`DecodeError`) arrive as a `Failure`. `h.startUpdate` returns an
`UpdateHandle` once the workflow has accepted the update; an update id makes
sending it again safe.

`StartOptions` set timeouts, a retry policy, and what happens when the
workflow id is taken (`onConflict := .fail | .useExisting |
.terminateExisting`); a rejected call throws an `IO` error naming the gRPC
status, e.g. `StartWorkflowExecution: ALREADY_EXISTS: …`.

### TLS, mutual TLS, API keys, Temporal Cloud

Workers and clients take `ConnectionOptions`: address, TLS (server CA,
server name, client certificate and key) and API key, passed to Core's own
connection options. A plain address string converts to one. The examples
read them from the environment variables of the `temporal` CLI:

```lean
let connection ← ConnectionOptions.fromEnv     -- TEMPORAL_ADDRESS, TEMPORAL_TLS_*, TEMPORAL_API_KEY
runWorker { connection, taskQueue := "lean-greeting" } workflows activities
let client ← Client.connect connection (namespace := "my-ns.my-account")
```

For Temporal Cloud with an API key:

```bash
export TEMPORAL_ADDRESS=<region>.<cloud-provider>.api.temporal.io:7233
export TEMPORAL_API_KEY=…            # turns TLS on; the system's CA roots verify the server
```

and the namespace (`my-ns.my-account`) in `WorkerOptions.namespace` and
`Client.connect`. With mutual TLS instead, set `TEMPORAL_ADDRESS` to the
namespace endpoint (`my-ns.my-account.tmprl.cloud:7233`) and
`TEMPORAL_TLS_CERT_PATH`/`TEMPORAL_TLS_KEY_PATH`. Certificates and keys are
never logged: `toString` on the options names only which are set. Tested
against a local TLS proxy in front of the dev server. To check against your
own Temporal Cloud namespace (an activity, signal-with-start, query, update,
describe, list; no namespace setup needed):

```bash
TEMPORAL_NAMESPACE=my-ns.my-account TEMPORAL_ADDRESS=… TEMPORAL_API_KEY=… scripts/cloud-smoke-test.sh
```

## Architecture

```
 Lean                                   Rust (bridge/)               Temporal
┌───────────────────────────────┐     ┌──────────────────────┐     ┌─────────┐
│ Wf programs (pure)            │     │ blocking C ABI       │     │         │
│ Machine.activate (pure)       │◄───►│ temporalio-sdk-core  │◄───►│ server  │
│ Worker loops, client (IO)     │bytes│ temporalio-client    │gRPC │         │
└───────────────────────────────┘     └──────────────────────┘     └─────────┘
```

- **Core** (Rust) polls the server, keeps history, replays, and sends the SDK
  *activations* (start, timer fired, activity resolved, evicted, ...).
- **`Temporal.Machine.activate`** is a pure function from (cached run state,
  activation) to (new state, commands). It interprets `Wf` programs.
- **Messages** cross the boundary as protobuf bytes, decoded in Lean with
  [Lean-zh/protobuf](https://github.com/Lean-zh/protobuf). The Lean types in
  `Temporal/Proto/Generated.lean` are generated from Core's `.proto` files.
- **The bridge** (`bridge/`) is a small Rust static library with a *blocking*
  C ABI plus C glue for Lean objects: Lean threads call into Rust, never the
  other way round, which keeps the FFI simple. Client calls go through one
  generic function: Lean builds the WorkflowService request, the bridge sends
  it over Core's connection (with its retries) and returns the response bytes.

## Supported so far

| Feature | Status |
|---|---|
| Workflows: start, complete, fail | ✓ |
| Activities (remote), success and failure | ✓ |
| Durable timers | ✓ |
| Workflow cache (`maxCachedWorkflows`), eviction and replay | ✓ |
| Default payload encodings: `json/plain`, `binary/null`, `binary/plain`, `binary/protobuf` (`json/protobuf` converted by worker and client); JSON inputs with default fields (`Codec.jsonDefaults`) | ✓ |
| Payload codecs (encryption, compression) on workers, clients and replay (`PayloadCodec`) | ✓ |
| Typed workflow and activity definitions, lawful codecs | ✓ |
| Deterministic time, random numbers, UUIDs (`Wf.now`, `Wf.random`, `Wf.uuid4`) | ✓ |
| Workflow info: ids, attempt, history length and size, continue-as-new suggestion (`Wf.info`) | ✓ |
| Replay of recorded histories (`Temporal.replayHistory`, `replay-test`) | ✓ |
| Workflow tests without a server: stubs, simulated clock, messages (`Temporal.Testing`) | ✓ |
| Purity check of workflow code (`#check_workflow_purity`) | ✓ |
| Sealed workflow API: new steps are additive (`#check_workflow_api`) | ✓ |
| Parallel activities/timers in one workflow (`Wf.all`, `Wf.race`, futures) | ✓ |
| Concurrent activity execution in one worker (`maxConcurrentActivities`) | ✓ |
| Signals, queries, updates: workflow state, handlers, `Wf.waitUntil` | ✓ |
| Structured failures (type, non-retryable, details, causes), across SDKs; activity retry policies | ✓ |
| Cancellation (workflows, timers, activities, children; `Wf.first`), activity heartbeats | ✓ |
| Child workflows (`Wf.startChild`, `Wf.executeChild`, as futures) | ✓ |
| Continue-as-new (`Wf.continueAsNew`), carrying state through the input | ✓ |
| Patching (`Wf.patched`, `Wf.deprecatePatch`), checked by replaying old histories | ✓ |
| Local activities (`Wf.executeLocalActivity`, futures, cancellation, backoff timers) | ✓ |
| Worker deployment versioning (`DeploymentOptions`, pinned or auto-upgrade per workflow type) | ✓ |
| Nexus | – |
| Client: start, result, describe, typed by definitions (`Temporal.Client`) | ✓ |
| Client: signal, query, update, cancel, terminate (`WorkflowHandle`) | ✓ |
| Client: list and count (visibility queries, page by page) | ✓ |
| Memo, search attributes (`Wf.upsertSearchAttributes`, `Wf.upsertMemo`), headers | ✓ |
| Client: signal-with-start (`Client.signalWithStart`) | ✓ |
| Client: update-with-start (`Client.updateWithStart`, `startUpdateWithStart`) | ✓ |
| TLS, mutual TLS, API keys (`ConnectionOptions`); Temporal Cloud smoke test (`scripts/cloud-smoke-test.sh`), passed with an API key and with mutual TLS | ✓ |
| Windows | – |

## Development

To build and test the SDK itself, see [CONTRIBUTING.md](CONTRIBUTING.md).
The developer guide is a [Verso](https://github.com/leanprover/verso) site in
[`docs/`](docs/), built with `scripts/docs.sh` and published at
<https://pklewing.github.io/lean-temporal-sdk/>. How a version
is released: [RELEASING.md](RELEASING.md).

## License

MIT, see [LICENSE](LICENSE). Generated code and the bridge build on MIT
licensed work by Temporal Technologies and BSD-licensed protobuf definitions
by Google; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). CI checks
the licenses of every Rust crate linked into the bridge
(`cargo deny check licenses`, [`bridge/deny.toml`](bridge/deny.toml)).
