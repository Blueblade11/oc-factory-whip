#!/usr/bin/env python3
"""EXP-004 benchmark runner — stdlib only (urllib SSE streaming).

For each (mode, task, trial): builds messages = [system: task-independent
baseline preamble + rendered strategy fragment], POSTs to the Basalt-Ada
chat completions endpoint with stream + usage, parses SSE (TTFT = first
delta with content or reasoning_content), records usage tokens, timings,
CJK ratios (language detection only — token metrics come from `usage`,
never character counts), X-Request-Id, cap-hit, and runs the task check.

Resumable: each completed call is appended to results/<run-id>/calls.jsonl;
on restart, already-done (mode, task, trial) pairs are skipped.

The API key is read from %LOCALAPPDATA%\\Basalt-Ada\\api-key.txt at runtime
and is NEVER printed or logged.

Usage:
    python runner.py --run-id X --modes english,chinese,adaptive --trials 3
                     [--tasks id1,id2] [--smoke]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import re
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from strategies import render  # noqa: E402

API_URL = "http://127.0.0.1:8080/v1/chat/completions"
PROPS_URL = "http://127.0.0.1:8080/props"
MODELS_URL = "http://127.0.0.1:8080/v1/models"
DEFAULT_MODEL = "qwen4-local"  # D-211: retargeted from legacy swift-qwen4 (no longer resident)
DEFAULT_MAX_TOKENS = 8192
MAX_RETRIES = 2  # connection errors only, backoff 2s then 4s
HTTP_TIMEOUT_S = 900
CHECK_TIMEOUT_S = 300

# Task-independent baseline: identical for every mode, no task-specific content.
BASELINE_PREAMBLE = (
    "You are a precise coding assistant. Follow the user's instructions exactly."
)

CJK_RE = re.compile(r"[\u4e00-\u9fff]")
FENCE_RE = re.compile(r"```(?:python|py)?\s*\n(.*?)```", re.S | re.I)


def cjk_ratio(text: str | None) -> float:
    """Ratio of CJK chars over non-whitespace chars (language detection only)."""
    if not text:
        return 0.0
    non_ws = re.sub(r"\s", "", text)
    if not non_ws:
        return 0.0
    return len(CJK_RE.findall(non_ws)) / len(non_ws)


def load_api_key() -> str:
    key_path = pathlib.Path(os.environ["LOCALAPPDATA"]) / "Basalt-Ada" / "api-key.txt"
    return key_path.read_text(encoding="utf-8").strip()


def auth_headers(api_key: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {api_key}"}


def fetch_props(api_key: str) -> dict:
    req = urllib.request.Request(PROPS_URL, headers=auth_headers(api_key))
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def fetch_resident_models(api_key: str) -> list[str]:
    """Read-only probe of /v1/models. Never calls /v1/load or /v1/unload."""
    req = urllib.request.Request(MODELS_URL, headers=auth_headers(api_key))
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return [m.get("id", "") for m in (data.get("data") or [])]


def load_schema_file(schema_file: str) -> tuple[dict, str]:
    """Load a JSON schema file and return (schema_object, sha256_hex)."""
    path = pathlib.Path(schema_file)
    raw = path.read_bytes()
    sha256 = hashlib.sha256(raw).hexdigest()
    try:
        schema = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"--schema-file is not valid JSON: {path}: {exc}") from exc
    if not isinstance(schema, dict):
        raise ValueError(f"--schema-file must contain a JSON object: {path}")
    return schema, sha256


def build_response_format(
    fmt: str, schema_file: str | None
) -> tuple[str, dict | None, str | None]:
    """Return (format_type, payload_value_or_None, schema_sha256_or_None).

    fmt=none -> (\"none\", None, None) so the request payload is unchanged.
    fmt=json_object -> OpenAI-style json_object response_format.
    fmt=json_schema -> json_schema response_format; requires schema_file.
    """
    if fmt == "none":
        if schema_file:
            raise ValueError("--schema-file is only valid with --response-format json_schema")
        return "none", None, None
    if fmt == "json_object":
        if schema_file:
            raise ValueError("--schema-file is only valid with --response-format json_schema")
        return "json_object", {"type": "json_object"}, None
    if fmt == "json_schema":
        if not schema_file:
            raise ValueError("--response-format json_schema requires --schema-file")
        schema, sha256 = load_schema_file(schema_file)
        name = pathlib.Path(schema_file).stem or "response"
        # Sanitize name to a conservative identifier (OpenAI-compatible).
        name = re.sub(r"[^a-zA-Z0-9_-]+", "_", name).strip("_") or "response"
        payload = {
            "type": "json_schema",
            "json_schema": {
                "name": name,
                "schema": schema,
                "strict": True,
            },
        }
        return "json_schema", payload, sha256
    raise ValueError(f"unknown response format: {fmt!r}")


def response_format_for_task(
    fmt_type: str, fmt_payload: dict | None, task: dict
) -> tuple[str, dict | None]:
    """Apply structured format only to JSON-targeted tasks; rubric/free-text stay free text.

    This keeps rubric tasks free text (README/acceptance) while allowing
    json_schema/json_object runs to constrain tool-selection / exact-json tasks.
    """
    if fmt_type == "none" or fmt_payload is None:
        return "none", None
    check = task.get("check") or {}
    if check.get("type") == "exact" and check.get("mode") == "json":
        return fmt_type, fmt_payload
    return "none", None


def require_resident_model(api_key: str, model: str) -> list[str]:
    """Pause/fail if the requested model is not resident. Never swaps models."""
    resident = fetch_resident_models(api_key)
    if model not in resident:
        raise RuntimeError(
            f"resident model mismatch: requested {model!r} but /v1/models reports "
            f"{resident!r}. Pausing (no /v1/load or /v1/unload will be attempted). "
            "Start/swap to the requested model out-of-band, then rerun (resumable)."
        )
    return resident


def chat_call(
    messages: list[dict],
    api_key: str,
    max_tokens: int,
    model: str,
    response_format: dict | None = None,
) -> dict:
    """One streaming chat call. Returns parsed record (raises on transport error)."""
    payload = {
        "model": model,
        "messages": messages,
        "stream": True,
        "stream_options": {"include_usage": True},
        "max_tokens": max_tokens,
    }
    # Only include response_format when explicitly requested; default path is unchanged.
    if response_format is not None:
        payload["response_format"] = response_format
    req = urllib.request.Request(
        API_URL,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
            **auth_headers(api_key),
        },
    )
    t0 = time.perf_counter()
    resp = urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_S)
    request_id = resp.headers.get("X-Request-Id")
    reasoning_parts: list[str] = []
    content_parts: list[str] = []
    ttft_s = None
    usage = None
    finish_reason = None
    with resp:
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[len("data:"):].strip()
            if data == "[DONE]":
                break
            try:
                chunk = json.loads(data)
            except json.JSONDecodeError:
                continue
            if chunk.get("usage"):
                usage = chunk["usage"]
            for choice in chunk.get("choices") or []:
                delta = choice.get("delta") or {}
                rc = delta.get("reasoning_content")
                c = delta.get("content")
                if (rc or c) and ttft_s is None:
                    ttft_s = round(time.perf_counter() - t0, 3)
                if rc:
                    reasoning_parts.append(rc)
                if c:
                    content_parts.append(c)
                if choice.get("finish_reason"):
                    finish_reason = choice["finish_reason"]
    total_s = round(time.perf_counter() - t0, 3)
    reasoning = "".join(reasoning_parts)
    content = "".join(content_parts)
    return {
        "request_id": request_id,
        "ttft_s": ttft_s,
        "total_s": total_s,
        "reasoning_content": reasoning,
        "content": content,
        "usage": usage,
        "finish_reason": finish_reason,
        "cap_hit": finish_reason == "length",
    }


def call_with_retry(
    messages: list[dict],
    api_key: str,
    max_tokens: int,
    model: str,
    response_format: dict | None = None,
) -> tuple[dict, int]:
    """chat_call with up to MAX_RETRIES retries on connection errors.

    On final failure raises an exception with a `.retries` attribute.
    """
    retries = 0
    while True:
        try:
            return chat_call(messages, api_key, max_tokens, model, response_format=response_format), retries
        except urllib.error.HTTPError as exc:
            if exc.code < 500:
                # Non-retriable (e.g. 400 bad schema). Include body for diagnostics.
                body = ""
                try:
                    body = exc.read().decode("utf-8", "replace")[:500]
                except Exception:
                    pass
                detail = f"{exc}"
                if body:
                    detail = f"{detail} | body={body}"
                err = RuntimeError(detail)
                err.retries = retries  # type: ignore[attr-defined]
                raise err from exc
            last = exc
        except (urllib.error.URLError, socket.timeout, TimeoutError, ConnectionError, OSError) as exc:
            last = exc
        if retries >= MAX_RETRIES:
            err = RuntimeError(f"{type(last).__name__}: {last} (after {retries} retries)")
            err.retries = retries  # type: ignore[attr-defined]
            raise err from last
        retries += 1
        time.sleep(2 * retries)  # backoff: 2s, 4s


def extract_python(text: str) -> str:
    m = FENCE_RE.search(text)
    if m:
        return m.group(1)
    # Handle unclosed fence (e.g. cap-hit truncation): strip opening fence line.
    stripped = text.lstrip()
    if stripped.startswith("```"):
        first_nl = stripped.find("\n")
        if first_nl != -1:
            body = stripped[first_nl + 1:]
            # drop a trailing closing fence if present but malformed
            if body.rstrip().endswith("```"):
                body = body.rstrip()[:-3]
            return body
    return text


def run_check(check: dict, content: str | None) -> tuple[bool, str]:
    """Run the task check. Returns (success, detail). Exceptions => failure."""
    try:
        if check["type"] == "pytest_file":
            return _check_pytest_file(check, content or "")
        if content is None:
            return False, "no content"
        if check["type"] == "exact":
            return _check_exact(check, content)
        if check["type"] == "rubric":
            return _check_rubric(check, content)
        return False, f"unknown check type {check['type']!r}"
    except Exception as exc:  # check infrastructure failure = task failure
        return False, f"check error: {type(exc).__name__}: {exc}"


def _check_pytest_file(check: dict, content: str) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix="exp004-") as td:
        target = pathlib.Path(td) / check["target"]
        target.write_text(extract_python(content), encoding="utf-8")
        for name, body in (check.get("files") or {}).items():
            (pathlib.Path(td) / name).write_text(body, encoding="utf-8")
        comp = subprocess.run(
            [sys.executable, "-m", "compileall", "-q", str(target)],
            capture_output=True, text=True, timeout=CHECK_TIMEOUT_S,
        )
        if comp.returncode != 0:
            return False, "compileall failed: " + (comp.stderr or comp.stdout).strip()[:300]
        test_files = [str(pathlib.Path(td) / n) for n in (check.get("files") or {})]
        proc = subprocess.run(
            [sys.executable, "-m", "pytest", "-q", *test_files],
            cwd=td, capture_output=True, text=True, timeout=CHECK_TIMEOUT_S,
        )
        if proc.returncode == 0:
            return True, "compileall + tests passed"
        if "No module named pytest" in (proc.stderr or ""):
            # pytest-less fallback: import each test module, call test_* fns.
            script = (
                "import sys, importlib.util, pathlib\n"
                "td = sys.argv[1]; sys.path.insert(0, td); fail = 0\n"
                "for p in sorted(pathlib.Path(td).glob('test_*.py')):\n"
                "    spec = importlib.util.spec_from_file_location(p.stem, p)\n"
                "    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)\n"
                "    for n in sorted(dir(mod)):\n"
                "        if n.startswith('test_'):\n"
                "            try: getattr(mod, n)()\n"
                "            except Exception as e: fail = 1; print(n, 'FAIL', e)\n"
                "sys.exit(fail)\n"
            )
            proc = subprocess.run(
                [sys.executable, "-c", script, td],
                capture_output=True, text=True, timeout=CHECK_TIMEOUT_S,
            )
            if proc.returncode == 0:
                return True, "compileall + tests passed (fallback runner)"
            return False, "tests failed (fallback): " + (proc.stdout or proc.stderr).strip()[-300:]
        return False, "tests failed: " + (proc.stdout or proc.stderr).strip()[-300:]


def _normalize_text_answer(s: str) -> str:
    s = s.strip()
    # strip simple markdown emphasis/code wrappers
    m = re.fullmatch(r'[*`_]{1,3}\s*(.*?)\s*[*`_]{1,3}', s)
    if m:
        s = m.group(1).strip()
    return s


def _check_exact(check: dict, content: str) -> tuple[bool, str]:
    if check.get("mode") == "json":
        idx = content.find("{")
        if idx < 0:
            return False, "no JSON object in response"
        try:
            obj, _ = json.JSONDecoder().raw_decode(content, idx)
        except json.JSONDecodeError as exc:
            return False, f"invalid JSON: {exc}"
        expected = check["expected"]
        if obj == expected:
            return True, "exact JSON match"
        return False, f"JSON mismatch: got {json.dumps(obj, sort_keys=True)[:200]}"
    expected = str(check["expected"]).strip()
    got = content.strip()
    if _normalize_text_answer(got) == expected:
        return True, "exact match"
    # Accept last non-empty line match (models sometimes include reasoning before
    # a clearly-marked final answer line; prompt requests "last line by itself").
    lines = [ln.strip() for ln in got.splitlines() if ln.strip()]
    if lines and _normalize_text_answer(lines[-1]) == expected:
        return True, "exact match (last line)"
    return False, f"expected {expected!r}, got {got[:200]!r}" 


def _check_rubric(check: dict, content: str) -> tuple[bool, str]:
    # NOTE: rubric success is weaker evidence than executable checks
    # (keyword coverage, not behaviour). See benchmark/README.md.
    low = content.lower()
    missing = [k for k in check["required"] if k.lower() not in low]
    if not missing:
        return True, "rubric keywords covered (weak evidence)"
    return False, "missing keywords: " + ", ".join(missing)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="EXP-004 benchmark runner")
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--modes", default="english,chinese,adaptive")
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--tasks", default=None, help="comma-separated task ids")
    parser.add_argument("--smoke", action="store_true",
                        help="first task only x 3 modes x 1 trial")
    parser.add_argument("--model", default=DEFAULT_MODEL,
                        help=f"model id to call (default: {DEFAULT_MODEL}; D-211 retarget)")
    parser.add_argument("--tasks-file", default=None,
                        help="task JSON file (default: tasks.json next to runner)")
    parser.add_argument("--response-format", choices=["none", "json_object", "json_schema"],
                        default="none",
                        help="structured output format (default: none; payload unchanged)")
    parser.add_argument("--schema-file", default=None,
                        help="JSON schema file (required for --response-format json_schema)")
    args = parser.parse_args(argv)

    tasks_path = pathlib.Path(args.tasks_file) if args.tasks_file else (HERE / "tasks.json")
    if not tasks_path.is_absolute():
        tasks_path = (HERE / tasks_path).resolve() if not (pathlib.Path.cwd() / tasks_path).exists() else (pathlib.Path.cwd() / tasks_path).resolve()
    # Prefer explicit path as-given relative to cwd when it exists, else relative to runner.
    if args.tasks_file:
        cand = pathlib.Path(args.tasks_file)
        tasks_path = cand.resolve() if cand.exists() else (HERE / cand).resolve()
    else:
        tasks_path = HERE / "tasks.json"
    all_tasks = json.loads(tasks_path.read_text(encoding="utf-8"))["tasks"]
    if args.tasks:
        wanted = {t.strip() for t in args.tasks.split(",") if t.strip()}
        all_tasks = [t for t in all_tasks if t["id"] in wanted]
        if not all_tasks:
            parser.error(f"no tasks matched --tasks {args.tasks!r}")
    modes = [m.strip() for m in args.modes.split(",") if m.strip()]
    for m in modes:
        render(m)  # validate mode names early
    trials = 1 if args.smoke else args.trials
    tasks = all_tasks[:1] if args.smoke else all_tasks

    fmt_type, fmt_payload, schema_sha256 = build_response_format(
        args.response_format, args.schema_file)

    run_dir = HERE / "results" / args.run_id
    run_dir.mkdir(parents=True, exist_ok=True)
    calls_path = run_dir / "calls.jsonl"

    api_key = load_api_key()

    # D-211: read-only residency check. NEVER swap/load/unload models.
    resident = require_resident_model(api_key, args.model)
    print(f"resident model check OK: {args.model!r} present (resident count={len(resident)})")

    # Record server sampling defaults once (never logged, never printed).
    props_path = run_dir / "props.json"
    if not props_path.exists():
        props_path.write_text(
            json.dumps(fetch_props(api_key), indent=2), encoding="utf-8")

    # Record environment metadata once.
    meta_path = run_dir / "meta.json"
    if not meta_path.exists():
        git_commit = None
        try:
            git_commit = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=HERE,
                capture_output=True, text=True, timeout=30,
            ).stdout.strip()
        except Exception:
            pass
        meta_path.write_text(json.dumps({
            "run_id": args.run_id,
            "started_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "python": sys.version,
            "git_commit": git_commit,
            "model": args.model,
            "modes": modes,
            "trials": trials,
            "task_ids": [t["id"] for t in tasks],
            "tasks_file": str(tasks_path),
            "smoke": bool(args.smoke),
            "response_format": fmt_type,
            "schema_file": str(pathlib.Path(args.schema_file).resolve()) if args.schema_file else None,
            "schema_sha256": schema_sha256,
            "d211_subject_change": "retargeted from legacy swift-qwen4 to qwen4-local (D-211)",
        }, indent=2), encoding="utf-8")

    # Resume: skip completed (mode, task, trial) pairs.
    done: set[tuple[str, str, int]] = set()
    if calls_path.exists():
        for line in calls_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
                done.add((rec["mode"], rec["task_id"], rec["trial"]))
            except (json.JSONDecodeError, KeyError):
                continue

    total_calls = len(modes) * len(tasks) * trials
    print(f"run {args.run_id}: {len(tasks)} task(s) x {len(modes)} mode(s) x "
          f"{trials} trial(s) = {total_calls} calls ({len(done)} already done)")

    with calls_path.open("a", encoding="utf-8") as out:
        for mode in modes:
            fragment = render(mode)
            for task in tasks:
                for trial in range(1, trials + 1):
                    if (mode, task["id"], trial) in done:
                        print(f"  skip {mode}/{task['id']}/t{trial} (done)")
                        continue
                    messages = [
                        {"role": "system",
                         "content": f"{BASELINE_PREAMBLE}\n\n{fragment}"},
                        {"role": "user", "content": task["prompt"]},
                    ]
                    max_tokens = int(task.get("max_tokens", DEFAULT_MAX_TOKENS))
                    applied_fmt, applied_payload = response_format_for_task(
                        fmt_type, fmt_payload, task)
                    record = {
                        "mode": mode, "task_id": task["id"],
                        "category": task["category"], "trial": trial,
                        "check_type": task["check"]["type"],
                        "response_format": applied_fmt,
                    }
                    try:
                        call, retries = call_with_retry(
                            messages, api_key, max_tokens, args.model,
                            response_format=applied_payload)
                        usage = call["usage"] or {}
                        success, detail = run_check(task["check"], call["content"])
                        record.update({
                            "ok": True, "error": None, "retries": retries,
                            "request_id": call["request_id"],
                            "finish_reason": call["finish_reason"],
                            "cap_hit": call["cap_hit"],
                            "prompt_tokens": usage.get("prompt_tokens"),
                            "completion_tokens": usage.get("completion_tokens"),
                            "total_tokens": usage.get("total_tokens"),
                            "ttft_s": call["ttft_s"], "total_s": call["total_s"],
                            "cjk_reasoning": round(
                                cjk_ratio(call["reasoning_content"]), 4),
                            "cjk_content": round(
                                cjk_ratio(call["content"]), 4),
                            "content_chars": len(call["content"] or ""),
                            "success": success, "check_detail": detail,
                        })
                    except Exception as exc:
                        record.update({
                            "ok": False, "error": f"{type(exc).__name__}: {exc}",
                            "retries": getattr(exc, "retries", 0), "request_id": None,
                            "finish_reason": None, "cap_hit": None,
                            "prompt_tokens": None, "completion_tokens": None,
                            "total_tokens": None, "ttft_s": None, "total_s": None,
                            "cjk_reasoning": None, "cjk_content": None,
                            "content_chars": 0,
                            "success": False, "check_detail": "call failed",
                        })
                    out.write(json.dumps(record, ensure_ascii=False) + "\n")
                    out.flush()
                    print(f"  {mode}/{task['id']}/t{trial}: "
                          f"success={record['success']} "
                          f"completion_tokens={record['completion_tokens']} "
                          f"ttft={record['ttft_s']}s total={record['total_s']}s "
                          f"cjk_r={record['cjk_reasoning']} "
                          f"cjk_c={record['cjk_content']} "
                          f"req={record['request_id']}")
    print(f"done: {calls_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())