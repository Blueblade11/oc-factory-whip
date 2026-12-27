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
from datetime import datetime, timezone
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

REPO_ROOT = Path(__file__).resolve().parent.parent
DISPATCH_GATE = REPO_ROOT / "tools" / "dispatch-gate.ps1"
SELECTOR = REPO_ROOT / "modules" / "factory-tools" / "tools" / "worker-model-select.ps1"
REGISTRY_DIR = REPO_ROOT / "docs" / "registries" / "worker-models"
DEFAULT_GUARD = Path(r"C:\Users\<user>\llama-swap\llama-gpu-guard.ps1")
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
        if state.mode in (
            "loaded",
            "loading",
            "asleep",
            "unloaded",
            "active",
            "resident",
            "running",
        ):
            entry = {"id": state.resident_id, "status": {"value": state.mode}}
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


def run_gate(
    tmp: Path,
    basalt_url: str,
    key_file: Path,
    extra=(),
    env=None,
    gate_script=DISPATCH_GATE,
):
    pwsh = _pwsh()
    if not pwsh:
        raise AssertionError("PowerShell host (pwsh) not found")
    # T569 (#748): default-on owner lease - the gate now fails closed with
    # verdict NO-OWNER (exit 2) when no live lease exists. Pin a hermetic live
    # owner fixture matching the explicit caller identity so the residency
    # assertions below reach the throttle/probe branches.
    owner_path = tmp / "owner-live.json"
    owner_now = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    owner_path.write_text(
        json.dumps(
            {
                "sessionID": "t588-suite",
                "host": "t588-test-host",
                "pid": 0,
                "acquiredAt": owner_now,
                "heartbeatAt": owner_now,
            }
        ),
        encoding="utf-8",
    )
    cmd = [
        pwsh,
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(gate_script),
        "-Json",
        "-NoRecord",
        "-OwnerStatePath",
        str(owner_path),
        "-SessionID",
        "t588-suite",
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


def test_dispatch_gate_malformed_llama_local_ids_block():
    # T900/F4: malformed/alias ids must classify GPU-local and BLOCK.
    malformed_ids = [
        "local/llama-local/qwen3.5-4b",
        "llama-local",
        "local/llama-local/qwen3.5-9b",
        "meta/local/llama-local/qwen3.5-4b#low",
    ]
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            for model_id in malformed_ids:
                rc, out, err = run_gate(tmp, url, key, ["-RequestedModel", model_id])
                assert rc == 3, f"{model_id!r} must BLOCK exit 3, got {rc}; out={out} err={err}"
                payload = _parse_json(out)
                assert payload["verdict"] == "BLOCK", model_id
                assert "resident-model conflict" in payload["reason"], model_id


def test_dispatch_gate_malformed_bare_llama_local_provider_blocks():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, _err = run_gate(
                tmp,
                url,
                key,
                [
                    "-RequestedProvider",
                    "llama-local",
                    "-RequestedModel",
                    "qwen3.5-9b",
                    "-DispatchExempt",
                ],
            )
            assert rc == 3, f"malformed/provider-only id must BLOCK even with exempt; rc={rc}; out={out}"
            payload = _parse_json(out)
            assert payload["verdict"] == "BLOCK"


def test_dispatch_gate_wrappers_forward_requested_model():
    fast = REPO_ROOT / "tools" / "dispatch-gate-fast.ps1"
    exempt = REPO_ROOT / "tools" / "dispatch-gate-exempt.ps1"
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, state):
            rc, out, err = run_gate(
                tmp,
                url,
                key,
                ["-RequestedModel", "llama-local/qwen3.5-4b"],
                gate_script=fast,
            )
            assert rc == 3, f"dispatch-gate-fast must forward -RequestedModel; rc={rc}; out={out} err={err}"
            assert _parse_json(out)["verdict"] == "BLOCK"
            assert state.requests >= 1
            rc2, out2, err2 = run_gate(
                tmp,
                url,
                key,
                ["-RequestedModel", "llama-local/qwen3.5-4b"],
                gate_script=exempt,
            )
            assert rc2 == 3, f"dispatch-gate-exempt must forward -RequestedModel; rc={rc2}; out={out2} err={err2}"
            assert _parse_json(out2)["verdict"] == "BLOCK"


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


def test_llama_gpu_guard_refuses_when_resident_loading_fixture():
    # T900/F2: 'loading' is an occupied status and must REFUSE exit 3.
    guard = _guard_path()
    if guard is None:
        _skip(f"llama-gpu-guard.ps1 not found at {DEFAULT_GUARD}")
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        fixture = tmp / "models-loading.json"
        fixture.write_text(
            json.dumps(
                {
                    "object": "list",
                    "data": [
                        {"id": "qwen4-local", "status": {"value": "loading"}}
                    ],
                    "models": [
                        {"id": "qwen4-local", "status": {"value": "loading"}}
                    ],
                }
            ),
            encoding="utf-8",
        )
        log_path = tmp / "gpu-guard.log"
        pwsh = _pwsh()
        rc, out, err = _run(
            [
                pwsh,
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(guard),
                "-WhatIf",
                "-StatusFixturePath",
                str(fixture),
                "-LogPath",
                str(log_path),
            ]
        )
        log_text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
        assert rc == 3, f"loading status must REFUSE exit 3, got {rc}; out={out} err={err}"
        assert "[REFUSE]" in log_text
        assert "resident-model conflict: Basalt 'qwen4-local' is loaded on :8080" in log_text


# ---------------------------------------------------------------------------
# 2b. basalt-resident-watchdog.ps1: read-only process-level watchdog (F1)
# ---------------------------------------------------------------------------

WATCHDOG = REPO_ROOT / "tools" / "basalt-resident-watchdog.ps1"


def run_watchdog(
    tmp: Path,
    basalt_url: str,
    key_file: Path,
    process_names=None,
    extra=(),
):
    pwsh = _pwsh()
    if not pwsh:
        raise AssertionError("PowerShell host (pwsh) not found")
    proc_fixture = tmp / "processes.txt"
    if process_names is not None:
        proc_fixture.write_text("\n".join(process_names) + ("\n" if process_names else ""), encoding="utf-8")
    log_path = tmp / "watchdog.log"
    cmd = [
        pwsh,
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(WATCHDOG),
        "-Json",
        "-BasaltUrl",
        basalt_url,
        "-BasaltKeyFile",
        str(key_file),
        "-ProcessListFixturePath",
        str(proc_fixture),
        "-LogPath",
        str(log_path),
        *extra,
    ]
    rc, out, err = _run(cmd)
    log_text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
    return rc, out, err, log_text


def test_watchdog_alerts_when_resident_occupied_and_llama_server_running():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, err, log_text = run_watchdog(
                tmp, url, key, ["python.exe", "llama-server.exe", "explorer.exe"]
            )
            assert rc == 2, f"expected ALERT exit 2, got {rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "ALERT"
            assert "qwen4-local" in payload["basalt_occupied"]
            assert "llama-server.exe" in payload["llama_server_processes"]
            assert "[basalt-resident-watchdog] ALERT" in log_text
            assert "resident-conflict: Basalt 'qwen4-local' is occupied on :8080 AND llama-server process running" in log_text
            assert log_text.rstrip().endswith("read-only alert (no action taken)")


def test_watchdog_clean_when_resident_occupied_but_no_llama_server():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loaded", "qwen4-local") as (url, _state):
            rc, out, err, log_text = run_watchdog(tmp, url, key, ["python.exe", "pwsh.exe"])
            assert rc == 0, f"no conflicting process => clean exit 0; rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "OK"
            assert payload["llama_server_processes"] == []
            assert "ALERT" not in log_text


def test_watchdog_clean_when_no_resident_but_llama_server_running():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("none") as (url, _state):
            rc, out, err, log_text = run_watchdog(tmp, url, key, ["llama-server.exe"])
            assert rc == 0, f"no occupied resident => clean exit 0; rc={rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "OK"
            assert payload["basalt_occupied"] == []
            assert "ALERT" not in log_text


def test_watchdog_loading_status_counts_as_occupied_and_alerts():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        with mock_basalt("loading", "qwen4-local") as (url, _state):
            rc, out, err, log_text = run_watchdog(tmp, url, key, ["llama-server.exe"])
            assert rc == 2, f"loading + llama-server must ALERT exit 2, got {rc}; out={out} err={err}"
            payload = _parse_json(out)
            assert payload["verdict"] == "ALERT"
            assert "qwen4-local" in payload["basalt_occupied"]
            assert "ALERT" in log_text


def test_watchdog_unknown_when_basalt_unreachable():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        key = _write_key(tmp)
        rc, out, err, log_text = run_watchdog(tmp, closed_port_url(), key, ["llama-server.exe"])
        assert rc == 3, f"unverifiable basalt => UNKNOWN exit 3; rc={rc}; out={out} err={err}"
        payload = _parse_json(out)
        assert payload["verdict"] == "UNKNOWN"
        assert "UNKNOWN" in log_text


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
            # T900/F7: resident-replacing request is reported as such, not gpu-local.
            assert "basalt/qwen4-workers" not in chain
            assert "basalt/qwen4-workers" in rc_info["excluded"]
            assert "would be replaced by basalt/qwen4-workers" in rc_info["reason"]
            assert "GPU-local basalt/qwen4-workers" not in rc_info["reason"]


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


# ---------------------------------------------------------------------------
# 4. Dispatch call-site wiring (T900/F3): auto-dispatch + agent-budget forward
#    the requested model to dispatch-gate.ps1.
# ---------------------------------------------------------------------------


def _ps_quote(text: str) -> str:
    return text.replace("'", "''")


def _write_gate_stub(root: Path, record_path: Path, exit_code: int, verdict="GO", reason="stub"):
    tools_dir = root / "tools"
    tools_dir.mkdir(parents=True, exist_ok=True)
    gate = tools_dir / "dispatch-gate.ps1"
    body = (
        "$argList = @($args)\n"
        f"[System.IO.File]::WriteAllText('{_ps_quote(str(record_path))}', ($argList -join \"`n\"))\n"
        f"Write-Output '{_ps_quote(json.dumps({'verdict': verdict, 'reason': reason}))}'\n"
        f"exit {exit_code}\n"
    )
    gate.write_text(body, encoding="utf-8")
    return gate


def test_auto_dispatch_forwards_requested_model_provider_to_gate():
    source = (REPO_ROOT / "tools" / "auto-dispatch.ps1").read_text(encoding="utf-8")
    assert "Invoke-AdDispatchGateFast -RepoRoot $repoRoot -RequestedModel $rm" in source
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        # GO path
        root_go = tmp / "root-go"
        rec_go = root_go / "recorded.txt"
        _write_gate_stub(root_go, rec_go, 0)
        snippet_go = (
            f". '{_ps_quote(str(REPO_ROOT / 'tools' / 'auto-dispatch.ps1'))}'\n"
            f"$v = Invoke-AdDispatchGateFast -RepoRoot '{_ps_quote(str(root_go))}' "
            "-RequestedModel 'llama-local/qwen3.5-4b' -RequestedProvider 'llama-local'\n"
            "Write-Output \"VERDICT=$v\"\n"
        )
        rc, out, err = _run(
            [_pwsh(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", snippet_go]
        )
        assert rc == 0, f"auto-dispatch snippet failed rc={rc}; out={out} err={err}"
        assert "VERDICT=GO" in out, out
        recorded = rec_go.read_text(encoding="utf-8").splitlines()
        assert "-RequestedModel" in recorded and "llama-local/qwen3.5-4b" in recorded, recorded
        assert "-RequestedProvider" in recorded and "llama-local" in recorded, recorded
        # BLOCK (gate exit 3) -> auto-dispatch HOLD
        root_block = tmp / "root-block"
        rec_block = root_block / "recorded.txt"
        _write_gate_stub(root_block, rec_block, 3, verdict="BLOCK", reason="resident-model conflict")
        snippet_block = (
            f". '{_ps_quote(str(REPO_ROOT / 'tools' / 'auto-dispatch.ps1'))}'\n"
            f"$v = Invoke-AdDispatchGateFast -RepoRoot '{_ps_quote(str(root_block))}' "
            "-RequestedModel 'local/llama-local/qwen3.5-4b'\n"
            "Write-Output \"VERDICT=$v\"\n"
        )
        rc2, out2, err2 = _run(
            [_pwsh(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", snippet_block]
        )
        assert rc2 == 0, f"auto-dispatch snippet failed rc={rc2}; out={out2} err={err2}"
        assert "VERDICT=HOLD" in out2, out2
        recorded_block = rec_block.read_text(encoding="utf-8").splitlines()
        assert "local/llama-local/qwen3.5-4b" in recorded_block, recorded_block
        # Legacy call with no requested model passes no requested flags
        root_legacy = tmp / "root-legacy"
        rec_legacy = root_legacy / "recorded.txt"
        _write_gate_stub(root_legacy, rec_legacy, 0)
        snippet_legacy = (
            f". '{_ps_quote(str(REPO_ROOT / 'tools' / 'auto-dispatch.ps1'))}'\n"
            f"$v = Invoke-AdDispatchGateFast -RepoRoot '{_ps_quote(str(root_legacy))}'\n"
            "Write-Output \"VERDICT=$v\"\n"
        )
        rc3, out3, err3 = _run(
            [_pwsh(), "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", snippet_legacy]
        )
        assert rc3 == 0 and "VERDICT=GO" in out3, f"rc={rc3}; out={out3} err={err3}"
        legacy_args = rec_legacy.read_text(encoding="utf-8").splitlines()
        assert "-NoRecord" in legacy_args and "-ChildKind" in legacy_args, legacy_args
        assert "-RequestedModel" not in legacy_args and "-RequestedProvider" not in legacy_args, legacy_args


def _run_agent_budget(tmp: Path, gate_stub: Path, extra_args):
    state_path = tmp / f"budget-{uuid.uuid4().hex[:10]}.json"
    cmd = [
        _pwsh(),
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        str(REPO_ROOT / "tools" / "agent-budget.ps1"),
        "-Acquire",
        "-Kind",
        "top-level",
        "-Owner",
        "t588-owner",
        "-TaskId",
        "T588-T",
        "-StatePath",
        str(state_path),
        "-GateScriptPath",
        str(gate_stub),
        *extra_args,
    ]
    rc, out, err = _run(cmd)
    return rc, out, err, state_path


def test_agent_budget_forwards_requested_model_and_provider_to_gate():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        rec = tmp / "gate-args.txt"
        gate = _write_gate_stub(tmp / "stub-repo", rec, 0)
        rc, out, err, _state = _run_agent_budget(
            tmp,
            gate,
            ["-RequestedModel", "llama-local/qwen3.5-4b", "-RequestedProvider", "llama-local"],
        )
        assert rc == 0, f"agent-budget GO acquire failed rc={rc}; out={out} err={err}"
        assert "slot-" in out, out
        recorded = rec.read_text(encoding="utf-8").splitlines()
        assert "-RequestedModel" in recorded and "llama-local/qwen3.5-4b" in recorded, recorded
        assert "-RequestedProvider" in recorded and "llama-local" in recorded, recorded


def test_agent_budget_requested_model_block_refused_even_with_dispatch_exempt():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        rec = tmp / "gate-args-block.txt"
        gate = _write_gate_stub(
            tmp / "stub-block",
            rec,
            3,
            verdict="BLOCK",
            reason="resident-model conflict: Basalt 'qwen4-local' is loaded on :8080; one-model-resident invariant",
        )
        rc, out, err, state = _run_agent_budget(
            tmp,
            gate,
            ["-DispatchExempt", "-RequestedModel", "llama-local/qwen3.5-4b"],
        )
        combined = out + "\n" + err
        assert rc == 2, f"BLOCK should refuse acquire exit 2, got rc={rc}; out={combined}"
        assert "resident-model conflict" in combined, combined
        recorded = rec.read_text(encoding="utf-8").splitlines()
        assert "-DispatchExempt" in recorded and "-RequestedModel" in recorded, recorded
        if state.exists():
            state_obj = json.loads(state.read_text(encoding="utf-8"))
            assert not state_obj.get("slots"), "no slot may be granted on residency BLOCK"


def test_agent_budget_dispatch_exempt_without_requested_model_skips_gate():
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        rec = tmp / "gate-args-exempt-legacy.txt"
        gate = _write_gate_stub(tmp / "stub-legacy", rec, 0)
        rc, out, err, _state = _run_agent_budget(tmp, gate, ["-DispatchExempt"])
        assert rc == 0, f"legacy exempt acquire must succeed rc={rc}; out={out} err={err}"
        assert "slot-" in out, out
        assert not rec.exists(), "legacy -DispatchExempt (no requested model) must not invoke the gate"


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
