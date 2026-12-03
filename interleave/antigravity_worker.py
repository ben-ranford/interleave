"""Stream visible text using the optional Google Antigravity Python SDK."""

import asyncio
from contextlib import redirect_stdout
from importlib.metadata import version
import json
import os
from pathlib import Path
import sys

SDK_VERSION = "0.1.24"
MODEL = "gemini-4-hydrogen"


def build_config(scratch, key):
    from google.antigravity import CapabilitiesConfig, LocalAgentConfig
    from google.antigravity import ModelAPIRetryConfig, ModelOutputRetryConfig, RetryConfig
    from google.antigravity.hooks import policy
    from google.antigravity.types import AgentBehavior, BudgetConfig

    return LocalAgentConfig(
        api_key=key,
        model=MODEL,
        vertex=False,
        system_instructions="Respond to the supplied text using a plain text answer.",
        capabilities=CapabilitiesConfig(
            enabled_tools=[],
            enable_subagents=False,
            agent_behavior=AgentBehavior.MINIMAL,
        ),
        policies=[policy.deny_all()],
        tools=[],
        hooks=[],
        triggers=[],
        mcp_servers=[],
        subagents=[],
        skills_paths=[],
        inline_skills=[],
        workspaces=[str(scratch)],
        app_data_dir=str(scratch / "app"),
        save_dir=str(scratch / "session"),
        retry_config=RetryConfig(
            api_retry=ModelAPIRetryConfig(max_retries=0),
            model_output_retry=ModelOutputRetryConfig(max_retries=0),
        ),
        budget_config=BudgetConfig(max_model_calls=1, max_output_tokens=4096),
    )


async def stream_text(prompt, key, send):
    from google.antigravity import Agent
    from google.antigravity.types import StepSource, StepStatus, StepTarget, StopReason

    async with Agent(build_config(Path.cwd(), key)) as agent:
        response = await agent.chat(prompt)
        received = []
        async for token in response:
            if token:
                if not received:
                    send("accepted")
                received.append(token)
                send("message", token)

        # The SDK can exhaust a stream after a clean transport close without
        # raising an error. Require its completed root assistant response.
        final = ""
        for step in agent.conversation.history:
            if step.error or step.status in (StepStatus.ERROR, StepStatus.CANCELED, StepStatus.WAITING_FOR_USER):
                raise RuntimeError("The SDK reported an unsuccessful step.")
            if (step.is_complete_response and step.depth == 0 and not step.parent_trajectory_id
                    and step.source == StepSource.MODEL and step.target == StepTarget.USER
                    and step.status == StepStatus.DONE):
                final = step.content
        streamed = "".join(received)
        if (not agent.conversation.is_idle or response.stop_reason != StopReason.UNSPECIFIED
                or not final.strip() or not final.startswith(streamed)):
            raise RuntimeError("The SDK did not confirm a completed assistant response.")
        if not received:
            send("accepted")
        if streamed != final:
            send("message", final[len(streamed):])
    send("done")


def main():
    protocol = sys.stdout

    def send(kind, text=""):
        print(json.dumps({"type": kind, "text": text}), flush=True, file=protocol)

    try:
        installed = version("google-antigravity")
    except ImportError:
        installed = None
    key = os.environ.get("GEMINI_API_KEY")
    if not key or installed != SDK_VERSION:
        send("error", "Configure GEMINI_API_KEY and install the supported Antigravity SDK on the host.")
        return
    try:
        prompt = sys.stdin.buffer.read(128 * 1024 + 1).decode("utf-8")
        with redirect_stdout(sys.stderr):
            asyncio.run(stream_text(prompt, key, send))
    except Exception:
        # Provider diagnostics may include credentials or data from the turn.
        send("error", "Antigravity could not finish the response. Check SDK access and usage limits.")


if __name__ == "__main__":
    main()
