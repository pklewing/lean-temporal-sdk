"""Failures across SDKs: a Python worker for the integration test.

Task queue `python-failures`:
- activity `py_value_error` raises a typed, non-retryable ApplicationError
  with details; activity `py_crash` raises a plain RuntimeError, which the
  Python SDK converts to a (retryable) ApplicationError of type RuntimeError
  with a stack trace. The Lean workflow `cross-sdk` calls both.
- workflow `py-calls-lean` calls the Lean activity `lean_out_of_stock` and the
  Lean child workflow `out-of-stock`, both failing with a typed,
  non-retryable failure, and reports what Python sees.

Usage: python failures.py [target]   (default localhost:7233; runs until killed)
Needs: pip install temporalio==1.38.0
"""

import asyncio
import sys
from datetime import timedelta

from temporalio import activity, workflow
from temporalio.client import Client
from temporalio.common import RetryPolicy
from temporalio.exceptions import ActivityError, ApplicationError, ChildWorkflowError
from temporalio.worker import Worker

LEAN_QUEUE = "lean-greeting"


@activity.defn(name="py_value_error")
async def py_value_error(name: str) -> str:
    raise ApplicationError(f"bad input: {name}", {"field": "name"}, type="ValueError", non_retryable=True)


@activity.defn(name="py_crash")
async def py_crash(name: str) -> str:
    raise RuntimeError(f"crashed on {name}")


def describe(e: ApplicationError) -> str:
    return f"{type(e).__name__}|{e.type}|{e.non_retryable}|{e.message}|{list(e.details)}"


@workflow.defn(name="py-calls-lean")
class PyCallsLean:
    @workflow.run
    async def run(self, item: str) -> str:
        parts = []
        try:
            # Three attempts allowed; a non-retryable failure must stop at one.
            await workflow.execute_activity(
                "lean_out_of_stock", item, task_queue=LEAN_QUEUE,
                start_to_close_timeout=timedelta(seconds=10),
                retry_policy=RetryPolicy(maximum_attempts=3, initial_interval=timedelta(seconds=5)))
            parts.append("activity:succeeded")
        except ActivityError as e:
            parts.append("activity:" + describe(e.cause))
        try:
            await workflow.execute_child_workflow(
                "out-of-stock", item, task_queue=LEAN_QUEUE, id=f"{workflow.info().workflow_id}-child")
            parts.append("child:succeeded")
        except ChildWorkflowError as e:
            parts.append("child:" + describe(e.cause))
        return " ".join(parts)


async def main() -> None:
    client = await Client.connect(sys.argv[1] if len(sys.argv) > 1 else "localhost:7233")
    worker = Worker(client, task_queue="python-failures", workflows=[PyCallsLean],
                    activities=[py_value_error, py_crash])
    print("python worker started", flush=True)
    await worker.run()


if __name__ == "__main__":
    asyncio.run(main())
