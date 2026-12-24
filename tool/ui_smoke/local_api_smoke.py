#!/usr/bin/env python3
"""Exercise PrivateLM's local OpenAI-compatible API without a cloud provider."""
from __future__ import annotations

import argparse
import datetime
import http.client
import json
import os
from pathlib import Path
import sys
import time

SUITE = "local-api-v1"
LIMIT = 1024 * 1024
PROMPT = "Reply with exactly the word FLINT and nothing else."
MAX_TOKENS = 16


class SmokeError(Exception):
    pass


def get_json(port, token, timeout, path):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request("GET", path, headers=headers(token))
        response = conn.getresponse()
        if response.status != 200:
            raise SmokeError(f"{path}: HTTP {response.status}")
        raw = response.read(LIMIT + 1)
        if len(raw) > LIMIT:
            raise SmokeError(f"{path}: response exceeded size limit")
        obj = json.loads(raw)
        if not isinstance(obj, dict):
            raise SmokeError(f"{path}: expected an object")
        return obj
    finally:
        conn.close()


def headers(token):
    result = {"Content-Type": "application/json"}
    if token:
        result["Authorization"] = "Bearer " + token
    return result


def require_model(models, capabilities, model):
    # PrivateLM intentionally serves the current model even when a client asks
    # for the wrong name. Check both endpoints beforehand to prevent false
    # model comparisons or accidentally using mesh/system AI.
    items = models.get("data")
    if not isinstance(items, list) or not any(
        isinstance(item, dict) and item.get("id") == model and item.get("owned_by") == "local"
        for item in items
    ):
        raise SmokeError("Requested model is not listed as an on-device local model")
    if capabilities.get("model") != model:
        raise SmokeError("Requested model does not match the currently loaded local model")
    if not isinstance(capabilities.get("capabilities"), dict) or not capabilities["capabilities"].get("streaming"):
        raise SmokeError("Local model does not expose streaming capability")


def parse_stream(response, model, started, timeout):
    text = []
    first = None
    size = 0
    done = False
    while time.monotonic() - started < timeout:
        line = response.readline(LIMIT + 1)
        if not line:
            break
        size += len(line)
        if size > LIMIT:
            raise SmokeError("Stream exceeded size limit")
        if not line.startswith(b"data:"):
            continue
        data = line[5:].strip()
        if data == b"[DONE]":
            done = True
            break
        obj = json.loads(data)
        if not isinstance(obj, dict) or "error" in obj:
            raise SmokeError("Server returned an error event")
        if obj.get("model") != model:
            raise SmokeError("Model changed during generation")
        choices = obj.get("choices")
        if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
            raise SmokeError("Malformed stream chunk")
        delta = choices[0].get("delta", {})
        if not isinstance(delta, dict):
            raise SmokeError("Malformed stream delta")
        content = delta.get("content")
        if isinstance(content, str) and content:
            if first is None:
                first = time.monotonic()
            text.append(content)
    if not done or first is None:
        raise SmokeError("Stream ended without text and a DONE marker")
    end = time.monotonic()
    answer = "".join(text)
    duration = max(end - started, 1e-6)
    # PrivateLM currently sends no token usage in SSE. Character throughput
    # is intentionally not called tokens/s.
    return {
        "first_text_ms": round((first - started) * 1000),
        "elapsed_ms": round(duration * 1000),
        "output_chars": len(answer),
        "chars_per_second_end_to_end": round(len(answer) / duration, 2),
        "exact_match": answer.strip() == "FLINT",
    }


def generation(port, token, timeout, model):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    payload = {
        "model": model, "messages": [
            {"role": "system", "content": "Follow the user instruction exactly."},
            {"role": "user", "content": PROMPT},
        ],
        "max_tokens": MAX_TOKENS, "stream": True,
    }
    started = time.monotonic()
    try:
        conn.request("POST", "/v1/chat/completions",
                     body=json.dumps(payload), headers=headers(token))
        resp = conn.getresponse()
        if resp.status != 200:
            raise SmokeError(f"/v1/chat/completions: HTTP {resp.status}")
        if "text/event-stream" not in resp.getheader("Content-Type", ""):
            raise SmokeError("Server did not return an SSE stream")
        return parse_stream(resp, model, started, timeout)
    finally:
        conn.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8080, help="Local loopback port (or adb forwarded port)")
    parser.add_argument("--build-id", required=True, help="Application commit/artifact under test")
    parser.add_argument("--model-id", help="Enables the generation case for this exact loaded local model")
    parser.add_argument("--model-revision", help="Model version or file SHA-256; required when generating")
    parser.add_argument("--timeout", type=int, default=120, help="Socket/request timeout, seconds")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535 or args.timeout <= 0:
        parser.error("port and timeout must be valid positive values")
    if args.model_id and not args.model_revision:
        parser.error("--model-revision is required with --model-id")
    if args.output and args.output.exists():
        parser.error("output already exists; choose a fresh report filename")

    token = os.environ.get("PRIVATELM_TEST_API_KEY")
    report = {
        "schema_version": 1, "suite": SUITE, "build_id": args.build_id,
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "cases": [],
    }
    cases = report["cases"]
    try:
        start = time.monotonic()
        health = get_json(args.port, token, args.timeout, "/health")
        if health.get("status") != "ok":
            raise SmokeError("/health did not report ok")
        models = get_json(args.port, token, args.timeout, "/v1/models")
        if not isinstance(models.get("data"), list):
            raise SmokeError("/v1/models did not report a model list")
        cap = get_json(args.port, token, args.timeout, "/v1/server/capabilities")
        if cap.get("running") is not True:
            raise SmokeError("Capabilities did not report a running server")
        report["runtime"] = cap.get("runtime")
        cases.append({"case_id": "health-models-capabilities-v1", "status": "pass",
                      "elapsed_ms": round((time.monotonic() - start) * 1000)})
        if args.model_id:
            report["model"] = {"id": args.model_id, "revision": args.model_revision}
            require_model(models, cap, args.model_id)
            metrics = generation(args.port, token, args.timeout, args.model_id)
            cases.append({
                "case_id": "exact-word-v1", "status": "pass" if metrics["exact_match"] else "fail",
                "prompt": PROMPT, "max_tokens": MAX_TOKENS, **metrics,
            })
        else:
            cases.append({"case_id": "exact-word-v1", "status": "skipped",
                          "reason": "No explicit local model and model revision were provided"})
    except (OSError, http.client.HTTPException, ValueError, SmokeError) as exc:
        # Do not log response content, tokens, arbitrary exception text or URLs.
        reason = str(exc) if isinstance(exc, SmokeError) else "Network, timeout, or response parse failure"
        case_id = "exact-word-v1" if cases else "health-models-capabilities-v1"
        cases.append({"case_id": case_id, "status": "fail", "reason": reason})

    evidence = json.dumps(report, indent=2) + "\n"
    if args.output:
        with args.output.open("x", encoding="utf-8") as file:
            file.write(evidence)
    print(evidence, end="")
    return 1 if any(case["status"] == "fail" for case in cases) else 0


if __name__ == "__main__":
    sys.exit(main())
