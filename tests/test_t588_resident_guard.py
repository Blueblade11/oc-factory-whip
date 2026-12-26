"""T588 (#785): deterministic resident-model safeguard regression tests.

Reproduces the 2026-12-25 T572-P05 incident: Basalt-Ada is resident with
qwen4-local loaded on :8080 and a dispatch tries to pin llama-local/qwen3.5-4b
(llama-swap -> llama-server). Asserts the three deterministic guards:

  1. tools/dispatch-gate.ps1  -> hard BLOCK (exit 3), independent of -DispatchExempt
  2. llama-gpu-guard.ps1      -> refuses to launch llama-server (exit 3, log line)
  3. worker-model-select.ps1  -> excludes GPU-local candidates unless explicitly
                                opted in AND the resident endpoint reports no
                                loaded model (structured resident_conflict output)

Everything is hermetic: a local mock HTTP server emulates GET /v1/models with
the Basalt payload shape (data[]/models[] + status.value). No live services,
no real inferences, no file writes outside temp dirs. The guard script lives at
%USERPROFILE%\\llama-swap\\llama-gpu-guard.ps1 on this host; override with the
T588_LLAMA_GPU_GUARD env var. Guard tests skip when the script is absent.

Run with either:
    pytest tests/test_t588_resident_guard.py
    python tests/test_t588_resident_guard.py
"""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

REPO_ROOT = Path(__file__).resolve().parent.parent
DISPATCH_GATE = REPO_ROOT / "tools" / "dispatch-gate.ps1"
SELECTOR = REPO_ROOT / "modules" / "factory-tools" / "tools" / "worker-model-select.ps1"
REGISTRY_DIR = REPO_ROOT / "docs" / "registries" / "worker-models"
DEFAULT_GUARD = Path(r"C:\Users\Blu\llama-swap\llama-gpu-guard.ps1")
BASE_NOW = "2026-12-26T12:00:00Z"
API_KEY = "test-key"


def _pwsh():
    return shutil.which("pwsh") or shutil.which("powershell")


def _guard_path():
    override = os.environ.get("T588_LLAMA_GPU_GUARD")
    candidate = Path(override) if override else DEFAULT_GUARD
    return candidate if candidate.is_file() else None


def _skip(message):
    try:
        import pytest  # type: ignore
        pytest.skip(message)
    except ImportError:
        print(f"SKIP: {message}")


def _write_key(tmp: Path) -> Path:
    key_file = tmp / "api-key.txt"
    key_file.write_text(API_KEY + "\n", encoding="utf-8")
    return key_file


def _run(cmd, env=None, timeout=90):
    full_env = os.environ.copy()
    for var in (
        "DISPATCH_GATE_REQUESTED_MODEL",
        "DISPATCH_GATE_REQUESTED_PROVIDER",
    ):
        full_env.pop(var, None)
    if env:
        full_env.update(env)
    proc = subprocess.run(
        cmd, capture_output=True, text=True, timeout=timeout, env=full_env
    )
    return proc.returncode, proc.stdout, proc.stderr


def _parse_json(stdout: str):
    start = stdout.find("{")
    end = stdout.rfind("}")
    if start < 0 or end < 0:
        raise AssertionError(f"no JSON object in output: {stdout!r}")
    return json.loads(stdout[start : end + 1])


class _MockBasaltHandler(BaseHTTPRequestHandler):
    server_version = "T588MockBasalt/1.0"

    def _send(self, code, body=b"", content_type="application/json"):
        self.send_response(code)
        if body:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        state = self.server.state
        state.requests += 1
        if self.path.split("?", 1)[0] != "/v1/models":
            self._send(404, b'{"error":"not found"}')
            return
        expected = f"Bearer {state.api_key}"
        if self.headers.get("Authorization", "") != expected:
            self._send(401, b'{"error":"unauthorized"}')
            return
        if state.mode == "error":
            self._send(500, b"internal error")
            return
        if state.mode == "garbage":
            self._send(200, b"not-json")
            return
        if state.mode == "loaded":
            entry = {"id": state.resident_id, "status": {"value": "loaded"}}
            payload = {"object": "list", "data": [entry], "models": [entry]}
        elif state.mode == "asleep":
            entry = {"id": state.resident_id, "status": {"value": "asleep"}}
            payload = {"object": "list", "data": [entry], "models": [entry]}
        else:  # none
            payload = {"object": "list", "data": [], "models": []}
        self._send(200, json.dumps(payload).encode("utf-8"))

    def log_message(self, *args):  # silence test server noise
        pass


@contextlib.contextmanager
def mock_basalt(mode="loaded", resident_id="qwen4-local", api_key=API_KEY):
    server = ThreadingHTTPServer(("127.0.0.1", 0), _MockBasaltHandler)
    server.state = SimpleNamespace(
        mode=mode, resident_id=resident_id, api_key=api_key, requests=0
    )
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}", server.state
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)


def closed_port_url() -> str:
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return f"http://127.0.0.1:{port}"


def run_gate(tmp: Path, basalt_url: str, key_file: Path, extra=(), env=None):
    pwsh = _pwsh()
    if not pwsh:
        raise AssertionError("PowerShell host (pwsh) not found")
    cmd = [
        pwsh,
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(DISPATCH_GATE),
        "-Json",
        "-NoRecord",
        "-OwnerStatePath",
        str(tmp / "no-owner.json"),
        "-TurboPolicyPath",
        str(tmp / "no-turbo.json"),
        "-StatePath",
        str(tmp / "state.json"),
        "-QueuePath",
        str(tmp / "queue.json"),
        "-BaselinePath",
        str(tmp / "baseline.json"),
        "-ModelDriftGuardPath",
        str(tmp / "no-drift-guard.ps1"),
        "-BasaltUrl",
        basalt_url,
        "-BasaltKeyFile",
        str(key_file),
        "-CpuPercent",
        "5",
        "-WaveThreads",
        "5",
        "-WaveProcs",
        "1",
        "-LogicalCpus",
        "8",
        "-PagesInputPerSec",
        "0",
        "-AvailableMB",
        "16384",
        "-TotalMB",
        "32768",
        "-MemoryCompressionMB",
        "0",
        *extra,
    ]
    return _run(cmd, env=env)


def run_selector(
    tmp: Path,
    basalt_url: str,
    key_file: Path,
    repo_root: Path = REPO_ROOT,
    extra=(),
):
    pwsh = _pwsh()
    if not pwsh:
        raise AssertionError("PowerShell host (pwsh) not found")
    host_profile = tmp / "host-profile.json"
    host_profile.write_text(
        json.dumps(
            {
                "schema_version": "1.0",
                "name": "t588-test-host",
                "free_rotation": {"providers": ["opencode-go"]},
                "chains": {"depth1": [], "depth2": [], "escalation": []},
                "local": {
                    "url": basalt_url,
                    "api_key_file": str(key_file),
                    "providers": ["basalt", "llama-local"],
                },
            }
        ),
        encoding="utf-8",
    )
    selector = repo_root / "modules" / "factory-tools" / "tools" / "worker-model-select.ps1"
    registry_dir = repo_root / "docs" / "registries" / "worker-models"
    cmd = [
        pwsh,
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(selector),
        "-HostProfilePath",
        str(host_profile),
        "-RegistryDir",
        str(registry_dir),
        "-Now",
        BASE_NOW,
        "-Depth",
        "2",
        "-ProbeLocal",
        "-LocalApiKeyFile",
        str(key_file),
        "-NoRotationAdvance",
        "-RotationStatePath",
        str(tmp / "rotation.json"),
        "-CooldownStatePath",
        str(tmp / "cooldown.json"),
        "-ProviderHealthStatePath",
        str(tmp / "health.json"),
        *extra,
    ]
    return _run(cmd)


def run_guard(tmp: Path, basalt_url: str, key_file: Path, extra=()):
    guard = _guard_path()
    if guard is None:
        _skip(f"llama-gpu-guard.ps1 not found at {DEFAULT_GUARD}")
    pwsh = _pwsh()
    if not pwsh:
        _skip("PowerShell host (pwsh) not found")
    log_path = tmp / "gpu-guard.log"
    cmd = [
        pwsh,
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(guard),
        "-Upstream",
        basalt_url,
        "-ApiKeyFile",
        str(key_file),
        "-LogPath",
        str(log_path),
        *extra,
    ]
    rc, out, err = _run(cmd)
    log_text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
    return rc, out, err, log_text


# ---------------------------------------------------------------------------
# 1. dispatch-gate.ps1: hard resident BLOCK (exit 3)
# ---------------------------------------------------------------------------


def test_t572_p05_dispatch_gate_blocks_llama_local_while_resident_loaded():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, state):
            rc, out, err = run_gate(
                tmp,
                url,
                key,
                [
                    "-RequestedModel",
                    "llama-local/qwen3.5-4b",
                    "-RequestedProvider",
                    "llama-local",
                ],
            )
            assert rc == 3, f"expected BLOCK exit 3, got {rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "BLOCK"
            assert payload["recommendedDelaySec"] == 0
            assert (
                "resident-model conflict: Basalt 'qwen4-local' is loaded on :8080; "
                "one-model-resident invariant" in payload["reason"]
            ), payload["reason"]
            assert "qwen4-local" in payload["residentModels"]
            assert state.requests >= 1


def test_dispatch_gate_env_fallback_blocks_llama_local():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, _err = run_gate(
                tmp,
                url,
                key,
                env={
                    "DISPATCH_GATE_REQUESTED_MODEL": "llama-local/qwen3.5-4b",
                    "DISPATCH_GATE_REQUESTED_PROVIDER": "llama-local",
                },
            )
            assert rc == 3, f"expected BLOCK exit 3, got {rc}; out={out}"
            payload = _parse_json(out)
            assert payload["verdict"] == "BLOCK"
            assert "resident-model conflict" in payload["reason"]


def test_dispatch_gate_block_not_bypassed_by_dispatch_exempt():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, _err = run_gate(
                tmp,
                url,
                key,
                [
                    "-RequestedModel",
                    "llama-local/qwen3.5-4b",
                    "-DispatchExempt",
                ],
            )
            assert rc == 3, f"-DispatchExempt must not bypass BLOCK; rc={rc}; out={out}"
            payload = _parse_json(out)
            assert payload["verdict"] == "BLOCK"
            assert "resident-model conflict" in payload["reason"]


def test_dispatch_gate_basalt_unreachable_fails_closed():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        rc, out, _err = run_gate(
            tmp,
            closed_port_url(),
            key,
            ["-RequestedModel", "llama-local/qwen3.5-4b"],
        )
        assert rc == 3, f"expected fail-closed BLOCK exit 3, got {rc}; out={out}"
        payload = _parse_json(out)
        assert payload["verdict"] == "BLOCK"
        assert "basalt unreachable; cannot verify residency" in payload["reason"]
        assert payload["residency"]["checked"] is False


def test_dispatch_gate_allows_current_resident_basalt_model():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, state):
            rc, out, err = run_gate(
                tmp, url, key, ["-RequestedModel", "basalt/qwen4-local"]
            )
            assert rc == 0, f"same resident model must not be blocked; rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "GO"
            assert state.requests >= 1


def test_dispatch_gate_blocks_resident_model_change():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, _err = run_gate(
                tmp, url, key, ["-RequestedModel", "basalt/qwen4-workers"]
            )
            assert rc == 3, f"resident model change should BLOCK; rc={rc}; out={out}"
            payload = _parse_json(out)
            assert payload["verdict"] == "BLOCK"
            assert "resident-model conflict" in payload["reason"]


def test_dispatch_gate_remote_model_not_blocked_while_resident_loaded():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, err = run_gate(
                tmp,
                url,
                key,
                ["-RequestedModel", "opencode-go/hy4-flash", "-RequestedProvider", "opencode-go"],
            )
            assert rc == 0, f"remote model must not be residency-blocked; rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "GO"


def test_dispatch_gate_no_resident_loaded_allows_llama_local():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("none") as (url, _state):
            rc, out, err = run_gate(
                tmp, url, key, ["-RequestedModel", "llama-local/qwen3.5-4b"]
            )
            assert rc == 0, f"no loaded resident => no conflict; rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "GO"


def test_dispatch_gate_no_requested_model_keeps_legacy_behaviour_no_probe():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, state):
            rc, out, err = run_gate(tmp, url, key, [])
            assert rc == 0, f"no requested model => unchanged GO; rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "GO"
            assert state.requests == 0, "residency probe must not run without a requested model"


# ---------------------------------------------------------------------------
# 2. llama-gpu-guard.ps1: refuse to launch llama-server while resident loaded
# ---------------------------------------------------------------------------


def test_llama_gpu_guard_check_refuses_when_basalt_resident_loaded():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, err, log_text = run_guard(tmp, url, key, ["-Check"])
            assert rc == 3, f"expected REFUSE exit 3, got {rc}; out={out} err={err}"
            assert "[REFUSE]" in log_text
            assert (
                "resident-model conflict: Basalt 'qwen4-local' is loaded on :8080; "
                "one-model-resident invariant" in log_text
            ), log_text
            assert "llama-server NOT started" in log_text


def test_llama_gpu_guard_launch_refused_does_not_spawn_process():
    guard = _guard_path()
    if guard is None:
        _skip(f"llama-gpu-guard.ps1 not found at {DEFAULT_GUARD}")
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        marker_script = tmp / "marker.py"
        marker_file = tmp / "marker.txt"
        marker_script.write_text(
            "import pathlib, sys\npathlib.Path(sys.argv[1]).write_text('spawned')\n",
            encoding="utf-8",
        )
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, err, log_text = run_guard(
                tmp,
                url,
                key,
                ["-Exe", sys.executable, sys.executable, str(marker_script), str(marker_file)],
            )
            assert rc == 3, f"expected REFUSE exit 3, got {rc}; out={out} err={err}"
            assert not marker_file.exists(), "guard launched the command despite resident conflict"
            assert "[REFUSE]" in log_text


def test_llama_gpu_guard_fail_closed_when_basalt_unreachable():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        rc, out, err, log_text = run_guard(tmp, closed_port_url(), key, ["-Check"])
        assert rc == 3, f"expected fail-closed exit 3, got {rc}; out={out} err={err}"
        assert "basalt unreachable; cannot verify residency" in log_text


def test_llama_gpu_guard_allows_and_passes_identical_args_when_no_resident():
    guard = _guard_path()
    if guard is None:
        _skip(f"llama-gpu-guard.ps1 not found at {DEFAULT_GUARD}")
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        marker_script = tmp / "echo_args.py"
        marker_file = tmp / "args.json"
        marker_script.write_text(
            "import json, pathlib, sys\n"
            "pathlib.Path(sys.argv[1]).write_text(json.dumps(sys.argv[2:]))\n",
            encoding="utf-8",
        )
        expected_args = ["--model", "x.gguf", "--port", "5800", "--jinja"]
        with mock_basalt("none") as (url, _state):
            rc, out, err, log_text = run_guard(
                tmp,
                url,
                key,
                [
                    "-Exe",
                    sys.executable,
                    sys.executable,
                    str(marker_script),
                    str(marker_file),
                    *expected_args,
                ],
            )
            assert rc == 0, f"expected launch exit 0, got {rc}; out={out} err={err}"
            assert "[ALLOW]" in log_text
            assert json.loads(marker_file.read_text(encoding="utf-8")) == expected_args


def test_llama_gpu_guard_whatif_check_allows_when_no_resident(capsys=None):
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("asleep", "qwen4-local") as (url, _state):
            rc, out, err, log_text = run_guard(tmp, url, key, ["-WhatIf"])
            assert rc == 0, f"asleep is not loaded; rc={rc}; out={out} err={err}"
            assert "ALLOW-CHECK" in log_text


# ---------------------------------------------------------------------------
# 3. worker-model-select.ps1: residency-safe opt-in GPU-local candidates
# ---------------------------------------------------------------------------


def test_selector_excludes_llama_local_when_resident_loaded():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, err = run_selector(tmp, url, key, extra=["-AllowLocalGpu"])
            assert rc == 0, f"selector failed rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            chain = payload["fallback_chain"]
            assert "llama-local/qwen3.5-4b" not in chain
            assert "llama-local/qwen3.5-9b" not in chain
            assert "basalt/qwen4-local" in chain, "matching resident model stays usable"
            rc_info = payload["resident_conflict"]
            assert rc_info["checked"] is True
            assert "qwen4-local" in rc_info["loaded_models"]
            assert "llama-local/qwen3.5-4b" in rc_info["excluded"]
            assert "resident_conflict" in rc_info["reason"]
            assert any("resident_conflict" in r for r in payload["reasons"])


def test_selector_gpu_local_requires_opt_in_even_when_no_resident():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("none") as (url, _state):
            rc, out, err = run_selector(tmp, url, key)
            assert rc == 0, f"selector failed rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            chain = payload["fallback_chain"]
            assert "llama-local/qwen3.5-4b" not in chain
            assert "llama-local/qwen3.5-9b" not in chain
            rc_info = payload["resident_conflict"]
            assert rc_info["checked"] is True
            assert rc_info["loaded_models"] == []
            assert rc_info["gpu_local_opt_in"] is False
            assert "llama-local/qwen3.5-4b" in rc_info["excluded"]
            assert "-AllowLocalGpu" in rc_info["reason"]


def test_selector_gpu_local_opt_in_allowed_when_no_resident_loaded():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("none") as (url, _state):
            rc, out, err = run_selector(tmp, url, key, extra=["-AllowLocalGpu"])
            assert rc == 0, f"selector failed rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            chain = payload["fallback_chain"]
            assert "llama-local/qwen3.5-4b" in chain
            assert "llama-local/qwen3.5-9b" in chain
            rc_info = payload["resident_conflict"]
            assert rc_info["checked"] is True
            assert rc_info["loaded_models"] == []
            assert rc_info["gpu_local_opt_in"] is True
            assert rc_info["excluded"] == []
            assert rc_info["reason"] is None


def test_selector_gpu_local_opt_in_fails_closed_when_residency_unverified():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("error") as (url, _state):
            rc, out, err = run_selector(tmp, url, key, extra=["-AllowLocalGpu"])
            assert rc == 0, f"selector failed rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            chain = payload["fallback_chain"]
            assert "llama-local/qwen3.5-4b" not in chain
            rc_info = payload["resident_conflict"]
            assert rc_info["checked"] is False
            assert "llama-local/qwen3.5-4b" in rc_info["excluded"]
            assert "cannot verify local residency" in rc_info["reason"]


def test_selector_backward_compatible_output_shape_for_normal_selection():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("none") as (url, _state):
            rc, out, err = run_selector(tmp, url, key)
            assert rc == 0, f"selector failed rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            for field in (
                "selected_model",
                "fallback_chain",
                "tier",
                "reasons",
                "candidates",
                "candidate_categories",
                "category_buckets",
                "local_availability",
                "deepseek_gate",
            ):
                assert field in payload, f"missing backward-compatible field {field}"
            assert payload["selected_model"] == "basalt/qwen4-local"
            assert payload["tier"] == "local"


if __name__ == "__main__":
    tests = [
        (name, obj)
        for name, obj in sorted(globals().items())
        if name.startswith("test_") and callable(obj)
    ]
    failed = 0
    skipped = 0
    for name, fn in tests:
        try:
            fn()
            print(f"PASS {name}")
        except BaseException as exc:  # noqa: BLE001
            if exc.__class__.__name__ in ("Skipped", "OutcomeException"):
                skipped += 1
                print(f"SKIP {name}: {exc}")
            else:
                failed += 1
                print(f"FAIL {name}: {exc!r}")
    print(f"RESULT: {len(tests) - failed - skipped} passed, {failed} failed, {skipped} skipped")
    sys.exit(1 if failed else 0)
