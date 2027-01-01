#!/usr/bin/env python3
"""Trim a FileDescriptorSet to the part of the Temporal schema the SDK uses.

    subset-protos.py <in.pb> <out.pb>      prints the kept files, in order

Some proto files are far larger than what the SDK needs from them: the
WorkflowService request/response file has ~250 messages, the history file an
event type for every feature of the server. For those files (SUBSET) only the
listed messages are kept, with what they reference; some fields are dropped
(DROP_FIELDS) or restricted (KEEP_FIELDS) so that the closure stays small.
Every other file is kept whole. Field numbers and names are untouched, so the
generated types read and write the real wire format; a dropped field that
arrives is skipped like any unknown field. Fails if a kept message refers to
a type that was dropped.
"""

import sys
from google.protobuf import descriptor_pb2

WS = "temporal/api/workflowservice/v1/request_response.proto"
HISTORY = "temporal/api/history/v1/message.proto"

# Files of which only these top-level messages (and what they use) are kept.
SUBSET = {
    WS: [
        "StartWorkflowExecutionRequest", "StartWorkflowExecutionResponse",
        "GetWorkflowExecutionHistoryRequest", "GetWorkflowExecutionHistoryResponse",
        "DescribeWorkflowExecutionRequest", "DescribeWorkflowExecutionResponse",
        "RequestCancelWorkflowExecutionRequest", "RequestCancelWorkflowExecutionResponse",
        "TerminateWorkflowExecutionRequest", "TerminateWorkflowExecutionResponse",
        "SignalWorkflowExecutionRequest", "SignalWorkflowExecutionResponse",
        "QueryWorkflowRequest", "QueryWorkflowResponse",
        "UpdateWorkflowExecutionRequest", "UpdateWorkflowExecutionResponse",
        "PollWorkflowExecutionUpdateRequest", "PollWorkflowExecutionUpdateResponse",
        # The client's list and count, signal-with-start, update-with-start.
        "ListWorkflowExecutionsRequest", "ListWorkflowExecutionsResponse",
        "CountWorkflowExecutionsRequest", "CountWorkflowExecutionsResponse",
        "SignalWithStartWorkflowExecutionRequest", "SignalWithStartWorkflowExecutionResponse",
        "ExecuteMultiOperationRequest", "ExecuteMultiOperationResponse",
    ],
    HISTORY: ["History", "HistoryEvent"],
}

# Messages restricted to these fields.
KEEP_FIELDS = {
    # The events a client reads: how a run closed, and failed activities
    # (tests read other SDKs' failures from recorded histories).
    "temporal.api.history.v1.HistoryEvent": [
        "event_id", "event_time", "event_type", "version", "task_id",
        "worker_may_ignore", "user_metadata", "links", "principal", "event_group_markers",
        "workflow_execution_completed_event_attributes",
        "workflow_execution_failed_event_attributes",
        "workflow_execution_timed_out_event_attributes",
        "workflow_execution_canceled_event_attributes",
        "workflow_execution_terminated_event_attributes",
        "workflow_execution_continued_as_new_event_attributes",
        "activity_task_failed_event_attributes",
    ],
}

# Fields dropped from otherwise whole messages.
DROP_FIELDS = [
    # Nexus tasks are not polled yet; the field alone pulls in the
    # WorkflowService file.
    "coresdk.nexus.NexusTask.task",
    # Eager workflow start is not used: a whole workflow task.
    "temporal.api.workflowservice.v1.StartWorkflowExecutionResponse.eager_workflow_task",
]


def main(src: str, dst: str) -> None:
    fds = descriptor_pb2.FileDescriptorSet()
    fds.ParseFromString(open(src, "rb").read())
    files = {f.name: f for f in fds.file}

    # Index every message and enum by full name: (file name, descriptor).
    types = {}

    def index(fname, prefix, msgs, enums):
        for e in enums:
            types[f"{prefix}.{e.name}"] = (fname, e)
        for m in msgs:
            full = f"{prefix}.{m.name}"
            types[full] = (fname, m)
            index(fname, full, m.nested_type, m.enum_type)

    for f in fds.file:
        index(f.name, f.package, f.message_type, f.enum_type)

    # Restrict and drop fields.
    drops = set(DROP_FIELDS)
    for full, keep in KEEP_FIELDS.items():
        msg = types[full][1]
        unknown = set(keep) - {fd.name for fd in msg.field}
        assert not unknown, f"{full} has no fields {unknown}"
        drops |= {f"{full}.{fd.name}" for fd in msg.field if fd.name not in keep}
    for name in drops:
        full, field = name.rsplit(".", 1)
        msg = types[full][1]
        kept = [fd for fd in msg.field if fd.name != field]
        assert len(kept) == len(msg.field) - 1, f"no field {name}"
        del msg.field[:]
        msg.field.extend(kept)

    def refs(desc):
        """Types a message (with its nested messages) refers to."""
        out = []
        if isinstance(desc, descriptor_pb2.DescriptorProto):
            out += [fd.type_name.lstrip(".") for fd in desc.field if fd.type_name]
            for n in desc.nested_type:
                out += refs(n)
        return out

    def top_level(full):
        """The top-level type a (nested) type lives in."""
        fname, _ = types[full]
        pkg = files[fname].package
        rest = full[len(pkg) + 1:] if pkg else full
        return f"{pkg}.{rest.split('.')[0]}" if pkg else rest.split(".")[0]

    # Closure: whole files are kept whole, subset files only by reference.
    kept_types, needed_files = set(), set()
    todo = []
    for f in fds.file:
        if f.name in SUBSET:
            todo += [f"{f.package}.{m}" for m in SUBSET[f.name]]
    # Whole files are needed when something kept refers into them, or when
    # they are an entry point: those are the files that do not belong to
    # SUBSET and are not only imported by a subset file.
    importers = {}
    for f in fds.file:
        for d in f.dependency:
            importers.setdefault(d, []).append(f.name)
    entries = [f.name for f in fds.file if f.name not in SUBSET and f.name not in importers]

    def need_file(fname):
        if fname in needed_files or fname in SUBSET:
            needed_files.add(fname)
            return
        needed_files.add(fname)
        f = files[fname]
        todo.extend(f"{f.package}.{m.name}" for m in f.message_type)
        todo.extend(f"{f.package}.{e.name}" for e in f.enum_type)
        for d in f.dependency:
            if d not in SUBSET:
                need_file(d)

    for e in entries:
        need_file(e)
    while todo:
        t = top_level(todo.pop())
        if t in kept_types:
            continue
        kept_types.add(t)
        fname, desc = types[t]
        need_file(fname)
        todo += refs(desc)

    # Prune subset files and drop files and imports nobody needs.
    out = descriptor_pb2.FileDescriptorSet()
    for f in fds.file:
        if f.name not in needed_files:
            continue
        if f.name in SUBSET:
            msgs = [m for m in f.message_type if f"{f.package}.{m.name}" in kept_types]
            enums = [e for e in f.enum_type if f"{f.package}.{e.name}" in kept_types]
            del f.message_type[:]
            f.message_type.extend(msgs)
            del f.enum_type[:]
            f.enum_type.extend(enums)
            del f.service[:]
        used = {types[r][0] for m in f.message_type for r in refs(m)}
        deps = [d for d in f.dependency if d in needed_files and (d in used or f.name not in SUBSET)]
        assert not f.public_dependency and not f.weak_dependency, f.name
        del f.dependency[:]
        f.dependency.extend(deps)
        out.file.append(f)

    # Every reference must resolve to a kept type.
    for f in out.file:
        for m in f.message_type:
            for r in refs(m):
                assert top_level(r) in kept_types, f"{f.name}: {m.name} refers to dropped {r}"

    open(dst, "wb").write(out.SerializeToString())
    for f in out.file:
        print(f.name)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
