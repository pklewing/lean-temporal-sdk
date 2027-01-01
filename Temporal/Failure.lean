import Temporal.Payload

/-!
# Failures

Temporal passes errors between workflows, activities and SDKs as structured
`temporal.api.failure.v1.Failure` values: a message, a kind with its own
fields (application error with a type and retryability, activity failure,
child workflow failure, timeout, cancellation, ...), and a cause. Every SDK
maps its exceptions to and from this shape, so a Python `ApplicationError`
reaches a Lean workflow with its type, details and retryability intact, and
the other way round.

`Failure` is the Lean side: the kinds and fields an SDK user works with.
`Failure.toProto` and `Failure.ofProto` convert, and `ofProto_toProto`
proves that nothing a `Failure` holds is lost on the way through the wire
type. Fields the wire type has beyond these (event ids, identities) are
dropped by `ofProto`.

Failures whose message and stack trace are encoded into `encoded_attributes`
(the other SDKs' `encode_common_attributes` option, used with payload
encryption) are read back if the attributes are plain JSON.
-/

namespace Temporal

open temporal.api.enums.v1 (RetryState TimeoutType)

/-- What kind of failure it is, with the fields of that kind. -/
inductive FailureInfo where
  /-- An error raised by workflow or activity code. `type` names the error
  (e.g. the exception class in other SDKs); a non-retryable failure is not
  retried whatever the retry policy says. -/
  | application (type : String) (nonRetryable : Bool) (details : Array Payload)
  /-- An activity failed; the cause says why (the activity's own error, a
  timeout, a cancellation). -/
  | activity (activityType activityId : String) (retryState : RetryState)
  /-- A child workflow failed; the cause says why. -/
  | childWorkflow (workflowType workflowId runId : String) (retryState : RetryState)
  /-- A timeout expired. -/
  | timeout (timeoutType : TimeoutType)
  /-- The operation was cancelled. -/
  | canceled (details : Array Payload)
  /-- The workflow was terminated. -/
  | terminated
  /-- The server failed the operation. -/
  | server (nonRetryable : Bool)
  /-- A kind this SDK does not model (reset, Nexus) or none at all. -/
  | other

/-- A failure: message, kind, and the failure that caused it. -/
structure Failure where
  msg : String
  info : FailureInfo := .other
  cause : Option Failure := none
  /-- Where it came from: `"LeanSDK"` here, `"PythonSDK"`, `"GoSDK"`, ... -/
  source : String := "LeanSDK"
  stackTrace : String := ""

namespace Failure

/-- An application failure raised by Lean code. -/
def application (msg : String) (type : String := "") (nonRetryable : Bool := false)
    (details : Array Payload := #[]) (cause : Option Failure := none) : Failure :=
  { msg, info := .application type nonRetryable details, cause }

/-- The failure's message followed by its causes', each with its type if it
has one: `Activity task failed: ValueError: bad input`. -/
def text : Failure → String
  | { msg, info, cause, .. } =>
    let own := match info with
      | .application type _ _ => if type.isEmpty then msg else s!"{type}: {msg}"
      | _ => msg
    match cause with
    | some c => if own.isEmpty then text c else s!"{own}: {text c}"
    | none => own

instance : ToString Failure := ⟨text⟩

/-- The application failure in the cause chain, if any: the error the
user's code raised, under the activity or child workflow failure that
wraps it. -/
def applicationCause? : Failure → Option Failure
  | f@{ info := .application .., .. } => some f
  | { cause := some c, .. } => applicationCause? c
  | _ => none

/-- A cancellation: what an operation's outcome is when it was cancelled,
and what a workflow ends with to close as Canceled. -/
def canceled (msg : String := "canceled") (details : Array Payload := #[]) : Failure :=
  { msg, info := .canceled details }

/-- Whether the failure is a cancellation, or wraps one (an activity or child
workflow failure whose cause was cancelled). -/
def isCanceled : Failure → Bool
  | { info := .canceled _, .. } => true
  | { cause := some c, .. } => isCanceled c
  | _ => false

/-- Whether Temporal must not retry it: a non-retryable application or
server failure. -/
def nonRetryable (f : Failure) : Bool :=
  match f.info with
  | .application _ n _ | .server n => n
  | _ => false

open temporal.api.failure.v1 in
def infoToProto : FailureInfo → Option Failure.failure_info_Type
  | .application type nonRetryable details =>
    some (.application_failure_info
      { «type» := type
        non_retryable := nonRetryable
        details := some { payloads := details } })
  | .activity activityType activityId retryState =>
    some (.activity_failure_info
      { activity_type := some { name := activityType }
        activity_id := activityId
        retry_state := retryState })
  | .childWorkflow workflowType workflowId runId retryState =>
    some (.child_workflow_execution_failure_info
      { workflow_type := some { name := workflowType }
        workflow_execution := some { workflow_id := workflowId, run_id := runId }
        retry_state := retryState })
  | .timeout timeoutType => some (.timeout_failure_info { timeout_type := timeoutType })
  | .canceled details =>
    some (.canceled_failure_info { details := some { payloads := details } })
  | .terminated => some (.terminated_failure_info {})
  | .server nonRetryable => some (.server_failure_info { non_retryable := nonRetryable })
  | .other => none

open temporal.api.failure.v1 in
def infoOfProto : Option Failure.failure_info_Type → FailureInfo
  | some (.application_failure_info a) =>
    .application a.«type» a.non_retryable ((a.details.map (·.payloads)).getD #[])
  | some (.activity_failure_info a) =>
    .activity ((a.activity_type.map (·.name)).getD "") a.activity_id a.retry_state
  | some (.child_workflow_execution_failure_info c) =>
    .childWorkflow ((c.workflow_type.map (·.name)).getD "")
      ((c.workflow_execution.map (·.workflow_id)).getD "") ((c.workflow_execution.map (·.run_id)).getD "")
      c.retry_state
  | some (.timeout_failure_info t) => .timeout t.timeout_type
  | some (.canceled_failure_info c) => .canceled ((c.details.map (·.payloads)).getD #[])
  | some (.terminated_failure_info _) => .terminated
  | some (.server_failure_info s) => .server s.non_retryable
  | _ => .other

/-- To the wire type. -/
def toProto : Failure → temporal.api.failure.v1.Failure
  | { msg, info, cause, source, stackTrace } =>
    { «message» := msg
      source := source
      stack_trace := stackTrace
      failure_info := infoToProto info
      cause := match cause with
        | some c => some (toProto c)
        | none => none }

/-- Message and stack trace from `encoded_attributes`, if they are a plain
JSON object (as the other SDKs write them). -/
def decodeAttributes (p : Payload) : Option (String × String) := do
  let j ← p.toJson.toOption
  let m ← (j.getObjValAs? String "message").toOption
  return (m, (j.getObjValAs? String "stack_trace").toOption.getD "")

/-- From the wire type. -/
def ofProto : temporal.api.failure.v1.Failure → Failure
  | { «message», source, stack_trace, encoded_attributes, cause, failure_info, .. } =>
    let (msg, stackTrace) := match encoded_attributes.bind decodeAttributes with
      | some attrs => attrs
      | none => («message», stack_trace)
    { msg := msg
      info := infoOfProto failure_info
      source := source
      stackTrace := stackTrace
      cause := match cause with
        | some c => some (ofProto c)
        | none => none }

theorem infoOfProto_infoToProto (i : FailureInfo) : infoOfProto (infoToProto i) = i := by
  cases i <;> rfl

/-- **Nothing a `Failure` holds is lost on the wire**: converting to the
wire type and back gives the same failure, causes included. -/
theorem ofProto_toProto (f : Failure) : ofProto (toProto f) = f := by
  match f with
  | { msg, info, cause, source, stackTrace } =>
    cases cause with
    | none => simp [toProto, ofProto, infoOfProto_infoToProto]
    | some c =>
      have := ofProto_toProto c
      simp [toProto, ofProto, infoOfProto_infoToProto, this]

end Failure

end Temporal
