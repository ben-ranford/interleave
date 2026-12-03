"""Stream one text turn from the xAI Responses API."""

import http.client
import json
import os
import re
import sys

DEFAULT_MODEL = "grok-4.7"
MODEL_NAME = re.compile(r"grok-[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}\Z")
MAX_LINE = 256 * 1024
MAX_STREAM = 16 * 1024 * 1024


def model_name():
    model = os.environ.get("INTERLEAVE_GROK_MODEL", DEFAULT_MODEL)
    return model if MODEL_NAME.fullmatch(model) else None


def _frames(response):
    data = []
    event_size = total = 0
    while line := response.readline(MAX_LINE + 1):
        total += len(line)
        if len(line) > MAX_LINE or total > MAX_STREAM:
            raise RuntimeError("Grok exceeded its stream limit.")
        line = line.rstrip(b"\r\n")
        if not line:
            if data:
                frame = json.loads(b"\n".join(data))
                if not isinstance(frame, dict):
                    raise ValueError("Invalid response frame")
                yield frame
            data.clear()
            event_size = 0
        elif line.startswith(b"data:"):
            event_size += len(line)
            if event_size > MAX_LINE:
                raise RuntimeError("Grok exceeded its stream limit.")
            data.append(line[5:].removeprefix(b" "))


def stream_text(prompt, key, model, send):
    # HTTPSConnection connects directly with verified TLS. A single POST is
    # sent. HTTP redirects and ambient proxy settings are outside this route.
    connection = http.client.HTTPSConnection("api.x.ai", timeout=30)
    try:
        connection.request(
            "POST", "/v1/responses",
            body=json.dumps({
                "model": model,
                "input": prompt,
                "stream": True,
                "store": False,
                "tools": [],
                "tool_choice": "none",
                "max_output_tokens": 4096,
            }).encode("utf-8"),
            headers={
                "Authorization": f"Bearer {key}",
                "Accept": "text/event-stream",
                "Content-Type": "application/json",
            },
        )
        with connection.getresponse() as response:
            if response.status in {401, 403}:
                raise RuntimeError("Grok rejected the API credentials or model access.")
            if response.status == 429:
                raise RuntimeError("Grok reported a rate or usage limit.")
            if response.status != 200:
                raise RuntimeError("Grok did not accept the request.")
            if response.getheader("Content-Type", "").split(";", 1)[0].lower().strip() != "text/event-stream":
                raise RuntimeError("Grok did not return a streaming response.")

            accepted = False
            for frame in _frames(response):
                kind = frame.get("type")
                if kind in {"response.created", "response.in_progress", "response.output_text.delta", "response.completed"}:
                    if not accepted:
                        send("accepted")
                        accepted = True
                if kind == "response.output_text.delta":
                    delta = frame.get("delta")
                    if not isinstance(delta, str):
                        raise RuntimeError("Grok returned an unreadable response.")
                    send("message", delta)
                elif kind == "response.completed":
                    result = frame.get("response")
                    if not isinstance(result, dict) or result.get("status") != "completed":
                        raise RuntimeError("Grok returned an unreadable completion.")
                    return
                elif kind == "response.incomplete":
                    raise RuntimeError("Grok stopped before completing the response.")
                elif kind in {"error", "response.failed", "response.cancelled"}:
                    raise RuntimeError("Grok could not finish the response.")
        raise RuntimeError("Grok disconnected before confirming completion.")
    except (OSError, http.client.HTTPException, ValueError) as error:
        raise RuntimeError("Grok could not finish the network request or returned an unreadable response.") from error
    finally:
        connection.close()


def main():
    def send(kind, text=""):
        print(json.dumps({"type": kind, "text": text}), flush=True)

    key, model = os.environ.get("XAI_API_KEY"), model_name()
    if not key or not model:
        send("error", "Configure a Grok model and XAI_API_KEY on the host.")
        return
    try:
        stream_text(sys.stdin.buffer.read(128 * 1024 + 1).decode("utf-8"), key, model, send)
    except RuntimeError as error:
        send("error", str(error))
    else:
        send("done")


if __name__ == "__main__":
    main()
