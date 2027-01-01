"""Payload codecs across SDKs: a Python worker for the integration test.

`XorCodec` is the Python twin of the Lean example codec `xorCodec`
(Examples/GreetingWorkflows.lean): each payload is serialized whole, XORed
with a fixed key and wrapped in a payload of encoding `binary/xor-example`.
XOR is not encryption; the codec only has the shape of an encryption codec.

Task queue `python-codec` (client with the codec):
- activity `py_shout` returns its input in capitals;
- activity `py_secret_error` fails (non-retryable) with a string detail;
- workflow `py-codec-calls-lean` calls the Lean activities `compose_greeting`
  and `lean_out_of_stock` on task queue `lean-codec` (a Lean worker with
  `xorCodec`) and reports what Python sees.

Task queue `python-plain` (no codec):
- workflow `py-proto-calls-lean` sends a protobuf message to the Lean activity
  `describe_execution` on `lean-greeting`, which the Python SDK writes as
  `json/protobuf`, and returns a protobuf message, also as `json/protobuf`.

Usage: python codec.py [target]   (default localhost:7233; runs until killed)
Needs: pip install -r Tests/python/requirements.txt
"""

import asyncio
import dataclasses
import sys
from datetime import timedelta
from typing import List, Sequence

import temporalio.converter
from temporalio import activity, workflow
from temporalio.api.common.v1 import Payload, WorkflowExecution
from temporalio.client import Client
from temporalio.common import RetryPolicy
from temporalio.converter import PayloadCodec
from temporalio.exceptions import ActivityError, ApplicationError
from temporalio.worker import Worker

KEY = b"lean-temporal-sdk-example"
ENCODING = b"binary/xor-example"
LEAN_CODEC_QUEUE = "lean-codec"
LEAN_PLAIN_QUEUE = "lean-greeting"


def xor(data: bytes) -> bytes:
    return bytes(b ^ KEY[i % len(KEY)] for i, b in enumerate(data))


class XorCodec(PayloadCodec):
    async def encode(self, payloads: Sequence[Payload]) -> List[Payload]:
        return [
            Payload(metadata={"encoding": ENCODING, "key-id": b"example"},
                    data=xor(p.SerializeToString()))
            for p in payloads
        ]

    async def decode(self, payloads: Sequence[Payload]) -> List[Payload]:
        out = []
        for p in payloads:
            if p.metadata.get("encoding", b"") != ENCODING:
                out.append(p)
                continue
            q = Payload()
            q.ParseFromString(xor(p.data))
            out.append(q)
        return out


@activity.defn(name="py_shout")
async def py_shout(name: str) -> str:
    return name.upper()


@activity.defn(name="py_secret_error")
async def py_secret_error(name: str) -> str:
    raise ApplicationError("secret failure", f"detail for {name}", type="Secret", non_retryable=True)


@workflow.defn(name="py-codec-calls-lean")
class PyCodecCallsLean:
    @workflow.run
    async def run(self, item: str) -> str:
        greeting = await workflow.execute_activity(
            "compose_greeting", item, task_queue=LEAN_CODEC_QUEUE,
            start_to_close_timeout=timedelta(seconds=10), result_type=str)
        try:
            await workflow.execute_activity(
                "lean_out_of_stock", item, task_queue=LEAN_CODEC_QUEUE,
                start_to_close_timeout=timedelta(seconds=10),
                retry_policy=RetryPolicy(maximum_attempts=1))
            failure = "succeeded"
        except ActivityError as e:
            c = e.cause
            failure = f"{c.type}|{c.message}|{list(c.details)}" if isinstance(c, ApplicationError) else repr(c)
        return f"{greeting}|{failure}"


@workflow.defn(name="py-proto-calls-lean")
class PyProtoCallsLean:
    @workflow.run
    async def run(self, workflow_id: str) -> WorkflowExecution:
        described = await workflow.execute_activity(
            "describe_execution", WorkflowExecution(workflow_id=workflow_id, run_id="run-from-python"),
            task_queue=LEAN_PLAIN_QUEUE, start_to_close_timeout=timedelta(seconds=10), result_type=str)
        return WorkflowExecution(workflow_id=described, run_id="returned-by-python")


async def main() -> None:
    target = sys.argv[1] if len(sys.argv) > 1 else "localhost:7233"
    plain = await Client.connect(target)
    coded = await Client.connect(target, data_converter=dataclasses.replace(
        temporalio.converter.default(), payload_codec=XorCodec()))
    codec_worker = Worker(coded, task_queue="python-codec", workflows=[PyCodecCallsLean],
                          activities=[py_shout, py_secret_error])
    plain_worker = Worker(plain, task_queue="python-plain", workflows=[PyProtoCallsLean])
    print("python codec workers started", flush=True)
    await asyncio.gather(codec_worker.run(), plain_worker.run())


if __name__ == "__main__":
    asyncio.run(main())
