"""Payloads as the Python SDK's default converter writes them.

Writes one binary `temporal.api.common.v1.Payload` per case into
Tests/payloads/, which the unit tests (`Tests/Main.lean`) decode with the Lean
codecs. Rerun after a temporalio upgrade and commit any change:

    python Tests/python/payloads.py

Needs: pip install -r Tests/python/requirements.txt
"""

import pathlib

from temporalio.api.common.v1 import WorkflowExecution
from temporalio.converter import BinaryProtoPayloadConverter, DataConverter

OUT = pathlib.Path(__file__).resolve().parent.parent / "payloads"
conv = DataConverter.default.payload_converter
execution = WorkflowExecution(workflow_id="wf-1", run_id="run-1")

cases = {
    "binary-null": conv.to_payloads([None])[0],
    "binary-plain": conv.to_payloads([b"\x00\x01\xfe\xff"])[0],
    "json-plain": conv.to_payloads([{"name": "Ada", "n": 3}])[0],
    # The default converter writes protobuf messages as json/protobuf.
    "json-protobuf": conv.to_payloads([execution])[0],
    "binary-protobuf": BinaryProtoPayloadConverter().to_payload(execution),
}

OUT.mkdir(exist_ok=True)
for name, payload in cases.items():
    (OUT / f"{name}.binpb").write_bytes(payload.SerializeToString(deterministic=True))
    meta = {k: v.decode() for k, v in sorted(payload.metadata.items())}
    print(f"{name}: {meta} {payload.data!r}")
