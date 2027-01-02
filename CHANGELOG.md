# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/): before 1.0, a minor version may
change APIs, a patch version does not. New workflow steps are additive
(`#check_workflow_api`).

Versions before 0.3.0 were previews without a public tag; their sections
stay here as a record of what they brought.

## [Unreleased]

### Added
- Guide page "Temporal Client": connect to a development server, a
  self-hosted service over TLS or mutual TLS, and Temporal Cloud with an API
  key or a client certificate; start a workflow (task queue, workflow id,
  conflicts, timeouts), get its result, describe, list and count runs, cancel
  and terminate them, and what the client does not offer yet. The README's
  client and TLS sections point to it.
- Guide page "Workflow message passing": workflow state, query, signal and
  update handlers with validators, `Wf.waitUntil`, sending messages from the
  client, signal-with-start and update-with-start and their conflict
  defaults, testing handlers with the harness, and what is not supported
  yet. The README's signals section points to it.
- Guide pages "Failure handling" and "Cancellation": `Temporal.Failure` and
  its kinds, raising typed and non-retryable failures from activities, retry
  policies and timeouts, handling an activity's failure in a workflow,
  failing a workflow, workflow task failures, failures across SDKs; one-shot
  cancel requests, cleanup before closing as canceled, activity heartbeats
  and cancellation types, `Wf.first`, cancelling child workflows, terminate
  and reset; testing both with the harness, and what is not supported yet.
  The README's failures and cancellation sections point to them.

## [0.3.0] - 2027-01-01

The first public version: a developer guide with quickstarts, unit tests of
workflows without a server, and the JSON defaults law without a condition.

### Upgrading from 0.2.0
- Change the `require` to `@ "v0.3.0"`.
- A proof that passes the hypothesis `complete` to
  `Codec.jsonDefaults_lawful`: drop the argument, and derive `ToJson` before
  `JsonDefaults` (see *Changed*).
- `deriving Temporal.JsonDefaults` now refuses a default other than `none`
  for a field named `f?`.
- The default `WorkerOptions.buildId` is now `lean-temporal-sdk-0.3.0`. Set
  `buildId` yourself if anything depends on its value.

### Added
- Developer guide skeleton in `docs/`: a Verso manual whose Lean examples
  (`docs/examples/`) are compiled against the SDK; built with
  `scripts/docs.sh` and in CI (workflow `Docs`).
- `Temporal.Testing`: run a workflow in a unit test without a server, through
  the interpreter, with stubbed activities, local activities and child
  workflows, a simulated clock (timers are skipped, `Wf.now` sees the
  simulated time) and signals, updates, queries and cancel requests at given
  times. It imports no bridge, so a test executable using it links no Rust.
  Guide chapter "Quickstart: test without a server".
- Guide quickstarts "A first workflow" (install Lean, Rust and the Temporal
  CLI, create a package that requires the SDK, run a worker and a client
  against `temporal server start-dev`; the package is `docs/quickstart`, and
  CI runs it from an empty directory) and "Prove a property" (a theorem about
  a workflow's steps, a derived codec law, the purity and API checks), and a
  chapter on replay tests and what each kind of test checks.
- The guide is organized like Temporal's SDK developer guides: a front page
  and Quickstart in the Rust guide's form, and pages "Activity basics",
  "Activity execution", "Workflow basics" and "Run a Worker".
- `deriving Temporal.JsonDefaults` also proves `JsonDefaultsComplete` (filling
  in defaults changes nothing that `ToJson` wrote, nested fields included)
  when `ToJson` is derived before it, so `Codec.jsonDefaults_lawful` needs
  no condition of its own. Example: `countdown_input_lawful`.

### Changed
- The README is an overview with a feature tour; the build and test commands
  moved to `CONTRIBUTING.md`, the example, testing and replay sections to the
  guide.
- `Codec.jsonDefaults_lawful` takes a `JsonDefaultsComplete` instance instead
  of the hypothesis `complete`: drop the argument, and derive `ToJson` before
  `JsonDefaults`.
- `deriving Temporal.JsonDefaults` refuses a default other than `none` for a
  field named `f?` (`ToJson` leaves it out when it is `none`, so the default
  would replace an encoded `none`).

### Fixed
- `JsonDefaults` for a field named `f?` uses its JSON key `"f"`: defaults
  inside such a field were not filled in.

## 0.2.0 - 2026-12-29

Local activities, worker deployment versioning, the payload encodings and
codec chain of the other SDKs, nested JSON defaults, derived round-trip laws,
and `require` alone for dependent packages.

### Upgrading from 0.1.0
- Change the `require` to `@ "v0.2.0"` and delete the `moreLinkArgs` you
  copied from `bridgeLinkArgs` (the definition is gone). Lake now builds the
  bridge itself; `cargo` still has to be installed.
- New options are fields with defaults (`WorkerOptions.deployment`,
  `WorkerOptions.codecs`, `Workflow.versioning`, `Activity.Context.isLocal`,
  `JsonDefaults.nested`): code that builds these with `{ … }` keeps
  compiling and behaves as before. A hand-written `JsonDefaults` instance
  also keeps compiling; derive it to get nested defaults.
- `Client.call` needs `ReflectMessage` instances for the request and
  response types. Generated types have them; only hand-written message types
  need one.
- A proof that uses the condition of `Codec.jsonDefaults_lawful` now states
  it about `JsonDefaults.fill` (it was `fillDefaults`).
- The default `WorkerOptions.buildId` is now `lean-temporal-sdk-0.2.0`. Set
  `buildId` yourself if anything depends on its value.
- `Temporal.Bridge.Worker.new` (internal; `runWorker` is the API) takes the
  deployment name and default behavior.

### Added
- Payload codecs (encryption, compression): `PayloadCodec` and
  `PayloadCodec.wrapping`; a chain on `WorkerOptions.codecs`,
  `Client.connect (codecs := …)` and `replayHistory (codecs := …)`. The
  worker and client encode and decode every payload they send and receive
  (search attributes and headers excepted), failures included; workflow code
  stays pure. Incoming `json/protobuf` payloads (the Python SDK's default for
  protobuf messages) are converted to `binary/protobuf`, so
  `Codec.protobuf` reads them. Checked against the Python SDK with the
  example codec `xorCodec`.
- `deriving Temporal.JsonRoundTrip` proves the JSON round-trip law for a
  structure or an enum with derived `ToJson` and `FromJson`, so
  `Codec.json_lawful` covers workflows and activities with domain types. The
  law is also proved for `Option` (element types that never encode as
  `null`, `JsonNotNull`), `List` and `Array`. `JsonRoundTrip` moves to
  `Temporal/JsonRoundTrip.lean` (still `Temporal.JsonRoundTrip`).
- `Codec.jsonDefaults` fills in defaults inside nested structures too, at
  any depth, also in `Option`, `List` and `Array` fields: `{"order":
  {"id": "o-1"}}` works when `Order` has defaults. `JsonDefaults` gains a
  `nested` field (derived), and the condition of
  `Codec.jsonDefaults_lawful` is now about `JsonDefaults.fill`.
- Default payload encodings of the other SDKs: `Codec.null` (`binary/null`),
  `Codec.bytes` (`binary/plain`) and `Codec.protobuf` (`binary/protobuf`
  with `messageType`), with round-trip laws; `Payload.protobufJsonToBinary`
  and `Payload.protobufBinaryToJson` convert `json/protobuf` payloads (in
  `IO`). Checked against payloads the Python SDK wrote.
- Worker deployment versioning: `WorkerOptions.deployment` (deployment name,
  build id, default behavior) and `Workflow.versioning` (`pinned` or
  `autoUpgrade` per workflow type), reported to Core with each workflow task.
- Local activities: `Wf.executeLocalActivity`, `Wf.tryExecuteLocalActivity`,
  `Wf.startLocalActivity` (a future, cancellable) and raw variants, with
  `LocalActivityOptions` (by default those of the activity's definition).
  Backoffs longer than `localRetryThresholdMs` become timers in the workflow,
  after which the next attempt is scheduled. The worker runs them from the
  registered activities; `Activity.Context.isLocal` tells them apart.

### Changed
- `Client.call` and `call!` also need `ReflectMessage` instances for the
  request and response types (every generated type has them), to apply the
  client's payload codecs; `WorkflowHandle.fetchHistory` returns payloads as
  the server stores them (encoded, if codecs wrote them).
- Lake builds the Rust bridge (`lake build bridge` runs cargo) and links it
  into every executable that imports `Temporal`, in dependent packages too:
  `require` is enough, without a cargo step or copied link arguments. Remove
  the `moreLinkArgs` copied from 0.1.0's `bridgeLinkArgs`; the definition is
  gone. A Rust toolchain is still needed.
- The default `WorkerOptions.buildId` follows the version
  (`lean-temporal-sdk-0.2.0`).

## 0.1.0 - 2026-12-28

First preview: a Temporal SDK for Lean 4 on Temporal's Rust Core SDK.

### Added
- Workflows as pure programs (`Wf`, `StWf`) interpreted by `Machine.activate`,
  with activities, durable timers, child workflows, parallel branches
  (futures, `Wf.all`, `Wf.race`, `Wf.first`), deterministic time, random
  numbers and UUIDs, workflow info, continue-as-new and patching.
- Signals, queries and updates as handlers over workflow state, with
  `Wf.waitUntil` and update validators.
- Cancellation of workflows, timers, activities and children; activity
  heartbeats and retry policies; structured failures that cross SDKs.
- Memo, search attributes and headers; `Wf.upsertSearchAttributes`,
  `Wf.upsertMemo`.
- Typed workflow and activity definitions with lawful codecs
  (`Codec.json`, `Codec.jsonDefaults` for inputs that leave out fields with
  defaults).
- A worker over Temporal Core (workflow cache, eviction and replay,
  concurrent activities) and replay of recorded histories
  (`Temporal.replayHistory`, `replay-test`).
- A client: start, result, describe, list, count, signal, query, update,
  cancel, terminate, signal-with-start and update-with-start.
- Connections with TLS, mutual TLS and API keys (`ConnectionOptions`,
  `ConnectionOptions.fromEnv`), and a Temporal Cloud smoke test.
- Checks that run at build time: `#check_workflow_purity` (workflow code
  reaches no escape hatch such as `unsafe`, `implemented_by` or `sorry`) and
  `#check_workflow_api` (code outside the SDK does not take workflow programs
  apart).
- Proved interpreter properties (one command per step, consecutive sequence
  numbers, replay after eviction).
- Platforms: Linux x86-64 (CI), macOS x86-64 and arm64.

[Unreleased]: https://github.com/pklewing/lean-temporal-sdk/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/pklewing/lean-temporal-sdk/releases/tag/v0.3.0
