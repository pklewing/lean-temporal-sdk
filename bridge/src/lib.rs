//! Blocking C ABI over Temporal Core SDK.
//!
//! Every call blocks the calling (Lean) thread until Core's future completes.
//! Messages cross the boundary as protobuf-encoded bytes, exactly as in the
//! official language SDKs; the Lean side owns all workflow and activity logic.
//!
//! Return codes: 0 = ok, 1 = shut down, 2 = error (message in `out`).
//!
//! # Safety
//!
//! Every exported function takes raw pointers from C and is therefore
//! `unsafe extern "C"`; the only caller is the Lean FFI glue in
//! `c/lean_glue.c`. The contract for all of them:
//! - string arguments are null or valid NUL-terminated C strings;
//! - a `ptr`/`len` pair points to `len` readable bytes, and the pointer is
//!   non-null even when `len` is 0;
//! - `out`/`err` are null or valid for writing one `LtbBytes`;
//! - worker and client handles come from the matching `ltb_*_new` call
//!   and are not used after `ltb_worker_free`/`ltb_client_free`.

use prost::Message;
use std::{
    ffi::{CStr, c_char},
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{Arc, OnceLock},
};
use temporalio_client::{
    ClientTlsOptions, Connection, ConnectionOptions, TlsOptions, tonic::IntoRequest,
};
use temporalio_common::{
    protos::{
        coresdk::{
            ActivityHeartbeat, ActivityTaskCompletion,
            workflow_completion::WorkflowActivationCompletion,
        },
        temporal::api::{
            enums::v1::EventType,
            history::v1::History,
            workflowservice::v1::{
                CountWorkflowExecutionsRequest, DescribeWorkflowExecutionRequest,
                ExecuteMultiOperationRequest, GetWorkflowExecutionHistoryRequest,
                ListWorkflowExecutionsRequest, PollWorkflowExecutionUpdateRequest,
                QueryWorkflowRequest, RequestCancelWorkflowExecutionRequest,
                SignalWithStartWorkflowExecutionRequest, SignalWorkflowExecutionRequest,
                StartWorkflowExecutionRequest, TerminateWorkflowExecutionRequest,
                UpdateWorkflowExecutionRequest,
            },
        },
    },
    worker::{
        VersioningBehavior, WorkerDeploymentOptions, WorkerDeploymentVersion, WorkerTaskTypes,
    },
};
use temporalio_sdk_core::{
    CoreRuntime, PollError, RuntimeOptions, TokioRuntimeBuilder, Url, Worker, WorkerConfig,
    WorkerVersioningStrategy, init_replay_worker, init_worker,
    replay::{HistoryForReplay, ReplayWorkerInput},
};

pub const LTB_OK: i32 = 0;
pub const LTB_SHUTDOWN: i32 = 1;
pub const LTB_ERROR: i32 = 2;

/// Bytes owned by Rust; release with `ltb_bytes_free`.
#[repr(C)]
pub struct LtbBytes {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

impl LtbBytes {
    fn empty() -> Self {
        LtbBytes {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        }
    }
    fn from_vec(v: Vec<u8>) -> Self {
        let mut v = std::mem::ManuallyDrop::new(v);
        LtbBytes {
            ptr: v.as_mut_ptr(),
            len: v.len(),
            cap: v.capacity(),
        }
    }
}

fn set_out(out: *mut LtbBytes, v: Vec<u8>) {
    if !out.is_null() {
        unsafe { *out = LtbBytes::from_vec(v) };
    }
}

fn set_err(out: *mut LtbBytes, msg: impl std::fmt::Display) -> i32 {
    set_out(out, msg.to_string().into_bytes());
    LTB_ERROR
}

/// # Safety
/// `b` comes from this library (an `out` or `err` value) and is freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_bytes_free(b: LtbBytes) {
    if !b.ptr.is_null() {
        unsafe { drop(Vec::from_raw_parts(b.ptr, b.len, b.cap)) };
    }
}

/// One Core runtime (tokio + telemetry) per process.
fn runtime() -> &'static CoreRuntime {
    static RT: OnceLock<CoreRuntime> = OnceLock::new();
    RT.get_or_init(|| {
        CoreRuntime::new(RuntimeOptions::default(), TokioRuntimeBuilder::default())
            .expect("failed to start Temporal Core runtime")
    })
}

pub struct LtbWorker {
    core: Arc<Worker>,
}

fn cstr(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string".into());
    }
    unsafe { CStr::from_ptr(p) }
        .to_str()
        .map(str::to_owned)
        .map_err(|e| e.to_string())
}

fn guarded<T>(out: *mut LtbBytes, f: impl FnOnce() -> Result<T, String>) -> Result<T, i32> {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(v)) => Ok(v),
        Ok(Err(e)) => Err(set_err(out, e)),
        Err(_) => Err(set_err(out, "panic in Temporal Core bridge")),
    }
}

/// TLS and API key for a connection, as passed over the C ABI: `tls` 1 turns
/// TLS on; empty strings are unset. Never logged or put into an error.
struct Security {
    tls: bool,
    ca: String,
    server_name: String,
    cert: String,
    key: String,
    api_key: String,
}

impl Security {
    fn read(
        tls: u8,
        ca: *const c_char,
        server_name: *const c_char,
        cert: *const c_char,
        key: *const c_char,
        api_key: *const c_char,
    ) -> Result<Self, String> {
        Ok(Security {
            tls: tls != 0,
            ca: cstr(ca)?,
            server_name: cstr(server_name)?,
            cert: cstr(cert)?,
            key: cstr(key)?,
            api_key: cstr(api_key)?,
        })
    }
}

fn non_empty(s: String) -> Option<String> {
    if s.is_empty() { None } else { Some(s) }
}

/// Connect to the server at `target` (e.g. `http://localhost:7233`).
fn connect(target: &str, identity: String, sec: Security) -> Result<Connection, String> {
    let url = Url::parse(target).map_err(|e| format!("invalid target {target}: {e}"))?;
    let tls = if sec.tls {
        let client_tls_options = match (non_empty(sec.cert), non_empty(sec.key)) {
            (Some(cert), Some(key)) => Some(
                ClientTlsOptions::builder()
                    .client_cert(cert.into_bytes())
                    .client_private_key(key.into_bytes())
                    .build(),
            ),
            (None, None) => None,
            _ => return Err("mutual TLS needs both a client certificate and its key".into()),
        };
        Some(
            TlsOptions::builder()
                .maybe_server_root_ca_cert(non_empty(sec.ca).map(String::into_bytes))
                .maybe_domain(non_empty(sec.server_name))
                .maybe_client_tls_options(client_tls_options)
                .build(),
        )
    } else {
        None
    };
    let opts = ConnectionOptions::new(url)
        .identity(identity)
        .client_name("temporal-lean")
        .client_version(env!("CARGO_PKG_VERSION"))
        .maybe_tls_options(tls)
        .maybe_api_key(non_empty(sec.api_key))
        .build();
    runtime()
        .tokio_handle()
        .block_on(Connection::connect(opts))
        .map_err(|e| format!("connection failed: {e}"))
}

/// Worker deployment versioning: off for an empty `deployment_name` (the build
/// id then only identifies the worker), else on for version
/// `deployment_name`/`build_id` with default behavior `default_behavior`
/// (0 none, 1 pinned, 2 auto-upgrade) for workflows that report none.
fn versioning_strategy(
    deployment_name: String,
    build_id: String,
    default_behavior: u8,
) -> Result<WorkerVersioningStrategy, String> {
    if deployment_name.is_empty() {
        return Ok(WorkerVersioningStrategy::None { build_id });
    }
    let behavior = match default_behavior {
        0 => None,
        1 => Some(VersioningBehavior::Pinned),
        2 => Some(VersioningBehavior::AutoUpgrade),
        b => return Err(format!("unknown versioning behavior {b}")),
    };
    let version = WorkerDeploymentVersion::builder()
        .deployment_name(deployment_name)
        .build_id(build_id)
        .build();
    Ok(WorkerVersioningStrategy::WorkerDeploymentBased(
        WorkerDeploymentOptions::new(version)
            .use_worker_versioning(true)
            .maybe_default_versioning_behavior(behavior)
            .build(),
    ))
}

/// Connect to the server and create a worker polling workflows and activities
/// on `task_queue`; see `versioning_strategy` for `deployment_name`,
/// `build_id` and `default_behavior`. On error returns null and writes the
/// message to `err`.
///
/// # Safety
/// See the crate's safety contract.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_worker_new(
    target: *const c_char,
    namespace: *const c_char,
    task_queue: *const c_char,
    identity: *const c_char,
    deployment_name: *const c_char,
    build_id: *const c_char,
    default_behavior: u8,
    max_cached_workflows: u32,
    max_outstanding_activities: u32,
    tls: u8,
    ca: *const c_char,
    server_name: *const c_char,
    cert: *const c_char,
    key: *const c_char,
    api_key: *const c_char,
    err: *mut LtbBytes,
) -> *mut LtbWorker {
    let res = guarded(err, || {
        let target = cstr(target)?;
        let namespace = cstr(namespace)?;
        let task_queue = cstr(task_queue)?;
        let identity = cstr(identity)?;
        let strategy =
            versioning_strategy(cstr(deployment_name)?, cstr(build_id)?, default_behavior)?;
        let rt = runtime();
        let sec = Security::read(tls, ca, server_name, cert, key, api_key)?;
        let connection = connect(&target, identity, sec)?;
        let config = WorkerConfig::builder()
            .namespace(namespace)
            .task_queue(task_queue)
            .versioning_strategy(strategy)
            .task_types(WorkerTaskTypes::all())
            .max_cached_workflows(max_cached_workflows as usize)
            .max_outstanding_activities(max_outstanding_activities as usize)
            .build()
            .map_err(|e| format!("invalid worker config: {e}"))?;
        let _guard = rt.tokio_handle().enter();
        let worker =
            init_worker(rt, config, connection).map_err(|e| format!("worker start failed: {e}"))?;
        Ok(Box::into_raw(Box::new(LtbWorker {
            core: Arc::new(worker),
        })))
    });
    res.unwrap_or(std::ptr::null_mut())
}

/// Create a replay worker for one recorded run: `history` is an encoded
/// `temporal.api.history.v1.History`. It serves that history as workflow
/// activations (no server involved) and shuts down when the run has been
/// replayed. Mismatching commands show up as an eviction with reason
/// `NONDETERMINISM`. On error returns null and writes the message to `err`.
///
/// # Safety
/// See the crate's safety contract; `history_ptr`/`history_len` as a `ptr`/`len` pair.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_replay_worker_new(
    task_queue: *const c_char,
    workflow_id: *const c_char,
    history_ptr: *const u8,
    history_len: usize,
    err: *mut LtbBytes,
) -> *mut LtbWorker {
    let res = guarded(err, || {
        let task_queue = cstr(task_queue)?;
        let workflow_id = cstr(workflow_id)?;
        let bytes = unsafe { std::slice::from_raw_parts(history_ptr, history_len) };
        let history = History::decode(bytes).map_err(|e| format!("history decode failed: {e}"))?;
        // Core panics in a background task on such histories; reject them here.
        if history.events.first().map(|e| e.event_type)
            != Some(EventType::WorkflowExecutionStarted as i32)
        {
            return Err("history does not start with WorkflowExecutionStarted".into());
        }
        let config = WorkerConfig::builder()
            .namespace("default")
            .task_queue(task_queue)
            .versioning_strategy(WorkerVersioningStrategy::None {
                build_id: "lean-temporal-sdk-replay".to_owned(),
            })
            .task_types(WorkerTaskTypes::workflow_only())
            .max_cached_workflows(1usize)
            .build()
            .map_err(|e| format!("invalid replay worker config: {e}"))?;
        let histories = tokio_stream::iter([HistoryForReplay::new(history, workflow_id)]);
        let _guard = runtime().tokio_handle().enter();
        let worker = init_replay_worker(ReplayWorkerInput::new(config, histories))
            .map_err(|e| format!("replay worker start failed: {e}"))?;
        Ok(Box::into_raw(Box::new(LtbWorker {
            core: Arc::new(worker),
        })))
    });
    res.unwrap_or(std::ptr::null_mut())
}

/// A connection to the server for client calls (WorkflowService).
pub struct LtbClient {
    connection: Connection,
}

/// Connect a client to `target`. On error returns null and writes the
/// message to `err`.
///
/// # Safety
/// See the crate's safety contract.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_client_new(
    target: *const c_char,
    identity: *const c_char,
    tls: u8,
    ca: *const c_char,
    server_name: *const c_char,
    cert: *const c_char,
    key: *const c_char,
    api_key: *const c_char,
    err: *mut LtbBytes,
) -> *mut LtbClient {
    guarded(err, || {
        let sec = Security::read(tls, ca, server_name, cert, key, api_key)?;
        let connection = connect(&cstr(target)?, cstr(identity)?, sec)?;
        Ok(Box::into_raw(Box::new(LtbClient { connection })))
    })
    .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// `c` is null or a live client from `ltb_client_new`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_client_free(c: *mut LtbClient) {
    if !c.is_null() {
        unsafe { drop(Box::from_raw(c)) };
    }
}

/// Call the WorkflowService method `rpc` with an encoded request and write
/// the outcome to `out`: a status byte, then the encoded response (status 0)
/// or, for an error (status = the gRPC code), the message's length (u32,
/// little endian), the message and the status details as sent (an encoded
/// `google.rpc.Status`, empty if none). Retries and long-poll
/// timeouts are the connection's (as in every Core-based SDK). Only the
/// methods below are served; requests are built and responses read in Lean.
///
/// # Safety
/// See the crate's safety contract; `c` is a live client, `request_ptr`/`request_len` a `ptr`/`len` pair.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_client_call(
    c: *mut LtbClient,
    rpc: *const c_char,
    request_ptr: *const u8,
    request_len: usize,
    out: *mut LtbBytes,
) -> i32 {
    guarded(out, || {
        let rpc = cstr(rpc)?;
        let bytes = unsafe { std::slice::from_raw_parts(request_ptr, request_len) };
        let mut svc = unsafe { &*c }.connection.workflow_service();
        macro_rules! call {
            ($method:ident, $request:ty) => {{
                let request = <$request>::decode(bytes)
                    .map_err(|e| format!("{rpc}: request decode failed: {e}"))?;
                match runtime()
                    .tokio_handle()
                    .block_on(svc.$method(request.into_request()))
                {
                    Ok(response) => {
                        let mut v = vec![0u8];
                        response
                            .into_inner()
                            .encode(&mut v)
                            .map_err(|e| e.to_string())?;
                        v
                    }
                    Err(status) => {
                        let mut v = vec![status.code() as u8];
                        let msg = status.message().as_bytes();
                        v.extend_from_slice(&(msg.len() as u32).to_le_bytes());
                        v.extend_from_slice(msg);
                        v.extend_from_slice(status.details());
                        v
                    }
                }
            }};
        }
        let v = match rpc.as_str() {
            "StartWorkflowExecution" => {
                call!(start_workflow_execution, StartWorkflowExecutionRequest)
            }
            "GetWorkflowExecutionHistory" => {
                call!(
                    get_workflow_execution_history,
                    GetWorkflowExecutionHistoryRequest
                )
            }
            "DescribeWorkflowExecution" => {
                call!(
                    describe_workflow_execution,
                    DescribeWorkflowExecutionRequest
                )
            }
            "RequestCancelWorkflowExecution" => {
                call!(
                    request_cancel_workflow_execution,
                    RequestCancelWorkflowExecutionRequest
                )
            }
            "TerminateWorkflowExecution" => {
                call!(
                    terminate_workflow_execution,
                    TerminateWorkflowExecutionRequest
                )
            }
            "SignalWorkflowExecution" => {
                call!(signal_workflow_execution, SignalWorkflowExecutionRequest)
            }
            "QueryWorkflow" => call!(query_workflow, QueryWorkflowRequest),
            "UpdateWorkflowExecution" => {
                call!(update_workflow_execution, UpdateWorkflowExecutionRequest)
            }
            "PollWorkflowExecutionUpdate" => {
                call!(
                    poll_workflow_execution_update,
                    PollWorkflowExecutionUpdateRequest
                )
            }
            "ListWorkflowExecutions" => {
                call!(list_workflow_executions, ListWorkflowExecutionsRequest)
            }
            "CountWorkflowExecutions" => {
                call!(count_workflow_executions, CountWorkflowExecutionsRequest)
            }
            "SignalWithStartWorkflowExecution" => {
                call!(
                    signal_with_start_workflow_execution,
                    SignalWithStartWorkflowExecutionRequest
                )
            }
            "ExecuteMultiOperation" => call!(execute_multi_operation, ExecuteMultiOperationRequest),
            _ => return Err(format!("unsupported WorkflowService method {rpc}")),
        };
        set_out(out, v);
        Ok(LTB_OK)
    })
    .unwrap_or_else(|code| code)
}

/// # Safety
/// `w` is null or a live worker from `ltb_worker_new` or `ltb_replay_worker_new`, freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_worker_free(w: *mut LtbWorker) {
    if !w.is_null() {
        unsafe { drop(Box::from_raw(w)) };
    }
}

fn worker<'a>(w: *mut LtbWorker) -> &'a LtbWorker {
    unsafe { &*w }
}

fn poll_result<T: Message>(r: Result<T, PollError>, out: *mut LtbBytes) -> i32 {
    match r {
        Ok(msg) => {
            set_out(out, msg.encode_to_vec());
            LTB_OK
        }
        Err(PollError::ShutDown) => {
            if !out.is_null() {
                unsafe { *out = LtbBytes::empty() };
            }
            LTB_SHUTDOWN
        }
        Err(e) => set_err(out, format!("poll failed: {e}")),
    }
}

/// Blocks until the next `coresdk.workflow_activation.WorkflowActivation`.
///
/// # Safety
/// See the crate's safety contract; `w` is a live worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_poll_workflow_activation(
    w: *mut LtbWorker,
    out: *mut LtbBytes,
) -> i32 {
    let core = worker(w).core.clone();
    guarded(out, || {
        Ok(poll_result(
            runtime()
                .tokio_handle()
                .block_on(core.poll_workflow_activation()),
            out,
        ))
    })
    .unwrap_or_else(|code| code)
}

/// Accepts an encoded `coresdk.workflow_completion.WorkflowActivationCompletion`.
///
/// # Safety
/// See the crate's safety contract; `w` is a live worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_complete_workflow_activation(
    w: *mut LtbWorker,
    ptr: *const u8,
    len: usize,
    err: *mut LtbBytes,
) -> i32 {
    let core = worker(w).core.clone();
    guarded(err, || {
        let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
        let completion = WorkflowActivationCompletion::decode(bytes)
            .map_err(|e| format!("completion decode failed: {e}"))?;
        runtime()
            .tokio_handle()
            .block_on(core.complete_workflow_activation(completion))
            .map_err(|e| format!("completion failed: {e}"))?;
        Ok(LTB_OK)
    })
    .unwrap_or_else(|code| code)
}

/// Blocks until the next `coresdk.activity_task.ActivityTask`.
///
/// # Safety
/// See the crate's safety contract; `w` is a live worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_poll_activity_task(w: *mut LtbWorker, out: *mut LtbBytes) -> i32 {
    let core = worker(w).core.clone();
    guarded(out, || {
        Ok(poll_result(
            runtime().tokio_handle().block_on(core.poll_activity_task()),
            out,
        ))
    })
    .unwrap_or_else(|code| code)
}

/// Accepts an encoded `coresdk.ActivityTaskCompletion`.
///
/// # Safety
/// See the crate's safety contract; `w` is a live worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_complete_activity_task(
    w: *mut LtbWorker,
    ptr: *const u8,
    len: usize,
    err: *mut LtbBytes,
) -> i32 {
    let core = worker(w).core.clone();
    guarded(err, || {
        let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
        let completion = ActivityTaskCompletion::decode(bytes)
            .map_err(|e| format!("completion decode failed: {e}"))?;
        runtime()
            .tokio_handle()
            .block_on(core.complete_activity_task(completion))
            .map_err(|e| format!("completion failed: {e}"))?;
        Ok(LTB_OK)
    })
    .unwrap_or_else(|code| code)
}

/// Accepts an encoded `coresdk.ActivityHeartbeat`. Core throttles heartbeats
/// and delivers a cancellation, if the server reports one, as an activity
/// task with the `cancel` variant.
///
/// # Safety
/// See the crate's safety contract; `w` is a live worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_record_activity_heartbeat(
    w: *mut LtbWorker,
    ptr: *const u8,
    len: usize,
    err: *mut LtbBytes,
) -> i32 {
    let core = worker(w).core.clone();
    guarded(err, || {
        let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
        let heartbeat = ActivityHeartbeat::decode(bytes)
            .map_err(|e| format!("heartbeat decode failed: {e}"))?;
        let _guard = runtime().tokio_handle().enter();
        core.record_activity_heartbeat(heartbeat);
        Ok(LTB_OK)
    })
    .unwrap_or_else(|code| code)
}

/// Starts shutdown; pending and future polls return `LTB_SHUTDOWN`.
///
/// # Safety
/// `w` is a live worker.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ltb_initiate_shutdown(w: *mut LtbWorker) {
    let core = worker(w).core.clone();
    let _guard = runtime().tokio_handle().enter();
    core.initiate_shutdown();
}
