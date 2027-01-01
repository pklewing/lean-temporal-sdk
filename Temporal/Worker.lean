import Temporal.Bridge
import Temporal.Machine
import Temporal.PayloadCodec

/-!
# Worker

Polls Core for workflow activations (main thread) and activity tasks
(dedicated thread) and answers them. Each activity runs on its own thread, so
one worker runs several at once; Core hands out at most
`maxConcurrentActivities` at a time.
-/

namespace Temporal

/-- What a running activity attempt can see and do besides its input. -/
structure Activity.Context where
  activityType : String
  activityId : String
  workflowId : String
  /-- Attempt number, from 1. -/
  attempt : Nat
  /-- Whether this is a local activity (`Wf.executeLocalActivity`), run for a
  workflow on this worker; its heartbeats go nowhere. -/
  isLocal : Bool := false
  /-- Details of the last heartbeat of an earlier attempt (to resume from),
  empty on the first attempt. -/
  heartbeatDetails : Array Payload
  /-- Report progress (with details to resume from on a retry). Heartbeats
  keep an attempt with a heartbeat timeout alive, and they are how the
  activity learns that it is asked to stop: the server answers a heartbeat
  with the cancellation. A local activity's heartbeat does nothing (its
  cancellation arrives without one). -/
  heartbeat : Array Payload → IO Unit
  /-- Why the attempt is asked to stop (`CANCELLED`, `TIMED_OUT`,
  `WORKER_SHUTDOWN`, …), once it is; `none` until then. -/
  cancelReason : IO (Option String)

namespace Activity.Context

/-- A context for running an activity outside a worker (tests): no
heartbeats go anywhere, and no cancellation arrives. -/
def detached (activityType : String := "") : Activity.Context :=
  { activityType, activityId := "", workflowId := "", attempt := 1, heartbeatDetails := #[]
    heartbeat := fun _ => pure (), cancelReason := pure none }

/-- Whether the attempt has been asked to stop. -/
def isCancelled (ctx : Activity.Context) : IO Bool := return (← ctx.cancelReason).isSome

/-- Stop with a cancellation if the attempt has been asked to stop: returning
it reports the activity as cancelled. -/
def checkCancelled (ctx : Activity.Context) : ExceptT Failure IO Unit := do
  if let some reason ← ctx.cancelReason then
    throw (.canceled s!"activity {ctx.activityType} cancelled ({reason})")

end Activity.Context

/-- An activity as the worker runs it: ordinary IO code over raw payloads,
returning its result or a failure. Usually built from a typed definition with
`Activity.Definition.impl`, `implExcept` or `implWith`. -/
structure Activity where
  name : String
  run : Activity.Context → Array Payload → IO (Except Failure Payload)

/-- An IO error as a (retryable) application failure of type `IOError`. -/
def Failure.ofIOError (e : IO.Error) : Failure := .application (toString e) "IOError"

/-- Implement a typed activity that uses its context: heartbeats, and
cancellation (`ctx.checkCancelled`, which stops with a cancellation; after a
cancel request, ending with a cancellation reports the activity as cancelled).
Errors are `Failure`s as in `implExcept`. -/
def Activity.Definition.implWith {In Out : Type} (d : Activity.Definition In Out)
    (body : Activity.Context → In → ExceptT Failure IO Out) : Activity where
  name := d.name
  run ctx args := do
    match d.input.decode (inputPayload args) with
    | .error e =>
      return .error (.application s!"cannot decode input of activity {d.name}: {e}" "DecodeError" true)
    | .ok x =>
      try return (← (body ctx x).run).map d.output.encode
      catch e => return .error (Failure.ofIOError e)

/-- Implement a typed activity whose errors are `Failure`s: `throw
(.application "out of stock" "OutOfStock" (nonRetryable := true))` fails
the attempt with that failure, which Temporal retries unless it is
non-retryable. IO errors become retryable `IOError` failures. Input that does
not decode fails with a non-retryable `DecodeError` (retrying cannot help). -/
def Activity.Definition.implExcept {In Out : Type} (d : Activity.Definition In Out)
    (body : In → ExceptT Failure IO Out) : Activity :=
  d.implWith fun _ => body

/-- Implement a typed activity: decode the input, run `body`, encode its
result. An IO error fails the attempt (retryable, type `IOError`); see
`implExcept` for typed and non-retryable failures. -/
def Activity.Definition.impl {In Out : Type} (d : Activity.Definition In Out)
    (body : In → IO Out) : Activity :=
  d.implExcept fun x => liftM (body x)

/-- Worker deployment versioning: the worker runs version `buildId` of
deployment `deploymentName` and gets only the tasks the server routes to that
version; each workflow type says whether its runs stay on their version
(`Workflow.versioning`). Which version new runs start on is set on the server
(`temporal worker deployment set-current-version`). -/
structure DeploymentOptions where
  deploymentName : String
  buildId : String
  /-- Behavior of workflow types that give none. Leave it unspecified to make
  every workflow type choose: the worker then refuses to start otherwise. -/
  defaultBehavior : VersioningBehavior := .unspecified
  deriving Repr

def VersioningBehavior.toProto : VersioningBehavior → temporal.api.enums.v1.VersioningBehavior
  | .unspecified => .VERSIONING_BEHAVIOR_UNSPECIFIED
  | .pinned => .VERSIONING_BEHAVIOR_PINNED
  | .autoUpgrade => .VERSIONING_BEHAVIOR_AUTO_UPGRADE

/-- The bridge's code for a default behavior. -/
def VersioningBehavior.code : VersioningBehavior → UInt8
  | .unspecified => 0
  | .pinned => 1
  | .autoUpgrade => 2

/-- Workflow types without a versioning behavior under `d` (empty without a
default only if every type has one). -/
def DeploymentOptions.unversioned (d : DeploymentOptions) (workflows : Array Workflow) : List String :=
  if d.defaultBehavior != .unspecified then []
  else (workflows.filter (·.versioning == .unspecified)).toList.map (·.name)

structure WorkerOptions where
  /-- The server: address, TLS, API key. A plain address converts
  (`connection := "localhost:7233"`). -/
  connection : ConnectionOptions := {}
  «namespace» : String := "default"
  taskQueue : String
  identity : String := "lean-temporal-sdk-worker"
  /-- Identifies the worker's code when `deployment` is not set. -/
  buildId : String := "lean-temporal-sdk-0.3.0"
  /-- Worker deployment versioning; off by default. -/
  deployment : Option DeploymentOptions := none
  /-- Workflow runs kept in memory between tasks. With 0, every task replays
  the run's history from the start (correct, but slow). -/
  maxCachedWorkflows : Nat := 1000
  /-- Activities this worker runs at the same time, each on its own thread
  (at least 1). -/
  maxConcurrentActivities : Nat := 100
  /-- Payload codecs (encryption, compression), applied to every payload
the worker sends (encode, in list order) and receives (decode, in reverse
order); none by default. Search attributes and headers are not encoded. -/
  codecs : List PayloadCodec := []
  /-- Print each activation and command summary to stderr. -/
  verbose : Bool := false

private def liftProto {α : Type} (what : String) : Except Protobuf.Encoding.ProtoError α → IO α
  | .ok a => pure a
  | .error e => throw (IO.userError s!"protobuf {what}: {repr e}")

/-- An activity task as the activity sees it: its payloads decoded with the
worker's codecs. -/
private def decodeActivityStart (opts : WorkerOptions) (s : coresdk.activity_task.Start) :
    IO coresdk.activity_task.Start :=
  PayloadCodec.decodeValue opts.codecs s

/-- The result reported to Core. After a cancel request, a cancellation
reports the activity as cancelled; otherwise it is a failure like any other. -/
private def activityResult (cancelRequested : Bool) (r : Except Failure Payload) :
    coresdk.activity_result.ActivityExecutionResult :=
  match r with
  | .ok p => { status := some (.completed { result := some p }) }
  | .error f =>
    if cancelRequested && f.isCanceled then { status := some (.cancelled { failure := some f.toProto }) }
    else { status := some (.failed { failure := some f.toProto }) }

private def cancelReasonName : coresdk.activity_task.ActivityCancelReason → String
  | .NOT_FOUND => "NOT_FOUND"
  | .CANCELLED => "CANCELLED"
  | .TIMED_OUT => "TIMED_OUT"
  | .WORKER_SHUTDOWN => "WORKER_SHUTDOWN"
  | .PAUSED => "PAUSED"
  | .RESET => "RESET"
  | _ => "UNKNOWN"

/-- Run one activity task whose payloads are decoded. -/
private def runDecodedActivity (w : Bridge.Worker) (acts : Array Activity) (opts : WorkerOptions)
    (task : coresdk.activity_task.ActivityTask) (s : coresdk.activity_task.Start)
    (cancel : IO.Ref (Option String)) : IO Unit := do
  if opts.verbose then
    IO.eprintln s!"[activity] start {s.activity_type} id={s.activity_id}{if s.is_local then " (local)" else ""}"
  let ctx : Activity.Context :=
    { activityType := s.activity_type
      activityId := s.activity_id
      workflowId := (s.workflow_execution.map (·.workflow_id)).getD ""
      attempt := s.attempt.toNat
      isLocal := s.is_local
      heartbeatDetails := s.heartbeat_details
      heartbeat := fun details => do
        if s.is_local then return
        let hb : coresdk.ActivityHeartbeat := { task_token := task.task_token, details }
        let hb ← PayloadCodec.encodeValue opts.codecs hb
        w.recordActivityHeartbeat (← liftProto "encode ActivityHeartbeat" (Protobuf.encode hb))
      cancelReason := cancel.get }
  let result ← match acts.find? (·.name == s.activity_type) with
    | none => pure (.error (.application s!"unknown activity type {s.activity_type}" "NotFoundError"))
    | some a => (a.run ctx s.input).catchExceptions (fun e => pure (.error (Failure.ofIOError e)))
  let requested := (← cancel.get).isSome
  if opts.verbose && requested then
    IO.eprintln s!"[activity] {s.activity_type} id={s.activity_id} was asked to stop; \
      reporting {match result with | .ok _ => "completed" | .error f => if f.isCanceled then "cancelled" else "failed"}"
  let completion : coresdk.ActivityTaskCompletion :=
    { task_token := task.task_token, result := some (activityResult requested result) }
  -- A result the codecs cannot encode fails the attempt (Temporal retries it).
  let completion ← (PayloadCodec.encodeValue opts.codecs completion).catchExceptions fun e =>
    pure { completion with result := some (activityResult false (.error
      (.application s!"cannot encode result of activity {s.activity_type}: {e}" "PayloadCodecError"))) }
  w.completeActivityTask (← liftProto "encode ActivityTaskCompletion" (Protobuf.encode completion))

/-- Run one activity task and report its result to Core. `cancel` holds the
reason once the attempt is asked to stop. -/
private def runActivity (w : Bridge.Worker) (acts : Array Activity) (opts : WorkerOptions)
    (task : coresdk.activity_task.ActivityTask) (s : coresdk.activity_task.Start)
    (cancel : IO.Ref (Option String)) : IO Unit := do
  match ← (decodeActivityStart opts s).toBaseIO with
  | .error e =>
    -- Payloads the codecs cannot decode fail the attempt (Temporal retries it).
    let completion : coresdk.ActivityTaskCompletion :=
      { task_token := task.task_token, result := some (activityResult false (.error
          (.application s!"cannot decode input of activity {s.activity_type}: {e}" "PayloadCodecError"))) }
    w.completeActivityTask (← liftProto "encode ActivityTaskCompletion" (Protobuf.encode completion))
  | .ok s => runDecodedActivity w acts opts task s cancel

/-- A running activity attempt: its task token, its cancellation reason, its thread. -/
private structure Running where
  token : ByteArray
  cancel : IO.Ref (Option String)
  task : Task (Except IO.Error Unit)

/-- Poll activity tasks and run each on its own thread; a cancellation sets
the attempt's reason (seen through its context) and cancels its Lean task
(`IO.checkCanceled`). Returns after shutdown, once the running ones have
finished. -/
private partial def activityLoop (w : Bridge.Worker) (acts : Array Activity) (opts : WorkerOptions)
    (running : List Running) : IO Unit := do
  match ← w.pollActivityTask with
  | none =>
    for r in running do IO.ofExcept (← IO.wait r.task)
  | some bytes =>
    let task ← liftProto "decode ActivityTask" (Protobuf.decodeThe coresdk.activity_task.ActivityTask bytes)
    -- Forget finished activities, but surface their errors (failing to report
    -- a result to Core).
    let mut still := []
    for r in running do
      if ← IO.hasFinished r.task then IO.ofExcept (← IO.wait r.task) else still := r :: still
    match task.variant with
    | some (.start s) =>
      let cancel ← IO.mkRef none
      let t ← IO.asTask (prio := .dedicated) (runActivity w acts opts task s cancel)
      activityLoop w acts opts ({ token := task.task_token, cancel, task := t } :: still)
    | some (.cancel c) =>
      match still.find? (·.token == task.task_token) with
      | some r =>
        let reason := cancelReasonName c.reason
        if opts.verbose then IO.eprintln s!"[activity] cancel requested ({reason})"
        r.cancel.set (some reason)
        IO.cancel r.task
      | none => pure ()
      activityLoop w acts opts still
    | none => activityLoop w acts opts still

private def commandSummary (c : coresdk.workflow_commands.WorkflowCommand) : String :=
  match c.variant with
  | some (.start_timer t) => s!"start_timer#{t.seq}"
  | some (.schedule_activity a) => s!"schedule_activity#{a.seq}({a.activity_type})"
  | some (.complete_workflow_execution _) => "complete"
  | some (.cancel_workflow_execution _) => "cancelled"
  | some (.cancel_timer t) => s!"cancel_timer#{t.seq}"
  | some (.request_cancel_activity a) => s!"cancel_activity#{a.seq}"
  | some (.cancel_child_workflow_execution c) => s!"cancel_child#{c.child_workflow_seq}"
  | some (.fail_workflow_execution f) => s!"fail({(f.failure.map (·.«message»)).getD ""})"
  | some (.start_child_workflow_execution c) => s!"start_child#{c.seq}({c.workflow_type})"
  | some (.respond_to_query _) => "query_answer"
  | some (.update_response u) => match u.response with
    | some (.accepted _) => "update_accepted"
    | some (.rejected _) => "update_rejected"
    | some (.completed _) => "update_completed"
    | none => "update_response"
  | _ => "other"

private def jobSummary (j : coresdk.workflow_activation.WorkflowActivationJob) : String :=
  match j.variant with
  | some (.initialize_workflow _) => "initialize"
  | some (.fire_timer t) => s!"fire_timer#{t.seq}"
  | some (.resolve_activity r) => s!"resolve_activity#{r.seq}"
  | some (.resolve_child_workflow_execution_start r) => s!"child_started#{r.seq}"
  | some (.resolve_child_workflow_execution r) => s!"child_resolved#{r.seq}"
  | some (.signal_workflow sg) => s!"signal({sg.signal_name})"
  | some (.query_workflow q) => s!"query({q.query_type})"
  | some (.do_update u) => s!"update({u.name})"
  | some (.update_random_seed _) => "update_random_seed"
  | some (.cancel_workflow _) => "cancel_workflow"
  | some (.remove_from_cache _) => "remove_from_cache"
  | _ => "other"

/-- The workflow type an activation starts (replays from the start), if any. -/
def startedType (act : coresdk.workflow_activation.WorkflowActivation) : Option String :=
  act.jobs.findSome? fun j => match j.variant with
    | some (.initialize_workflow i) => some i.workflow_type
    | _ => none

/-- Under deployment versioning, report the run's versioning behavior with a
successful completion. -/
def withVersioning (opts : WorkerOptions) (b : VersioningBehavior)
    (c : coresdk.workflow_completion.WorkflowActivationCompletion) :
    coresdk.workflow_completion.WorkflowActivationCompletion :=
  match opts.deployment, c.status with
  | some _, some (.successful s) => { c with status := some (.successful { s with versioning_behavior := b.toProto }) }
  | _, _ => c

/-- A completion that fails the activation with `msg` (Core retries it as a
workflow task failure). -/
def failedCompletion (act : coresdk.workflow_activation.WorkflowActivation) (msg : String) :
    coresdk.workflow_completion.WorkflowActivationCompletion :=
  { run_id := act.run_id, status := some (.failed { failure := some (Machine.applicationFailure msg) }) }

open Protobuf.Reflection (messageDescriptor) in
/-- An activation as Core sends it (encoded), with its payloads decoded by
`codecs`; the error, if they cannot be decoded (the activation then has its
payloads as they came). -/
def decodeActivation (codecs : List PayloadCodec) (bytes : ByteArray) :
    IO (coresdk.workflow_activation.WorkflowActivation × Option String) := do
  let decoded ← (PayloadCodec.decodeMessage codecs
    (messageDescriptor coresdk.workflow_activation.WorkflowActivation) bytes).toBaseIO
  let act ← liftProto "decode WorkflowActivation"
    (Protobuf.decodeThe coresdk.workflow_activation.WorkflowActivation (decoded.toOption.getD bytes))
  return (act, match decoded with | .ok _ => none | .error e => some s!"cannot decode payloads of the activation: {e}")

open Protobuf.Reflection (messageDescriptor) in
/-- A completion encoded for Core, its payloads encoded by `codecs`. If they
cannot be encoded, a completion that fails the activation instead, and
`false`: the run's state is then to be dropped. -/
def encodeCompletion (codecs : List PayloadCodec) (act : coresdk.workflow_activation.WorkflowActivation)
    (c : coresdk.workflow_completion.WorkflowActivationCompletion) :
    IO (coresdk.workflow_completion.WorkflowActivationCompletion × ByteArray × Bool) := do
  let out ← liftProto "encode WorkflowActivationCompletion" (Protobuf.encode c)
  match ← (PayloadCodec.encodeMessage codecs
      (messageDescriptor coresdk.workflow_completion.WorkflowActivationCompletion) out).toBaseIO with
  | .ok out => return (c, out, true)
  | .error e =>
    let f := failedCompletion act s!"cannot encode payloads of the completion: {e}"
    return (f, ← liftProto "encode WorkflowActivationCompletion" (Protobuf.encode f), false)

/-- `cache` holds the runs kept between tasks, `behaviors` their workflow
types' versioning behaviors (known from the activation that started them). -/
private partial def workflowLoop (w : Bridge.Worker) (env : Machine.Env) (opts : WorkerOptions)
    (cache : Std.HashMap String Machine.RunState)
    (behaviors : Std.HashMap String VersioningBehavior) : IO Unit := do
  match ← w.pollWorkflowActivation with
  | none => pure ()
  | some bytes =>
    -- A run's versioning behavior is known from the activation that started it.
    let withStarted (act : coresdk.workflow_activation.WorkflowActivation) := match startedType act with
      | some t => behaviors.insert act.run_id
          ((env.workflows.find? (·.name == t)).map (·.versioning) |>.getD .unspecified)
      | none => behaviors
    let (act, err) ← decodeActivation opts.codecs bytes
    let (st, completion) := match err with
      | none => Machine.activate env cache[act.run_id]? act
      | some e => (none, failedCompletion act e)
    let completion := withVersioning opts ((withStarted act)[act.run_id]?.getD .unspecified) completion
    let (completion, out, encoded) ← encodeCompletion opts.codecs act completion
    let st := if encoded then st else none
    let behaviors := withStarted act
    if opts.verbose then
      let cmds := match completion.status with
        | some (.successful s) => s.commands.map commandSummary |>.toList
        | some (.failed f) =>
          [s!"FAILED: {(f.failure.map temporal.api.failure.v1.Failure.«message»).getD ""}"]
        | none => []
      IO.eprintln s!"[workflow] run={act.run_id} replaying={act.is_replaying} jobs={act.jobs.toList.map jobSummary} -> {cmds}"
    w.completeWorkflowActivation out
    let (cache, behaviors) := match st with
      | some s => (cache.insert act.run_id s, behaviors)
      | none => (cache.erase act.run_id, behaviors.erase act.run_id)
    workflowLoop w env opts cache behaviors

/-- Run a worker until shutdown. -/
def runWorker (opts : WorkerOptions) (workflows : Array Workflow) (activities : Array Activity) :
    IO Unit := do
  if let some d := opts.deployment then
    let missing := d.unversioned workflows
    unless missing.isEmpty do
      throw (IO.userError s!"deployment versioning: workflow types without a versioning behavior \
        (set Workflow.versioning or DeploymentOptions.defaultBehavior): {missing}")
  let (deploymentName, buildId, defaultBehavior) := match opts.deployment with
    | some d => (d.deploymentName, d.buildId, d.defaultBehavior.code)
    | none => ("", opts.buildId, 0)
  let w ← Bridge.Worker.new opts.connection opts.namespace opts.taskQueue opts.identity deploymentName
    buildId defaultBehavior opts.maxCachedWorkflows.toUInt32 (max 1 opts.maxConcurrentActivities).toUInt32
  let version := match opts.deployment with
    | some d => s!" deployment={d.deploymentName} build_id={d.buildId}"
    | none => ""
  IO.eprintln s!"worker started: {opts.connection} namespace={opts.namespace} task_queue={opts.taskQueue}{version}"
  let acts ← IO.asTask (prio := .dedicated) (activityLoop w activities opts [])
  workflowLoop w { workflows, taskQueue := opts.taskQueue, «namespace» := opts.namespace } opts ∅ ∅
  IO.ofExcept acts.get

end Temporal
