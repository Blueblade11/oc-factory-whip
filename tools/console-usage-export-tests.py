#!/usr/bin/env python3
"""Hermetic tests for console-usage-export.py (T240/#332).

Covers: URL/range construction, period validation, token loading/redaction,
and failure paths (missing token, bad range, HTTP/network errors, bad payload).
No network, no real console token.
"""
import io
import json
import os
import subprocess
import sys
import tempfile
import urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "console-usage-export.py")
PY = sys.executable

passed = 0
failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL:", msg)


def load_module():
    import importlib.util
    spec = importlib.util.spec_from_file_location("console_usage_export", TOOL)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


def main():
    mod = load_module()

    # 1. range validation / URL construction
    check(mod.validate_range("7d") == "7d", "validate_range 7d")
    check(mod.validate_range("30D") == "30d", "validate_range normalizes case")
    check(mod.validate_range(" 90d ") == "90d", "validate_range trims")
    for bad in ("", "1d", "14d", "7", "90days", "all", "7d;drop"):
        try:
            mod.validate_range(bad)
            check(False, f"validate_range should reject {bad!r}")
        except ValueError as e:
            check("invalid range" in str(e), f"validate_range error message for {bad!r}")
    url = mod.build_export_url("https://opencode.ai/console/api/v2/usage/export", "7d")
    check(url == "https://opencode.ai/console/api/v2/usage/export?range=7d", f"url 7d (got {url})")
    url30 = mod.build_export_url("https://opencode.ai/console/api/v2/usage/export?foo=1", "30d")
    check("range=30d" in url30 and "foo=1" in url30, f"url preserves existing query (got {url30})")
    url90 = mod.build_export_url("https://opencode.ai/console/api/v2/usage/export?range=7d&x=1", "90d")
    check(url90.count("range=") == 1 and "range=90d" in url90, f"url replaces existing range (got {url90})")
    for bad_url in ("", "ftp://x/y", "not-a-url", "/relative"):
        try:
            mod.build_export_url(bad_url, "7d")
            check(False, f"build_export_url should reject {bad_url!r}")
        except ValueError:
            check(True, f"build_export_url rejects {bad_url!r}")

    # 2. token loading (env / file) - no token logged
    old = os.environ.pop("OPENCODE_CONSOLE_TOKEN", None)
    try:
        try:
            mod.load_token()
            check(False, "load_token should fail when env missing")
        except ValueError as e:
            msg = str(e)
            check("OPENCODE_CONSOLE_TOKEN" in msg, "missing-token error names env var")
            check("secret" not in msg.lower() and "bearer" not in msg.lower(), "missing-token error has no secret")

        os.environ["OPENCODE_CONSOLE_TOKEN"] = "super-secret-token-123"
        check(mod.load_token() == "super-secret-token-123", "load_token reads env")
        check(mod.load_token("OPENCODE_CONSOLE_TOKEN") == "super-secret-token-123", "load_token reads explicit env name")

        # token file wins when provided
        tf = tempfile.NamedTemporaryFile("w", delete=False, encoding="utf-8")
        try:
            tf.write("file-token-456\n")
            tf.close()
            check(mod.load_token(token_file=tf.name) == "file-token-456", "load_token reads token file")
        finally:
            os.unlink(tf.name)

        # empty file fails closed
        tf2 = tempfile.NamedTemporaryFile("w", delete=False, encoding="utf-8")
        try:
            tf2.write(" \n")
            tf2.close()
            try:
                mod.load_token(token_file=tf2.name)
                check(False, "empty token file should fail")
            except ValueError as e:
                check("empty" in str(e).lower(), "empty token file error")
        finally:
            os.unlink(tf2.name)

        # missing file fails closed
        try:
            mod.load_token(token_file="C:/nope/does-not-exist-token.txt")
            check(False, "missing token file should fail")
        except ValueError as e:
            check("not found" in str(e).lower(), "missing token file error")
    finally:
        if old is None:
            os.environ.pop("OPENCODE_CONSOLE_TOKEN", None)
        else:
            os.environ["OPENCODE_CONSOLE_TOKEN"] = old

    # 3. redaction
    secret = "tok_ABCDEF123456"
    check(mod.redact_text("err: tok_ABCDEF123456 bad", secret) == "err: <redacted> bad", "redact_text replaces secret")
    check(mod.redact_text("no secret here", secret) == "no secret here", "redact_text leaves clean text")
    check(mod.redact_text("x", None) == "x", "redact_text no-op on None secret")
    # safe error message redacts URL-encoded token too
    msg = mod._safe_error_message(Exception("boom tok_ABCDEF123456"), secret)
    check(secret not in msg and "<redacted>" in msg, "safe_error_message redacts token")

    # 4. fetch failure paths (mocked opener, no network)
    class FakeHTTPError(urllib.error.HTTPError):
        def __init__(self, code, body=b""):
            super().__init__(url="https://opencode.ai/console/api/v2/usage/export?range=7d", code=code, msg="err", hdrs=None, fp=io.BytesIO(body))
    class FakeResp:
        def __init__(self, body, content_type="application/json"):
            self._body = body
            self.headers = {"Content-Type": content_type}
        def read(self):
            return self._body
        def __enter__(self):
            return self
        def __exit__(self, *a):
            return False

    real_urlopen = urllib.request.urlopen
    try:
        def raise_http(*a, **k):
            raise FakeHTTPError(401, b'{"error":"unauthorized","token":"tok_ABCDEF123456"}')
        urllib.request.urlopen = raise_http
        try:
            mod.fetch_export("https://opencode.ai/console/api/v2/usage/export?range=7d", secret)
            check(False, "fetch_export should raise on HTTP 401")
        except mod.ExportFetchError as e:
            em = str(e)
            check(e.status == 401, "HTTP error carries status")
            check("401" in em, "HTTP error message contains status")
            check(secret not in em, "HTTP error message redacts token")
            check("tok_ABCDEF123456" not in em, "HTTP error body redacts token")

        def raise_url(*a, **k):
            raise urllib.error.URLError(f"dns failure for {secret}")
        urllib.request.urlopen = raise_url
        try:
            mod.fetch_export("https://opencode.ai/console/api/v2/usage/export?range=7d", secret)
            check(False, "fetch_export should raise on network error")
        except mod.ExportFetchError as e:
            em = str(e)
            check("network error" in em.lower(), "network error classified")
            check(secret not in em, "network error redacts token")

        def bad_json(*a, **k):
            return FakeResp(b"not json", "application/json")
        urllib.request.urlopen = bad_json
        try:
            mod.fetch_export("https://opencode.ai/console/api/v2/usage/export?range=7d", secret)
            check(False, "fetch_export should raise on invalid JSON")
        except mod.ExportFetchError as e:
            check("invalid json" in str(e).lower(), "invalid JSON classified")

        def empty(*a, **k):
            return FakeResp(b"   ", "application/json")
        urllib.request.urlopen = empty
        try:
            mod.fetch_export("https://opencode.ai/console/api/v2/usage/export?range=7d", secret)
            check(False, "fetch_export should raise on empty body")
        except mod.ExportFetchError as e:
            check("empty" in str(e).lower(), "empty body classified")

        def ok_json(*a, **k):
            return FakeResp(json.dumps({"rows": [{"date": "2026-12-21", "model": "opencode-go/beam-contributor", "cost": 1.23, "inputTokens": 100, "outputTokens": 20, "requests": 2}]}).encode("utf-8"), "application/json")
        urllib.request.urlopen = ok_json
        payload = mod.fetch_export("https://opencode.ai/console/api/v2/usage/export?range=7d", secret)
        check(isinstance(payload, dict) and "rows" in payload, "fetch_export parses JSON")
    finally:
        urllib.request.urlopen = real_urlopen

    # 5. normalize + mapping + billing boundary
    records = mod.normalize_records({"rows": [
        {"date": "2026-12-21", "model": "opencode-go/beam-contributor", "cost": 1.23, "inputTokens": 100, "outputTokens": 20, "requests": 2},
        {"day": "2026-12-20", "provider": "opencode-go", "model": "hy4-flash", "usd": 0.5, "total_tokens": 999},
    ]})
    check(len(records) == 2, "normalize_records count")
    check(records[0]["provider"] == "opencode-go" and records[0]["model"] == "beam-contributor", "normalize splits provider/model")
    check(records[0]["day"] == "2026-12-21" and records[0]["cost_usd"] == 1.23, "normalize fields")
    check(records[1]["provider"] == "opencode-go" and records[1]["day"] == "2026-12-20", "normalize explicit provider/day")

    local = {
        "aggregates": [
            {"day": "2026-12-21", "provider": "opencode-go", "model": "beam-contributor", "requests": 5,
             "input_tokens": 1000, "output_tokens": 200, "reasoning_tokens": 0,
             "cache_read_tokens": 0, "cache_write_tokens": 0, "total_tokens": 1200,
             "reported_cost_usd": 0.0, "local_cost_known": False},
        ]
    }
    mapping = mod.map_gateway_to_local(records, local)
    check(mapping["mapped_record_count"] == 1, "mapping matches one record")
    check(mapping["unmatched_gateway_record_count"] == 1, "mapping leaves one unmatched")
    m0 = mapping["mapped_records"][0]
    check(m0["match_quality"] == "day_provider_model", "mapping quality")
    check(m0["local"]["total_tokens"] == 1200, "mapping carries local tokens")
    check(m0["billing_boundary_note"] is not None and "authoritative billing source" in m0["billing_boundary_note"], "billing boundary note present for opencode-go")
    check(mapping["billing_boundary"]["gateway_console_export_authoritative_for_billing"] is True, "boundary marks gateway authoritative")
    check(mapping["billing_boundary"]["opencode_go_local_cost_authoritative"] is False, "boundary marks local non-authoritative")

    # 6. CLI dry-run (no token needed, no network) - validates range + URL
    r = subprocess.run([PY, TOOL, "--range", "7d", "--dry-run"], capture_output=True, text=True)
    check(r.returncode == 0, f"CLI dry-run exit 0 (got {r.returncode}, stderr={r.stderr})")
    obj = json.loads(r.stdout)
    check(obj["dry_run"] is True and obj["range"] == "7d", "CLI dry-run JSON")
    check("range=7d" in obj["url"], "CLI dry-run URL contains range")
    check(obj["billing_boundary"]["gateway_console_export_authoritative_for_billing"] is True, "CLI dry-run includes billing boundary")

    # 7. CLI invalid range fails closed
    r = subprocess.run([PY, TOOL, "--range", "14d", "--dry-run"], capture_output=True, text=True)
    check(r.returncode == 2, f"CLI bad range exit 2 (got {r.returncode})")
    out = (r.stderr + r.stdout).lower()
    check(("invalid range" in out) or ("invalid choice" in out) or ("range" in out and "14d" in out), "CLI bad range message")

    # 8. CLI missing token fails closed (no --input)
    env = os.environ.copy()
    env.pop("OPENCODE_CONSOLE_TOKEN", None)
    r = subprocess.run([PY, TOOL, "--range", "7d"], capture_output=True, text=True, env=env)
    check(r.returncode == 2, f"CLI missing token exit 2 (got {r.returncode})")
    check("missing console token" in (r.stderr + r.stdout).lower(), "CLI missing token message")
    check("tok_" not in (r.stderr + r.stdout), "CLI missing token does not leak secrets")

    # 9. CLI offline input + local db mapping (hermetic, no network)
    tmp = tempfile.mkdtemp(prefix="console-usage-export-tests-")
    try:
        export_path = os.path.join(tmp, "export.json")
        with open(export_path, "w", encoding="utf-8") as f:
            json.dump({"rows": [{"date": "2026-12-21", "model": "opencode-go/beam-contributor", "cost": 2.0, "inputTokens": 10, "outputTokens": 5}]}, f)
        # build tiny sqlite DB
        db = os.path.join(tmp, "opencode.db")
        import sqlite3
        con = sqlite3.connect(db)
        con.execute("create table session_message (id text primary key, session_id text, time_created integer, type text, data text)")
        msg = {
            "time": {"created": 1766275200000},  # 2026-12-21 UTC
            "model": {"providerID": "opencode-go", "id": "beam-contributor"},
            "tokens": {"input": 10, "output": 5, "reasoning": 1, "cache": {"read": 100, "write": 0}},
            "cost": 0.0,
        }
        con.execute("insert into session_message values (?,?,?,?,?)", ("m1", "s1", 1766275200000, "assistant", json.dumps(msg)))
        con.commit(); con.close()
        out_dir = os.path.join(tmp, "out")
        r = subprocess.run([PY, TOOL, "--range", "7d", "--input", export_path, "--db", db, "--out", out_dir], capture_output=True, text=True)
        check(r.returncode == 0, f"CLI offline mapping exit 0 (got {r.returncode}, stderr={r.stderr})")
        summary = json.loads(r.stdout)
        check(summary["ok"] is True and summary["local_mapping_enabled"] is True, "CLI offline summary")
        check(summary["billing_boundary"]["gateway_console_export_authoritative_for_billing"] is True, "CLI summary boundary")
        # artifacts
        for name in ("console_usage_export.json", "gateway_records.normalized.json", "mapping.json", "summary.json", "local_usage_summary.json", "mapping.csv"):
            check(os.path.exists(os.path.join(out_dir, name)), f"artifact written: {name}")
        mapping_obj = json.load(open(os.path.join(out_dir, "mapping.json"), encoding="utf-8"))
        check(mapping_obj["mapped_record_count"] == 1, "offline mapping matched")
        check(mapping_obj["mapped_records"][0]["billing_boundary_note"] is not None, "offline mapping boundary note")
        # ensure no token-looking strings written
        for name in ("summary.json", "mapping.json", "console_usage_export.json"):
            blob = open(os.path.join(out_dir, name), encoding="utf-8").read()
            check("super-secret-token-123" not in blob and "tok_ABCDEF" not in blob, f"no token leaked in {name}")
    finally:
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)

    # 10. redaction in CLI error path (mocked via env? not directly) - we assert source never prints token
    # simulate by running with token env set but forcing bad --input to ensure no token echo
    env = os.environ.copy(); env["OPENCODE_CONSOLE_TOKEN"] = "tok_MUST_NOT_LEAK"
    r = subprocess.run([PY, TOOL, "--range", "7d", "--input", "C:/nope/missing.json"], capture_output=True, text=True, env=env)
    check(r.returncode == 2, "CLI missing input fails closed")
    check("tok_MUST_NOT_LEAK" not in (r.stdout + r.stderr), "CLI error path does not echo token")

    print("PASS=%d FAIL=%d" % (passed, failed))
    if failed:
        sys.exit(1)
    sys.exit(0)


if __name__ == "__main__":
    main()
