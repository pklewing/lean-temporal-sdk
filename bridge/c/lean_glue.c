// Lean FFI glue: converts Lean objects to the bridge's C ABI and back.
// Compiled into the same static library as the Rust bridge (see build.rs).

#include <lean/lean.h>
#include <stdint.h>
#include <string.h>

typedef struct ltb_worker ltb_worker;
typedef struct {
  uint8_t *ptr;
  size_t len;
  size_t cap;
} ltb_bytes;

extern ltb_worker *ltb_worker_new(const char *target, const char *ns, const char *task_queue,
                                  const char *identity, const char *deployment_name,
                                  const char *build_id, uint8_t default_behavior,
                                  uint32_t max_cached_workflows,
                                  uint32_t max_outstanding_activities, uint8_t tls,
                                  const char *ca, const char *server_name, const char *cert,
                                  const char *key, const char *api_key, ltb_bytes *err);
extern ltb_worker *ltb_replay_worker_new(const char *task_queue, const char *workflow_id,
                                         const uint8_t *history, size_t history_len,
                                         ltb_bytes *err);
typedef struct ltb_client ltb_client;
extern ltb_client *ltb_client_new(const char *target, const char *identity, uint8_t tls,
                                  const char *ca, const char *server_name, const char *cert,
                                  const char *key, const char *api_key, ltb_bytes *err);
extern void ltb_client_free(ltb_client *c);
extern int32_t ltb_client_call(ltb_client *c, const char *rpc, const uint8_t *request,
                               size_t request_len, ltb_bytes *out);
extern void ltb_worker_free(ltb_worker *w);
extern int32_t ltb_poll_workflow_activation(ltb_worker *w, ltb_bytes *out);
extern int32_t ltb_complete_workflow_activation(ltb_worker *w, const uint8_t *p, size_t n,
                                                ltb_bytes *err);
extern int32_t ltb_poll_activity_task(ltb_worker *w, ltb_bytes *out);
extern int32_t ltb_complete_activity_task(ltb_worker *w, const uint8_t *p, size_t n,
                                          ltb_bytes *err);
extern int32_t ltb_record_activity_heartbeat(ltb_worker *w, const uint8_t *p, size_t n,
                                             ltb_bytes *err);
extern void ltb_initiate_shutdown(ltb_worker *w);
extern void ltb_bytes_free(ltb_bytes b);

enum { LTB_OK = 0, LTB_SHUTDOWN = 1, LTB_ERROR = 2 };

static lean_external_class *g_worker_class = NULL;

static void worker_finalize(void *p) { ltb_worker_free((ltb_worker *)p); }
static void worker_foreach(void *p, b_lean_obj_arg f) { (void)p; (void)f; }

static lean_external_class *worker_class(void) {
  if (g_worker_class == NULL) {
    g_worker_class = lean_register_external_class(worker_finalize, worker_foreach);
  }
  return g_worker_class;
}

static ltb_worker *to_worker(b_lean_obj_arg o) { return (ltb_worker *)lean_get_external_data(o); }

static lean_obj_res io_error_from_bytes(ltb_bytes b, const char *fallback) {
  lean_object *msg = b.ptr != NULL ? lean_mk_string_from_bytes((const char *)b.ptr, b.len)
                                   : lean_mk_string(fallback);
  ltb_bytes_free(b);
  return lean_io_result_mk_error(lean_mk_io_user_error(msg));
}

static lean_obj_res byte_array_from(ltb_bytes b) {
  lean_object *arr = lean_alloc_sarray(1, b.len, b.len);
  if (b.len > 0) memcpy(lean_sarray_cptr(arr), b.ptr, b.len);
  ltb_bytes_free(b);
  return arr;
}

LEAN_EXPORT lean_obj_res lean_ltb_worker_new(b_lean_obj_arg target, b_lean_obj_arg ns,
                                             b_lean_obj_arg task_queue, b_lean_obj_arg identity,
                                             b_lean_obj_arg deployment_name,
                                             b_lean_obj_arg build_id, uint8_t default_behavior,
                                             uint32_t max_cached_workflows,
                                             uint32_t max_outstanding_activities, uint8_t tls,
                                             b_lean_obj_arg ca, b_lean_obj_arg server_name,
                                             b_lean_obj_arg cert, b_lean_obj_arg key,
                                             b_lean_obj_arg api_key) {
  ltb_bytes err = {0};
  ltb_worker *w = ltb_worker_new(lean_string_cstr(target), lean_string_cstr(ns),
                                 lean_string_cstr(task_queue), lean_string_cstr(identity),
                                 lean_string_cstr(deployment_name), lean_string_cstr(build_id),
                                 default_behavior, max_cached_workflows,
                                 max_outstanding_activities, tls, lean_string_cstr(ca),
                                 lean_string_cstr(server_name), lean_string_cstr(cert),
                                 lean_string_cstr(key), lean_string_cstr(api_key), &err);
  if (w == NULL) return io_error_from_bytes(err, "worker creation failed");
  return lean_io_result_mk_ok(lean_alloc_external(worker_class(), w));
}

LEAN_EXPORT lean_obj_res lean_ltb_replay_worker_new(b_lean_obj_arg task_queue,
                                                    b_lean_obj_arg workflow_id,
                                                    b_lean_obj_arg history) {
  ltb_bytes err = {0};
  ltb_worker *w = ltb_replay_worker_new(lean_string_cstr(task_queue),
                                        lean_string_cstr(workflow_id), lean_sarray_cptr(history),
                                        lean_sarray_size(history), &err);
  if (w == NULL) return io_error_from_bytes(err, "replay worker creation failed");
  return lean_io_result_mk_ok(lean_alloc_external(worker_class(), w));
}

static lean_external_class *g_client_class = NULL;

static void client_finalize(void *p) { ltb_client_free((ltb_client *)p); }

static lean_external_class *client_class(void) {
  if (g_client_class == NULL) {
    g_client_class = lean_register_external_class(client_finalize, worker_foreach);
  }
  return g_client_class;
}

LEAN_EXPORT lean_obj_res lean_ltb_client_new(b_lean_obj_arg target, b_lean_obj_arg identity,
                                             uint8_t tls, b_lean_obj_arg ca,
                                             b_lean_obj_arg server_name, b_lean_obj_arg cert,
                                             b_lean_obj_arg key, b_lean_obj_arg api_key) {
  ltb_bytes err = {0};
  ltb_client *c = ltb_client_new(lean_string_cstr(target), lean_string_cstr(identity), tls,
                                 lean_string_cstr(ca), lean_string_cstr(server_name),
                                 lean_string_cstr(cert), lean_string_cstr(key),
                                 lean_string_cstr(api_key), &err);
  if (c == NULL) return io_error_from_bytes(err, "client connection failed");
  return lean_io_result_mk_ok(lean_alloc_external(client_class(), c));
}

LEAN_EXPORT lean_obj_res lean_ltb_client_call(b_lean_obj_arg c, b_lean_obj_arg rpc,
                                              b_lean_obj_arg request) {
  ltb_bytes out = {0};
  int32_t rc = ltb_client_call((ltb_client *)lean_get_external_data(c), lean_string_cstr(rpc),
                               lean_sarray_cptr(request), lean_sarray_size(request), &out);
  if (rc != LTB_OK) return io_error_from_bytes(out, "client call failed");
  return lean_io_result_mk_ok(byte_array_from(out));
}

static lean_obj_res poll_with(int32_t (*poll)(ltb_worker *, ltb_bytes *), b_lean_obj_arg w) {
  ltb_bytes out = {0};
  int32_t rc = poll(to_worker(w), &out);
  if (rc == LTB_OK) {
    lean_object *some = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(some, 0, byte_array_from(out));
    return lean_io_result_mk_ok(some);
  }
  if (rc == LTB_SHUTDOWN) {
    ltb_bytes_free(out);
    return lean_io_result_mk_ok(lean_box(0));
  }
  return io_error_from_bytes(out, "poll failed");
}

static lean_obj_res complete_with(int32_t (*complete)(ltb_worker *, const uint8_t *, size_t,
                                                      ltb_bytes *),
                                  b_lean_obj_arg w, b_lean_obj_arg bytes) {
  ltb_bytes err = {0};
  int32_t rc = complete(to_worker(w), lean_sarray_cptr(bytes), lean_sarray_size(bytes), &err);
  if (rc == LTB_OK) {
    ltb_bytes_free(err);
    return lean_io_result_mk_ok(lean_box(0));
  }
  return io_error_from_bytes(err, "completion failed");
}

LEAN_EXPORT lean_obj_res lean_ltb_poll_workflow_activation(b_lean_obj_arg w) {
  return poll_with(ltb_poll_workflow_activation, w);
}

LEAN_EXPORT lean_obj_res lean_ltb_complete_workflow_activation(b_lean_obj_arg w,
                                                               b_lean_obj_arg bytes) {
  return complete_with(ltb_complete_workflow_activation, w, bytes);
}

LEAN_EXPORT lean_obj_res lean_ltb_poll_activity_task(b_lean_obj_arg w) {
  return poll_with(ltb_poll_activity_task, w);
}

LEAN_EXPORT lean_obj_res lean_ltb_complete_activity_task(b_lean_obj_arg w, b_lean_obj_arg bytes) {
  return complete_with(ltb_complete_activity_task, w, bytes);
}

LEAN_EXPORT lean_obj_res lean_ltb_record_activity_heartbeat(b_lean_obj_arg w,
                                                             b_lean_obj_arg bytes) {
  return complete_with(ltb_record_activity_heartbeat, w, bytes);
}

LEAN_EXPORT lean_obj_res lean_ltb_initiate_shutdown(b_lean_obj_arg w) {
  ltb_initiate_shutdown(to_worker(w));
  return lean_io_result_mk_ok(lean_box(0));
}
