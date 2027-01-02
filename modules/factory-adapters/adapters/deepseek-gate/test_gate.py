"""Tests for the DeepSeek UTC price gate (DSG001 / GitHub issue #103).

Run from the repo root OR from inside ``tools/deepseek-gate``::

    python -m unittest discover -s tools/deepseek-gate -v
    cd tools/deepseek-gate && python -m unittest discover -v

Standard library only; NO real network calls (localhost fake upstreams on
ephemeral ports only; api.deepseek.com is never contacted).

DST-INDEPENDENCE PROOF STRATEGY (read this first)
-------------------------------------------------
The original test idea was to re-run the evaluator in subprocesses with
``TZ=Pacific/Kiritimati`` etc. That mechanism does NOT work on Windows:
CPython on Windows has no IANA tz database for the ``TZ`` env var, so
``TZ=Pacific/...`` silently falls back to system local time and
``time.tzname`` never changes. Rather than depend on OS TZ cooperation,
DST independence is proven STRUCTURALLY, which is platform-independent and
at least as strong:

1. Representation-invariance sweep: every sweep instant (weekdays,
   weekends, holidays, coverage gaps, northern-summer/winter instants) is
   constructed in several explicit-offset representations (+14, -11, +8,
   +5.5h, -16h, +12.75h). The SAME UTC instant expressed in different
   zones must yield identical verdicts -- including instants where the
   representation's local date/weekday DIFFERS from the UTC one (date-line
   crossings), which proves the decision follows the UTC instant only.

2. Local-time-API tripwires:
   a. Runtime: the full sweep + ``next_peak_boundary`` run while
      ``time.localtime/asctime/ctime/strptime/tzset`` are monkeypatched to
      raise, so any local-time code path during evaluation crashes the test.
   b. Static: an AST scan of ``gate.py`` proves the module never imports or
      calls any local-time/wall-clock API (``localtime``, ``now()``,
      ``today()``, ``utcnow()``, ``strptime``, argument-less
      ``astimezone()``) and never imports the ``time`` module.

Additionally, the production decision path never reads the host clock at
all: ``evaluate()`` receives an injected/UTC datetime (the proxy's clock is
injectable via ``now()``), so host DST transitions cannot affect decisions.
"""

from __future__ import annotations

import ast
import contextlib
import http.client
import inspect
import io
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

GATE_DIR = os.path.dirname(os.path.abspath(__file__))
if GATE_DIR not in sys.path:
    sys.path.insert(0, GATE_DIR)

import gate  # noqa: E402
import proxy  # noqa: E402

PROXY_PY = os.path.join(GATE_DIR, "proxy.py")
SET_GATE_PS1 = os.path.join(GATE_DIR, "set-gate.ps1")
START_PROXY_PS1 = os.path.join(GATE_DIR, "start-proxy.ps1")
DEFAULT_CONFIG = os.path.join(GATE_DIR, "gate-config.json")
DEFAULT_HOLIDAYS = os.path.join(GATE_DIR, "holidays-cn.json")

CANARY = "sk-CANARY-" + os.urandom(8).hex()

UTC = timezone.utc

GATE_BASE_URL = "http://127.0.0.1:8791/v1"

# --- boundary sweep definition (owner-confirmed schedule) -------------------
# Non-holiday week: Mon 2026-12-07 .. Sun 2026-12-13 (December is uncovered).
WEEKDAY_DATES = ["2026-12-07", "2026-12-08", "2026-12-09", "2026-12-10", "2026-12-11"]
WEEKEND_DATES = ["2026-12-12", "2026-12-13"]
# (HH:MM or HH:MM:SS, expected_allowed) per weekday boundary sweep.
WEEKDAY_SWEEP = [
    ("00:59", True),
    ("01:00", False),
    ("03:59", False),
    ("04:00", True),
    ("05:59", True),
    ("06:00", False),
    ("09:59", False),
    ("09:59:59", False),  # sub-minute granularity: still blocked
    ("10:00", True),
]

# Explicit-offset representations for the invariance sweep
# (5.5 = IST, 12.75 = Eucla-ish, -16 = Minnaert-ish; all fixed-offset, so
# nothing here depends on any OS tz database).
REPRESENTATION_OFFSETS = [0, 14, -11, 8, 5.5, -16, 12.75]


def _dt(iso: str) -> datetime:
    return datetime.fromisoformat(iso)


def _weekday_points():
    pts = []
    for date_str in WEEKDAY_DATES:
        for time_str, allowed in WEEKDAY_SWEEP:
            iso = date_str + "T" + time_str
            if len(time_str.split(":")) == 2:
                iso += ":00"
            pts.append((_dt(iso + "+00:00"), allowed, "%s %s" % (date_str, time_str)))
    return pts


def _weekend_points():
    pts = []
    for date_str in WEEKEND_DATES:
        for hour in range(24):
            pts.append((_dt("%sT%02d:00:00+00:00" % (date_str, hour)), True,
                        "%s %02d:00" % (date_str, hour)))
    return pts


def _special_points():
    return [
        # Holiday exemption: National Day 2026-10-01 (Thu), Spring Festival 2026-02-16 (Mon)
        (_dt("2026-10-01T07:00:00+00:00"), True, "holiday-2026-10-01"),
        (_dt("2026-02-16T02:00:00+00:00"), True, "holiday-2026-02-16"),
        # Coverage gaps: Mondays OUTSIDE 2025-2027 coverage -> NON-holiday -> block
        (_dt("2028-01-03T07:00:00+00:00"), False, "gap-2028-01-03"),
        (_dt("2024-01-01T07:00:00+00:00"), False, "gap-2024-01-01"),
        # Northern-summer / winter instants (DST-adjacent dates)
        (_dt("2026-07-01T07:00:00+00:00"), False, "summer-2026-07-01"),
        (_dt("2026-01-15T07:00:00+00:00"), False, "winter-2026-01-15"),
        # Coverage edges: last instant of covered 2027 (Friday 23:59 -> off-peak),
        # first instant of 2028 (Saturday -> off-peak)
        (_dt("2027-12-31T23:59:59+00:00"), True, "coverage-edge-2027"),
        (_dt("2028-01-01T00:00:00+00:00"), True, "coverage-edge-2028"),
    ]


def all_sweep_points():
    """Every (utc_datetime, expected_allowed_or_None, label) triple used below."""
    return _weekday_points() + _weekend_points() + _special_points()


# ---------------------------------------------------------------------------
# Shared helpers / fixtures
# ---------------------------------------------------------------------------


def default_test_config(upstream_url=None, **overrides):
    """A valid test config dict (real schedule + real holiday calendar)."""
    cfg = {
        "enabled": True,
        "listenHost": "127.0.0.1",
        "listenPort": 18791,
        "upstreamBaseUrl": upstream_url or "http://127.0.0.1:9",
        "holidayExempt": True,
        "peakWindowsUtc": [
            {"days": ["Mon", "Tue", "Wed", "Thu", "Fri"], "startUtc": "01:00", "endUtc": "04:00"},
            {"days": ["Mon", "Tue", "Wed", "Thu", "Fri"], "startUtc": "06:00", "endUtc": "10:00"},
        ],
        "maxBodyBytes": 67108864,
        "logPath": "logs/gate.jsonl",
        "holidaysPath": DEFAULT_HOLIDAYS,
        "scheduleSource": "test fixture",
    }
    cfg.update(overrides)
    return cfg


def write_json(path, obj):
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        json.dump(obj, handle, indent=2)
        handle.write("\n")
    return path


def write_text(path, text):
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    return path


def read_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def available_shells():
    """PowerShell interpreters available for script tests (pwsh 7 + Win PS 5.1)."""
    shells = []
    pwsh = shutil.which("pwsh")
    if pwsh:
        shells.append(("pwsh7", pwsh))
    ps51 = shutil.which("powershell.exe") or os.path.join(
        os.environ.get("SystemRoot", r"C:\Windows"),
        r"System32\WindowsPowerShell\v1.0\powershell.exe",
    )
    if os.path.exists(ps51):
        shells.append(("winps51", ps51))
    return shells


def read_log_records(log_path):
    records = []
    with open(log_path, "r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                records.append(json.loads(line))
    return records


def wait_for_records(log_path, count, timeout=5.0):
    """Poll the JSONL log until ``count`` records exist (or timeout).

    Forwarded requests are logged by the handler thread AFTER the response
    has been streamed to the client, so tests must not read the log file the
    instant the client call returns.
    """
    deadline = time.monotonic() + timeout
    records = []
    while time.monotonic() < deadline:
        try:
            records = read_log_records(log_path)
            if len(records) >= count:
                return records
        except (OSError, ValueError):
            records = []
        time.sleep(0.05)
    return records


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


LOG_SCHEMA = {"ts", "decision", "reason", "method", "path", "model",
              "upstream_status", "duration_ms"}


# ---------------------------------------------------------------------------
# Fake upstream (localhost only -- never api.deepseek.com)
# ---------------------------------------------------------------------------


class _FakeUpstreamHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "FakeUpstream/1.0"

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.seen.append((self.command, self.path))
        if self.path.startswith("/v1/sse"):
            return self._sse()
        if self.path.startswith("/v1/boom500"):
            return self._raw(500, b'{"detail":"boom"}')
        return self._echo()

    do_POST = do_GET
    do_PUT = do_GET
    do_PATCH = do_GET
    do_DELETE = do_GET

    def _echo(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        parsed = None
        if body:
            try:
                parsed = json.loads(body)
            except ValueError:
                parsed = body.decode("utf-8", "replace")
        payload = {
            "method": self.command,
            "upstream_path": self.path,
            "x_gate_test": self.headers.get("X-Gate-Test"),
            "authorization_seen": self.headers.get("Authorization") is not None,
            "body": parsed,
        }
        self._json(200, payload, extra_headers={"X-Upstream-Marker": "yes"})

    def _json(self, status, payload, extra_headers=None):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for name, value in (extra_headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def _raw(self, status, data):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()

    def _sse(self):
        # Manual chunked encoding with delays -> exercises SSE passthrough.
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        try:
            for index in (1, 2, 3):
                payload = ("data: chunk-%d\n\n" % index).encode("utf-8")
                self.wfile.write(b"%x\r\n" % len(payload) + payload + b"\r\n")
                self.wfile.flush()
                time.sleep(0.15)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except OSError:
            pass


class _FakeUpstreamServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.seen = []


def start_fake_upstream():
    server = _FakeUpstreamServer(("127.0.0.1", 0), _FakeUpstreamHandler)
    thread = threading.Thread(target=server.serve_forever,
                              kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    return server, thread


def stop_fake_upstream(server, thread):
    server.shutdown()
    thread.join(timeout=5)
    server.server_close()


def client_request(port, method, path, body=b"", headers=None, timeout=10):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read()
        return resp.status, {k.lower(): v for k, v in resp.getheaders()}, data
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Gate config / calendar validation
# ---------------------------------------------------------------------------


class TestConfigValidation(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="dsg001-cfg-")
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "gate-config.json")

    def load(self, cfg_dict):
        write_json(self.path, cfg_dict)
        return gate.load_config(self.path)

    def test_valid_defaults_load(self):
        config = self.load(default_test_config())
        self.assertTrue(config.enabled)
        self.assertEqual(config.listen_host, "127.0.0.1")
        self.assertEqual(config.max_body_bytes, 67108864)
        self.assertEqual(len(config.peak_windows), 2)
        self.assertEqual(config.peak_windows[0].to_dict(),
                         {"days": ["Mon", "Tue", "Wed", "Thu", "Fri"],
                          "startUtc": "01:00", "endUtc": "04:00"})

    def test_shipped_default_config_loads(self):
        # Regression (#1003): shipped gate-config.json carries the additive
        # exemptProviders key; the Python proxy must start with it.
        config = gate.load_config(DEFAULT_CONFIG)
        self.assertTrue(config.enabled)
        self.assertEqual(config.exempt_providers, ("vercel",))

    def test_exempt_providers_optional_loads(self):
        cfg = default_test_config(exemptProviders=["Vercel", "custom"])
        config = self.load(cfg)
        self.assertEqual(config.exempt_providers, ("vercel", "custom"))
        self.assertEqual(self.load(default_test_config()).exempt_providers, ())

    def test_exempt_providers_malformed_refused(self):
        for bad in ("vercel", [""], ["vercel", "VERCEL"], [42]):
            with self.subTest(bad=bad):
                cfg = default_test_config(exemptProviders=bad)
                with self.assertRaises(gate.GateConfigError):
                    self.load(cfg)

    def test_unknown_key_refused(self):
        cfg = default_test_config()
        cfg["surprise"] = True
        with self.assertRaises(gate.GateConfigError) as ctx:
            self.load(cfg)
        self.assertIn("unknown key", str(ctx.exception))
        cfg = default_test_config(exemptProviders=["vercel"])
        cfg["another_surprise"] = True
        with self.assertRaises(gate.GateConfigError) as ctx:
            self.load(cfg)
        self.assertIn("unknown key", str(ctx.exception))

    def test_missing_required_key_refused(self):
        cfg = default_test_config()
        del cfg["logPath"]
        with self.assertRaises(gate.GateConfigError) as ctx:
            self.load(cfg)
        self.assertIn("missing required key", str(ctx.exception))

    def test_corrupt_json_refused(self):
        write_text(self.path, "{not json at all")
        with self.assertRaises(gate.GateConfigError):
            gate.load_config(self.path)

    def test_missing_file_refused(self):
        with self.assertRaises(gate.GateConfigError):
            gate.load_config(os.path.join(self.tmp.name, "nope.json"))

    def test_bad_day_name_refused(self):
        cfg = default_test_config()
        cfg["peakWindowsUtc"][0]["days"] = ["Funday"]
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)

    def test_bad_time_format_refused(self):
        cfg = default_test_config()
        cfg["peakWindowsUtc"][1]["startUtc"] = "6:00"  # must be HH:MM zero-padded
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)

    def test_midnight_crossing_window_refused(self):
        cfg = default_test_config()
        cfg["peakWindowsUtc"] = [{"days": ["Mon"], "startUtc": "23:00", "endUtc": "01:00"}]
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)

    def test_bad_port_refused(self):
        cfg = default_test_config()
        cfg["listenPort"] = 70000
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)

    def test_bad_upstream_scheme_refused(self):
        cfg = default_test_config()
        cfg["upstreamBaseUrl"] = "ftp://api.deepseek.com"
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)

    def test_nonpositive_body_cap_refused(self):
        cfg = default_test_config()
        cfg["maxBodyBytes"] = 0
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)

    def test_window_key_unknown_refused(self):
        cfg = default_test_config()
        cfg["peakWindowsUtc"][0]["note"] = "oops"
        with self.assertRaises(gate.GateConfigError):
            self.load(cfg)


class TestHolidayCalendar(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="dsg001-hol-")
        self.addCleanup(self.tmp.cleanup)

    def write(self, obj):
        path = os.path.join(self.tmp.name, "holidays.json")
        write_json(path, obj)
        return path

    def test_shipped_calendar_is_valid(self):
        cal = gate.load_holidays(DEFAULT_HOLIDAYS)
        self.assertEqual(cal.years, ["2025", "2026", "2027"])
        from datetime import date
        self.assertEqual(len(cal._by_year["2025"]), 28)
        self.assertEqual(len(cal._by_year["2026"]), 33)
        self.assertEqual(len(cal._by_year["2027"]), 29)
        # Spot checks from the State Council notices
        for iso in ("2025-01-28", "2025-02-04", "2025-10-08", "2026-02-16",
                    "2026-10-07", "2027-02-13", "2027-06-09", "2027-09-15",
                    "2027-10-07"):
            year, month, day = (int(part) for part in iso.split("-"))
            self.assertTrue(cal.is_holiday(date(year, month, day)), iso)
        for iso in ("2025-01-27", "2025-10-09", "2026-02-14", "2026-10-08",
                    "2027-02-04", "2027-06-08", "2027-09-16", "2027-10-08"):
            year, month, day = (int(part) for part in iso.split("-"))
            self.assertFalse(cal.is_holiday(date(year, month, day)), iso)

    def test_corrupt_json_refused(self):
        path = os.path.join(self.tmp.name, "bad.json")
        write_text(path, "{oops")
        with self.assertRaises(gate.HolidayCalendarError):
            gate.load_holidays(path)

    def test_missing_file_refused(self):
        with self.assertRaises(gate.HolidayCalendarError):
            gate.load_holidays(os.path.join(self.tmp.name, "nope.json"))

    def test_unknown_key_refused(self):
        path = self.write({"coverage": {}, "sources": {}, "extra": 1})
        with self.assertRaises(gate.HolidayCalendarError):
            gate.load_holidays(path)

    def test_bad_date_refused(self):
        path = self.write({"coverage": {"2026": ["2026-02-30"]}, "sources": {}})
        with self.assertRaises(gate.HolidayCalendarError):
            gate.load_holidays(path)

    def test_bad_year_key_refused(self):
        path = self.write({"coverage": {"26": ["2026-01-01"]}, "sources": {}})
        with self.assertRaises(gate.HolidayCalendarError):
            gate.load_holidays(path)

    def test_outside_coverage_is_not_holiday(self):
        cal = gate.load_holidays(DEFAULT_HOLIDAYS)
        from datetime import date
        # Strict direction: 2028+ and pre-2025 are NOT holidays.
        self.assertFalse(cal.is_holiday(date(2028, 1, 3)))
        self.assertFalse(cal.is_holiday(date(2024, 1, 1)))


# ---------------------------------------------------------------------------
# Boundary sweep against the owner-confirmed schedule
# ---------------------------------------------------------------------------


class TestBoundarySweep(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = gate.load_config(DEFAULT_CONFIG)
        cls.holidays = gate.load_holidays(DEFAULT_HOLIDAYS)

    def test_weekday_boundaries(self):
        for moment, expected_allowed, label in _weekday_points():
            decision = gate.evaluate(moment, self.config, self.holidays)
            self.assertEqual(decision.allowed, expected_allowed, label)
            if expected_allowed:
                self.assertEqual(decision.reason_code, "off_peak", label)
            else:
                self.assertEqual(decision.reason_code, "peak_window", label)

    def test_weekend_all_hours_off_peak(self):
        for moment, expected_allowed, label in _weekend_points():
            decision = gate.evaluate(moment, self.config, self.holidays)
            self.assertTrue(decision.allowed, label)
            self.assertEqual(decision.reason_code, "off_peak", label)
            self.assertEqual(decision.details.get("weekday") in ("Sat", "Sun"), True, label)

    def test_special_points(self):
        for moment, expected_allowed, label in _special_points():
            if expected_allowed is None:
                continue
            decision = gate.evaluate(moment, self.config, self.holidays)
            self.assertEqual(decision.allowed, expected_allowed, label)

    def test_naive_datetime_interpreted_as_utc(self):
        # Documented behavior: naive input is treated AS UTC (never local).
        decision = gate.evaluate(_dt("2026-12-09T07:00:00"), self.config, self.holidays)
        self.assertFalse(decision.allowed)
        self.assertEqual(decision.reason_code, "peak_window")


class TestHolidayExemption(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = gate.load_config(DEFAULT_CONFIG)
        cls.holidays = gate.load_holidays(DEFAULT_HOLIDAYS)

    def test_national_day_peak_hour_is_exempt(self):
        decision = gate.evaluate(_dt("2026-10-01T07:00:00+00:00"), self.config, self.holidays)
        self.assertTrue(decision.allowed)
        self.assertEqual(decision.reason_code, "holiday_exempt")
        self.assertEqual(decision.details["date"], "2026-10-01")

    def test_spring_festival_peak_hour_is_exempt(self):
        decision = gate.evaluate(_dt("2026-02-16T02:00:00+00:00"), self.config, self.holidays)
        self.assertTrue(decision.allowed)
        self.assertEqual(decision.reason_code, "holiday_exempt")

    def test_non_holiday_weekday_peak_blocks(self):
        decision = gate.evaluate(_dt("2026-12-09T07:00:00+00:00"), self.config, self.holidays)
        self.assertFalse(decision.allowed)
        self.assertEqual(decision.reason_code, "peak_window")

    def test_exemption_can_be_disabled_by_config(self):
        cfg_dict = default_test_config(holidayExempt=False)
        tmp = tempfile.TemporaryDirectory(prefix="dsg001-exempt-")
        self.addCleanup(tmp.cleanup)
        config = gate.load_config(write_json(os.path.join(tmp.name, "c.json"), cfg_dict))
        decision = gate.evaluate(_dt("2026-10-01T07:00:00+00:00"), config, self.holidays)
        self.assertFalse(decision.allowed)
        self.assertEqual(decision.reason_code, "peak_window")


class TestCoverageGap(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = gate.load_config(DEFAULT_CONFIG)
        cls.holidays = gate.load_holidays(DEFAULT_HOLIDAYS)

    def test_uncovered_2028_monday_peak_blocks(self):
        # 2028-01-03 is a Monday NOT in the calendar -> non-holiday -> block.
        decision = gate.evaluate(_dt("2028-01-03T07:00:00+00:00"), self.config, self.holidays)
        self.assertFalse(decision.allowed)
        self.assertEqual(decision.reason_code, "peak_window")

    def test_uncovered_2024_monday_peak_blocks(self):
        decision = gate.evaluate(_dt("2024-01-01T07:00:00+00:00"), self.config, self.holidays)
        self.assertFalse(decision.allowed)
        self.assertEqual(decision.reason_code, "peak_window")


class TestNextPeakBoundary(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = gate.load_config(DEFAULT_CONFIG)
        cls.holidays = gate.load_holidays(DEFAULT_HOLIDAYS)

    def test_inside_window_returns_next_window_start(self):
        # Wed 2026-12-09 07:30 (inside 06:00-10:00) -> next start Thu 01:00.
        boundary = gate.next_peak_boundary(_dt("2026-12-09T07:30:00+00:00"),
                                           self.config, self.holidays)
        self.assertEqual(boundary, _dt("2026-12-10T01:00:00+00:00"))

    def test_friday_evening_returns_monday(self):
        boundary = gate.next_peak_boundary(_dt("2026-12-11T10:00:00+00:00"),
                                           self.config, self.holidays)
        self.assertEqual(boundary, _dt("2026-12-14T01:00:00+00:00"))

    def test_holiday_days_are_skipped(self):
        # Thu 2026-10-01 07:00 (holiday, exempt). Oct 1-7 all holidays ->
        # next non-holiday window start is Thu 2026-10-08 01:00.
        boundary = gate.next_peak_boundary(_dt("2026-10-01T07:00:00+00:00"),
                                           self.config, self.holidays)
        self.assertEqual(boundary, _dt("2026-10-08T01:00:00+00:00"))

    def test_boundary_is_utc_and_aware(self):
        boundary = gate.next_peak_boundary(_dt("2026-12-09T00:30:00+00:00"),
                                           self.config, self.holidays)
        self.assertEqual(boundary.tzinfo, UTC)
        self.assertEqual(boundary, _dt("2026-12-09T01:00:00+00:00"))


# ---------------------------------------------------------------------------
# DST independence -- STRUCTURAL proofs (see module docstring for why the
# subprocess-TZ approach was replaced: Windows CPython has no IANA tz
# support for the TZ env var, so TZ switching cannot be proven there).
# ---------------------------------------------------------------------------


class TestDstIndependenceStructural(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = gate.load_config(DEFAULT_CONFIG)
        cls.holidays = gate.load_holidays(DEFAULT_HOLIDAYS)

    def test_same_instant_different_representations_same_verdict(self):
        divergent_instants = 0
        for moment, expected_allowed, label in all_sweep_points():
            verdicts = {}
            representations = []
            for offset_hours in REPRESENTATION_OFFSETS:
                rep = moment.astimezone(timezone(timedelta(hours=offset_hours)))
                self.assertEqual(rep.utcoffset(), timedelta(hours=offset_hours))
                representations.append(rep)
                decision = gate.evaluate(rep, self.config, self.holidays)
                verdicts[offset_hours] = (decision.allowed, decision.reason_code)
            unique = set(verdicts.values())
            self.assertEqual(
                len(unique), 1,
                "%s: verdict varies across timezone representations: %r" % (label, verdicts),
            )
            (allowed, reason), = unique
            if expected_allowed is not None:
                self.assertEqual(allowed, expected_allowed, label)
            if not allowed:
                self.assertEqual(reason, "peak_window", label)
            # Sanity: some instants must land on a DIFFERENT local date in at
            # least one representation (date-line crossings), otherwise this
            # test would be vacuous.
            utc_day = moment.astimezone(UTC).date()
            if any(rep.date() != utc_day for rep in representations):
                divergent_instants += 1
        self.assertGreater(
            divergent_instants, 0,
            "no sweep instant crossed a date boundary in any representation -- vacuous test",
        )

    def test_local_time_apis_raise_during_evaluation(self):
        def guard(name):
            def guarded(*args, **kwargs):
                raise AssertionError(
                    "gate evaluation touched local-time API time.%s()" % name)
            return guarded

        with contextlib.ExitStack() as stack:
            for name in ("localtime", "asctime", "ctime", "strptime", "tzset"):
                stack.enter_context(
                    mock.patch.object(time, name, guard(name), create=True))
            for moment, _allowed, _label in all_sweep_points():
                gate.evaluate(moment, self.config, self.holidays)
                gate.next_peak_boundary(moment, self.config, self.holidays)

    def test_gate_source_never_touches_local_or_wall_clock(self):
        # Static AST proof: gate.py imports no `time` module and calls no
        # local-time / wall-clock APIs anywhere in the decision path.
        source = inspect.getsource(gate)
        tree = ast.parse(source)
        forbidden_calls = {"localtime", "asctime", "ctime", "strptime", "tzset",
                           "now", "today", "utcnow"}
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    self.assertNotEqual(alias.name, "time",
                                        "gate.py must not import the time module")
                    self.assertFalse(alias.name.startswith("time."),
                                     "gate.py must not import time.*")
            elif isinstance(node, ast.ImportFrom):
                self.assertNotEqual(node.module, "time",
                                    "gate.py must not import the time module")
            elif isinstance(node, ast.Call):
                func = node.func
                name = func.attr if isinstance(func, ast.Attribute) else (
                    func.id if isinstance(func, ast.Name) else None)
                if name in forbidden_calls:
                    self.fail("gate.py calls %s() -- local-time/wall-clock API "
                              "in the decision path" % name)
                if name == "astimezone":
                    self.assertTrue(node.args or node.keywords,
                                    "gate.py calls astimezone() without an explicit "
                                    "timezone -- must always pass timezone.utc")
        # Double-check the raw source for the two scariest patterns too
        # (docstring mentions are tolerated; code calls are not).
        self.assertNotRegex(source, r"\btime\.localtime\s*\(")
        self.assertNotRegex(source, r"\bdatetime\.now\s*\(\s*\)")
        self.assertNotRegex(source, r"\bdatetime\.today\s*\(")


# ---------------------------------------------------------------------------
# Proxy integration (ephemeral ports + fake localhost upstreams + injected clock)
# ---------------------------------------------------------------------------


class TestProxyIntegration(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="dsg001-proxy-")
        self.addCleanup(self.tmp.cleanup)
        self.upstream, self.upstream_thread = start_fake_upstream()
        self.addCleanup(stop_fake_upstream, self.upstream, self.upstream_thread)
        self.upstream_url = "http://127.0.0.1:%d" % self.upstream.server_address[1]
        # Mutable injected clock (off-peak by default: Wed 2026-12-09 12:00 UTC)
        self.clock = {"dt": _dt("2026-12-09T12:00:00+00:00")}

    def start_gate(self, **overrides):
        cfg = default_test_config(upstream_url=self.upstream_url, **overrides)
        cfg_path = write_json(os.path.join(self.tmp.name, "gate-config.json"), cfg)
        config = gate.load_config(cfg_path)
        holidays = gate.load_holidays(gate.resolve_path(config.config_dir, config.holidays_path))
        server = proxy.create_server(config, holidays,
                                     now=lambda: self.clock["dt"],
                                     host="127.0.0.1", port=0)
        thread = threading.Thread(target=server.serve_forever,
                                  kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(self._stop_gate, server, thread)
        return server.server_address[1], server.decision_log.path

    def _stop_gate(self, server, thread):
        server.shutdown()
        thread.join(timeout=5)
        server.server_close()

    def test_peak_block_returns_402_and_never_touches_upstream(self):
        port, log_path = self.start_gate()
        self.clock["dt"] = _dt("2026-12-09T07:00:00+00:00")  # Wed peak
        body = json.dumps({"model": "deepseek-chat",
                           "messages": [{"role": "user", "content": "hi"}]}).encode()
        errbuf = io.StringIO()
        with contextlib.redirect_stderr(errbuf):
            status, headers, data = client_request(
                port, "POST", "/v1/chat/completions", body=body,
                headers={"Authorization": "Bearer " + CANARY,
                         "Content-Type": "application/json"})
        self.assertEqual(status, 402)
        self.assertEqual(headers.get("content-type"), "application/json")
        self.assertEqual(json.loads(data), {"error": {
            "message": "DeepSeek price gate: request blocked during peak hours (UTC).",
            "type": "deepseek_price_gate",
            "code": "peak_hour_blocked",
        }})
        records = wait_for_records(log_path, 1)
        self.assertEqual(len(records), 1)
        record = records[0]
        self.assertEqual(set(record), LOG_SCHEMA)
        self.assertEqual(record["decision"], "block")
        self.assertEqual(record["reason"], "peak_window")
        self.assertEqual(record["method"], "POST")
        self.assertEqual(record["path"], "/v1/chat/completions")
        self.assertEqual(record["model"], "deepseek-chat")
        self.assertIsNone(record["upstream_status"])
        self.assertIsInstance(record["duration_ms"], (int, float))
        self.assertRegex(record["ts"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}")
        self.assertEqual(self.upstream.seen, [], "blocked request must NOT reach upstream")
        self.assertNotIn(CANARY, read_bytes(log_path).decode("utf-8"))
        self.assertNotIn(CANARY, errbuf.getvalue())

    def test_offpeak_forwards_method_path_query_headers_body(self):
        port, log_path = self.start_gate()
        body = json.dumps({"model": "deepseek-reasoner", "n": 1}).encode()
        status, headers, data = client_request(
            port, "POST", "/v1/echo?gate=test&page=2", body=body,
            headers={"X-Gate-Test": "hello-gate",
                     "Authorization": "Bearer " + CANARY,
                     "Content-Type": "application/json"})
        self.assertEqual(status, 200)
        self.assertEqual(headers.get("x-upstream-marker"), "yes",
                         "upstream response header must survive to the client")
        echo = json.loads(data)
        self.assertEqual(echo["method"], "POST")
        self.assertEqual(echo["upstream_path"], "/v1/echo?gate=test&page=2")
        self.assertEqual(echo["x_gate_test"], "hello-gate",
                         "custom request header must survive to upstream")
        self.assertTrue(echo["authorization_seen"])
        self.assertEqual(echo["body"], {"model": "deepseek-reasoner", "n": 1})
        self.assertEqual(len(self.upstream.seen), 1)
        records = wait_for_records(log_path, 1)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["decision"], "allow")
        self.assertEqual(records[0]["reason"], "off_peak")
        self.assertEqual(records[0]["model"], "deepseek-reasoner")
        self.assertEqual(records[0]["upstream_status"], 200)

    def test_holiday_clock_forwards(self):
        port, log_path = self.start_gate()
        self.clock["dt"] = _dt("2026-10-01T07:00:00+00:00")  # holiday, peak hour
        status, _headers, _data = client_request(port, "GET", "/v1/echo")
        self.assertEqual(status, 200)
        records = wait_for_records(log_path, 1)
        self.assertEqual(records[0]["decision"], "allow")
        self.assertEqual(records[0]["reason"], "holiday_exempt")

    def test_upstream_5xx_maps_to_502(self):
        port, log_path = self.start_gate()
        status, headers, data = client_request(port, "GET", "/v1/boom500")
        self.assertEqual(status, 502)
        self.assertEqual(headers.get("content-type"), "application/json")
        payload = json.loads(data)
        self.assertEqual(payload["error"]["code"], "upstream_error")
        self.assertEqual(payload["error"]["type"], "deepseek_price_gate")
        self.assertEqual(len(self.upstream.seen), 1)
        records = wait_for_records(log_path, 1)
        self.assertEqual(records[0]["decision"], "error")
        self.assertEqual(records[0]["reason"], "upstream_5xx")
        self.assertEqual(records[0]["upstream_status"], 500)

    def test_sse_streaming_passthrough(self):
        port, _log_path = self.start_gate()
        result = {}

        def reader():
            try:
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
                conn.request("GET", "/v1/sse")
                resp = conn.getresponse()
                result["status"] = resp.status
                result["ctype"] = resp.getheader("Content-Type")
                chunks = []
                while True:
                    chunk = resp.read1(4096)
                    if not chunk:
                        break
                    chunks.append(chunk)
                result["raw"] = b"".join(chunks)
                conn.close()
            except Exception as exc:  # noqa: BLE001
                result["error"] = repr(exc)

        thread = threading.Thread(target=reader, daemon=True)
        thread.start()
        thread.join(timeout=20)  # deadline: a hung stream fails the test
        self.assertFalse(thread.is_alive(), "SSE reader did not finish within deadline")
        self.assertNotIn("error", result)
        self.assertEqual(result["status"], 200)
        self.assertEqual(result["ctype"], "text/event-stream")
        events = [event for event in result["raw"].decode("utf-8").split("\n\n")
                  if event.strip()]
        self.assertEqual(events, ["data: chunk-1", "data: chunk-2", "data: chunk-3"])

    def test_health_and_status_endpoints(self):
        port, _log_path = self.start_gate()
        status, _headers, data = client_request(port, "GET", "/_gate/health")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data), {"status": "ok"})

        self.clock["dt"] = _dt("2026-10-01T07:00:00+00:00")  # holiday
        errbuf = io.StringIO()
        with contextlib.redirect_stderr(errbuf):
            status, _headers, data = client_request(
                port, "GET", "/_gate/status",
                headers={"Authorization": "Bearer " + CANARY})
        self.assertEqual(status, 200)
        payload = json.loads(data)
        self.assertEqual(payload["status"], "ok")
        self.assertTrue(payload["enabled"])
        self.assertEqual(payload["now"]["ts"], "2026-10-01T07:00:00+00:00")
        self.assertEqual(payload["now"]["weekday"], "Thu")
        self.assertTrue(payload["now"]["holiday"])
        self.assertEqual(payload["decision"], {
            "allowed": True,
            "reason": "holiday_exempt",
            "nextPeakBoundaryUtc": "2026-10-08T01:00:00+00:00",
        })
        self.assertEqual(len(payload["schedule"]["peakWindowsUtc"]), 2)
        self.assertEqual(payload["schedule"]["peakWindowsUtc"][0],
                         {"days": ["Mon", "Tue", "Wed", "Thu", "Fri"],
                          "startUtc": "01:00", "endUtc": "04:00"})
        self.assertEqual(payload["holidayCoverageYears"], ["2025", "2026", "2027"])
        # No secrets, headers or keys in any status response.
        text = data.decode("utf-8")
        self.assertNotIn(CANARY, text)
        self.assertNotIn("Bearer", text)
        self.assertNotIn("Authorization", text)
        self.assertNotIn("api-key", text.lower())
        self.assertNotIn(CANARY, errbuf.getvalue())

    def test_disabled_config_is_transparent_passthrough(self):
        port, log_path = self.start_gate(enabled=False)
        self.clock["dt"] = _dt("2026-12-09T07:00:00+00:00")  # peak, but gate off
        body = json.dumps({"model": "deepseek-chat"}).encode()
        status, _headers, data = client_request(
            port, "POST", "/v1/echo", body=body,
            headers={"Authorization": "Bearer " + CANARY})
        self.assertEqual(status, 200, "disabled gate must forward even during peak")
        self.assertEqual(json.loads(data)["method"], "POST")
        self.assertEqual(len(self.upstream.seen), 1)
        records = wait_for_records(log_path, 1)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["decision"], "passthrough")
        self.assertEqual(records[0]["reason"], "disabled_passthrough")
        self.assertEqual(records[0]["upstream_status"], 200)

    def test_body_over_cap_returns_413(self):
        port, log_path = self.start_gate(maxBodyBytes=64)
        status, _headers, data = client_request(
            port, "POST", "/v1/echo", body=b"x" * 100)
        self.assertEqual(status, 413)
        self.assertEqual(json.loads(data)["error"]["code"], "body_too_large")
        self.assertEqual(self.upstream.seen, [])
        records = wait_for_records(log_path, 1)
        self.assertEqual(records[0]["decision"], "error")
        self.assertEqual(records[0]["reason"], "body_too_large")
        self.assertIsNone(records[0]["model"])

    def test_unparseable_model_is_logged_as_null(self):
        port, log_path = self.start_gate()
        # Model field with illegal characters / wrong type must sanitize to null.
        for body in (b'{"model": "bad model/../etc"}', b'{"model": 42}', b"not json",
                     b'{"model": "' + b"a" * 65 + b'"}'):
            client_request(port, "POST", "/v1/echo", body=body)
        records = wait_for_records(log_path, 4)
        self.assertEqual(len(records), 4)
        for record in records:
            self.assertIsNone(record["model"])

    def test_log_write_failure_falls_back_to_stderr(self):
        blocker = os.path.join(self.tmp.name, "blocker")
        with open(blocker, "w", encoding="utf-8"):
            pass  # a FILE where the log directory should be -> writes must fail
        errbuf = io.StringIO()
        with contextlib.redirect_stderr(errbuf):
            port, _log_path = self.start_gate(logPath="blocker/gate.jsonl")
            status, _headers, _data = client_request(port, "GET", "/v1/echo")
            # The record is logged by the handler thread after the response is
            # streamed, so poll stderr (while still redirected) for the
            # fallback message.
            deadline = time.monotonic() + 5.0
            while "log write failed" not in errbuf.getvalue() and time.monotonic() < deadline:
                time.sleep(0.05)
        self.assertEqual(status, 200, "proxy must keep serving despite log failures")
        stderr_text = errbuf.getvalue()
        self.assertIn("log write failed", stderr_text)
        self.assertNotIn(CANARY, stderr_text)

    def test_canary_hygiene_block_and_allow_paths(self):
        port, log_path = self.start_gate()
        errbuf = io.StringIO()
        with contextlib.redirect_stderr(errbuf):
            # Blocked path (peak).
            self.clock["dt"] = _dt("2026-12-09T07:00:00+00:00")
            client_request(port, "POST", "/v1/chat/completions",
                           body=json.dumps({"model": "deepseek-chat"}).encode(),
                           headers={"Authorization": "Bearer " + CANARY,
                                    "X-Api-Key": CANARY})
            # Allowed path (off-peak, forwarded).
            self.clock["dt"] = _dt("2026-12-09T12:00:00+00:00")
            client_request(port, "POST", "/v1/echo",
                           body=json.dumps({"model": "deepseek-chat"}).encode(),
                           headers={"Authorization": "Bearer " + CANARY,
                                    "X-Api-Key": CANARY})
        records = wait_for_records(log_path, 2)
        log_text = read_bytes(log_path).decode("utf-8")
        stderr_text = errbuf.getvalue()
        self.assertNotIn(CANARY, log_text)
        self.assertNotIn(CANARY, stderr_text)
        self.assertNotIn("Bearer", log_text)
        self.assertNotIn("Authorization", log_text)
        self.assertNotIn("X-Api-Key", log_text)
        self.assertEqual([r["decision"] for r in records], ["block", "allow"])
        for record in records:
            self.assertEqual(set(record), LOG_SCHEMA)


# ---------------------------------------------------------------------------
# Fail-closed infrastructure behavior (proxy subprocesses)
# ---------------------------------------------------------------------------


class TestFailClosedSubprocess(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="dsg001-fail-")
        self.addCleanup(self.tmp.cleanup)

    def run_proxy(self, config_path, timeout=60):
        return subprocess.run(
            [sys.executable, PROXY_PY, "--config", config_path],
            capture_output=True, text=True, timeout=timeout,
            cwd=self.tmp.name,
        )

    def test_missing_config_refuses(self):
        result = self.run_proxy(os.path.join(self.tmp.name, "nope.json"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to start", result.stderr)

    def test_corrupt_config_refuses_without_binding(self):
        port = free_port()
        cfg = default_test_config(listenPort=port)
        cfg_path = write_text(os.path.join(self.tmp.name, "gate-config.json"), "{oops")
        result = self.run_proxy(cfg_path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to start", result.stderr)
        # Nothing was bound: the configured port is still free.
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", port))

    def test_unknown_key_refuses(self):
        cfg = default_test_config()
        cfg["extraKey"] = 1
        cfg_path = write_json(os.path.join(self.tmp.name, "gate-config.json"), cfg)
        result = self.run_proxy(cfg_path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown key", result.stderr)

    def test_missing_required_key_refuses(self):
        cfg = default_test_config()
        del cfg["holidaysPath"]
        cfg_path = write_json(os.path.join(self.tmp.name, "gate-config.json"), cfg)
        result = self.run_proxy(cfg_path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing required key", result.stderr)

    def test_corrupt_holidays_refuses(self):
        hol_path = write_text(os.path.join(self.tmp.name, "bad-holidays.json"), "{oops")
        cfg = default_test_config(holidaysPath=hol_path)
        cfg_path = write_json(os.path.join(self.tmp.name, "gate-config.json"), cfg)
        result = self.run_proxy(cfg_path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to start", result.stderr)
        self.assertIn("holiday calendar", result.stderr)

    def test_missing_holidays_refuses(self):
        cfg = default_test_config(
            holidaysPath=os.path.join(self.tmp.name, "absent.json"))
        cfg_path = write_json(os.path.join(self.tmp.name, "gate-config.json"), cfg)
        result = self.run_proxy(cfg_path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to start", result.stderr)

    def test_occupied_port_refuses(self):
        holder = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        holder.bind(("127.0.0.1", 0))
        holder.listen(1)
        self.addCleanup(holder.close)
        port = holder.getsockname()[1]
        cfg = default_test_config(listenPort=port)
        cfg_path = write_json(os.path.join(self.tmp.name, "gate-config.json"), cfg)
        result = self.run_proxy(cfg_path)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to start", result.stderr)
        self.assertTrue("cannot bind" in result.stderr or "occupied" in result.stderr,
                        result.stderr)


# ---------------------------------------------------------------------------
# set-gate.ps1 (tested via powershell/pwsh subprocesses on temp copies)
# ---------------------------------------------------------------------------


BASELINE_CONFIG = {
    "theme": "dark",
    "providers": {
        "custom-provider": {
            "options": {
                "baseURL": "http://127.0.0.1:8790/v1",
                "apiKey": "{file:C:/fake/not/a/secret}",
            },
            "npm": "@ai-sdk/openai-compatible",
        },
    },
}


class TestSetGateScript(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shells = available_shells()
        if not cls.shells:
            raise unittest.SkipTest("no PowerShell interpreter found")

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="dsg001-setgate-")
        self.addCleanup(self.tmp.cleanup)
        self.config_path = os.path.join(self.tmp.name, "opencode.json")

    def run_set_gate(self, shell_exe, action, *extra_args):
        cmd = [shell_exe, "-NoProfile", "-ExecutionPolicy", "Bypass",
               "-File", SET_GATE_PS1, "-Action", action,
               "-ConfigPath", self.config_path]
        cmd.extend(extra_args)
        return subprocess.run(cmd, capture_output=True, text=True,
                              timeout=180, encoding="utf-8", errors="replace")

    def canonicalize(self, shell_exe):
        """Rewrite the config through the SAME shell's ConvertTo-Json so the
        byte-for-byte round-trip comparison below is format-stable."""
        env = dict(os.environ)
        env["GATE_TEST_CANON_PATH"] = self.config_path
        script = (
            "$p=$env:GATE_TEST_CANON_PATH; "
            "$o=[System.IO.File]::ReadAllText($p)|ConvertFrom-Json; "
            "[System.IO.File]::WriteAllText($p, ($o|ConvertTo-Json -Depth 100), "
            "(New-Object System.Text.UTF8Encoding($false)))"
        )
        result = subprocess.run(
            [shell_exe, "-NoProfile", "-ExecutionPolicy", "Bypass",
             "-Command", script],
            capture_output=True, text=True, timeout=180, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)

    def backups(self):
        pattern = re.compile(r"^opencode\.json\.pre-deepseek-gate-\d{8}-\d{6}\.bak$")
        return sorted(name for name in os.listdir(self.tmp.name)
                      if pattern.match(name))

    def test_enable_sets_baseurl_preserves_other_keys_and_backs_up(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_json(self.config_path, BASELINE_CONFIG)
                self.canonicalize(shell)
                baseline = read_bytes(self.config_path)
                result = self.run_set_gate(shell, "Enable")
                self.assertEqual(result.returncode, 0, result.stderr)
                with open(self.config_path, "r", encoding="utf-8-sig") as handle:
                    cfg = json.load(handle)
                self.assertEqual(
                    cfg["providers"]["deepseek"]["settings"]["baseURL"],
                    GATE_BASE_URL)
                # Everything else preserved (deep equality of the fake custom-provider block)
                self.assertEqual(cfg["providers"]["custom-provider"], BASELINE_CONFIG["providers"]["custom-provider"])
                self.assertEqual(cfg["theme"], "dark")
                # Backup created, byte-identical to the pre-edit file
                backups = self.backups()
                self.assertEqual(len(backups), 1, backups)
                self.assertEqual(
                    read_bytes(os.path.join(self.tmp.name, backups[0])), baseline)
                # Clean slate for the next shell iteration
                os.remove(self.config_path)
                for name in backups:
                    os.remove(os.path.join(self.tmp.name, name))

    def test_enable_is_idempotent(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_json(self.config_path, BASELINE_CONFIG)
                self.canonicalize(shell)
                first = self.run_set_gate(shell, "Enable")
                self.assertEqual(first.returncode, 0, first.stderr)
                after_first = read_bytes(self.config_path)
                second = self.run_set_gate(shell, "Enable")
                self.assertEqual(second.returncode, 0, second.stderr)
                after_second = read_bytes(self.config_path)
                self.assertEqual(after_first, after_second,
                                 "second Enable must be a no-op")
                self.assertIn("no change", second.stdout.lower())
                self.assertEqual(len(self.backups()), 1,
                                 "no-op Enable must not create a second backup")
                os.remove(self.config_path)
                for name in self.backups():
                    os.remove(os.path.join(self.tmp.name, name))

    def test_enable_preserves_existing_deepseek_keys(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                cfg = json.loads(json.dumps(BASELINE_CONFIG))
                cfg["providers"]["deepseek"] = {"options": {"foo": "bar"}}
                write_json(self.config_path, cfg)
                self.canonicalize(shell)
                result = self.run_set_gate(shell, "Enable")
                self.assertEqual(result.returncode, 0, result.stderr)
                with open(self.config_path, "r", encoding="utf-8-sig") as handle:
                    parsed = json.load(handle)
                deepseek = parsed["providers"]["deepseek"]
                self.assertEqual(deepseek["settings"]["baseURL"], GATE_BASE_URL)
                self.assertEqual(deepseek["options"], {"foo": "bar"})
                os.remove(self.config_path)
                for name in self.backups():
                    os.remove(os.path.join(self.tmp.name, name))

    def test_disable_roundtrip_is_byte_identical(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_json(self.config_path, BASELINE_CONFIG)
                self.canonicalize(shell)
                baseline = read_bytes(self.config_path)
                enable = self.run_set_gate(shell, "Enable")
                self.assertEqual(enable.returncode, 0, enable.stderr)
                disable = self.run_set_gate(shell, "Disable")
                self.assertEqual(disable.returncode, 0, disable.stderr)
                # Remove ONLY providers.deepseek.settings.baseURL (and the now
                # empty containers) -> file returns to the canonical baseline.
                self.assertEqual(read_bytes(self.config_path), baseline,
                                 "Enable->Disable must restore the original bytes")
                with open(self.config_path, "r", encoding="utf-8-sig") as handle:
                    parsed = json.load(handle)
                self.assertNotIn("deepseek", parsed.get("providers", {}))
                self.assertEqual(parsed["providers"]["custom-provider"],
                                 BASELINE_CONFIG["providers"]["custom-provider"])
                os.remove(self.config_path)
                for name in self.backups():
                    os.remove(os.path.join(self.tmp.name, name))

    def test_disable_keeps_nonempty_deepseek_and_other_settings(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                cfg = json.loads(json.dumps(BASELINE_CONFIG))
                cfg["providers"]["deepseek"] = {
                    "options": {"foo": "bar"},
                    "settings": {"baseURL": GATE_BASE_URL, "other": "keep"},
                }
                write_json(self.config_path, cfg)
                self.canonicalize(shell)
                result = self.run_set_gate(shell, "Disable")
                self.assertEqual(result.returncode, 0, result.stderr)
                with open(self.config_path, "r", encoding="utf-8-sig") as handle:
                    parsed = json.load(handle)
                deepseek = parsed["providers"]["deepseek"]
                self.assertNotIn("baseURL", deepseek["settings"])
                self.assertEqual(deepseek["settings"]["other"], "keep")
                self.assertEqual(deepseek["options"], {"foo": "bar"})
                os.remove(self.config_path)
                for name in self.backups():
                    os.remove(os.path.join(self.tmp.name, name))

    def test_disable_when_not_configured_is_noop(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_json(self.config_path, BASELINE_CONFIG)
                self.canonicalize(shell)
                baseline = read_bytes(self.config_path)
                result = self.run_set_gate(shell, "Disable")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(read_bytes(self.config_path), baseline)
                self.assertEqual(self.backups(), [])
                os.remove(self.config_path)

    def test_invalid_json_is_refused_without_mutation(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_text(self.config_path, "{this is not json")
                baseline = read_bytes(self.config_path)
                for action in ("Enable", "Disable"):
                    result = self.run_set_gate(shell, action)
                    self.assertNotEqual(result.returncode, 0,
                                        "%s must refuse invalid JSON" % action)
                self.assertEqual(read_bytes(self.config_path), baseline)
                self.assertEqual(self.backups(), [],
                                 "no backup may be created for a refused mutation")
                os.remove(self.config_path)

    def test_missing_file_is_refused(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                result = self.run_set_gate(shell, "Enable")
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(os.path.exists(self.config_path),
                                 "refusal must not create the config file")

    def test_whatif_makes_no_change(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_json(self.config_path, BASELINE_CONFIG)
                self.canonicalize(shell)
                baseline = read_bytes(self.config_path)
                result = self.run_set_gate(shell, "Enable", "-WhatIf")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(read_bytes(self.config_path), baseline)
                self.assertEqual(self.backups(), [])
                self.assertTrue("whatif" in result.stdout.lower()
                                or "would" in result.stdout.lower(),
                                "WhatIf run should explain itself: %r" % result.stdout)
                os.remove(self.config_path)

    def test_status_reports_baseurl_and_health(self):
        for label, shell in self.shells:
            with self.subTest(shell=label):
                write_json(self.config_path, BASELINE_CONFIG)
                self.canonicalize(shell)
                plain = self.run_set_gate(shell, "Status")
                self.assertEqual(plain.returncode, 0, plain.stderr)
                self.assertIn("(not configured)", plain.stdout)
                self.assertIn("health:", plain.stdout)
                self.run_set_gate(shell, "Enable")
                configured = self.run_set_gate(shell, "Status")
                self.assertEqual(configured.returncode, 0, configured.stderr)
                self.assertIn(GATE_BASE_URL, configured.stdout)
                self.assertIn("NOT REACHABLE", configured.stdout,
                              "no proxy is running in tests")
                os.remove(self.config_path)
                for name in self.backups():
                    os.remove(os.path.join(self.tmp.name, name))


# ---------------------------------------------------------------------------
# start-proxy.ps1 (regression: issue #293 -- pwsh 7 parses JSON ints as Int64)
# ---------------------------------------------------------------------------


class TestStartProxyScript(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.shells = available_shells()
        if not cls.shells:
            raise unittest.SkipTest("no PowerShell interpreter found")

    def test_listen_port_accepted_under_every_shell(self):
        # Occupy an ephemeral port so the proxy can never actually start, then
        # run start-proxy.ps1 against a config naming that port. Whatever the
        # outcome (already running / bind failure), it must NOT be the port
        # validation error -- ConvertFrom-Json returns Int64 on pwsh 7 and the
        # old `-isnot [int]` check rejected a valid config there (issue #293).
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.addCleanup(listener.close)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        port = listener.getsockname()[1]

        tmp = tempfile.TemporaryDirectory(prefix="dsg293-startproxy-")
        self.addCleanup(tmp.cleanup)
        config_path = os.path.join(tmp.name, "gate-config.json")
        write_json(config_path, {
            "enabled": True,
            "listenHost": "127.0.0.1",
            "listenPort": port,
            "upstreamBaseUrl": "https://api.deepseek.com",
            "holidayExempt": True,
            "peakWindowsUtc": [
                {"days": ["Mon"], "startUtc": "01:00", "endUtc": "04:00"},
            ],
            "maxBodyBytes": 67108864,
            "logPath": os.path.join(tmp.name, "gate.jsonl"),
            "holidaysPath": os.path.join(GATE_DIR, "holidays-cn.json"),
        })

        for label, shell in self.shells:
            with self.subTest(shell=label):
                result = subprocess.run(
                    [shell, "-NoProfile", "-ExecutionPolicy", "Bypass",
                     "-File", START_PROXY_PS1, "-ConfigPath", config_path],
                    capture_output=True, text=True, timeout=120,
                    encoding="utf-8", errors="replace")
                output = (result.stdout or "") + (result.stderr or "")
                self.assertNotIn(
                    "listenPort must be an integer", output,
                    "%s rejected a valid integer listenPort: %r" % (label, output))
                self.assertNotEqual(result.returncode, 0, output)


# ---------------------------------------------------------------------------
# Shipped default artifacts
# ---------------------------------------------------------------------------


class TestDefaultArtifacts(unittest.TestCase):
    def test_default_config_matches_owner_schedule(self):
        config = gate.load_config(DEFAULT_CONFIG)
        self.assertTrue(config.enabled)
        self.assertEqual(config.listen_host, "127.0.0.1")
        self.assertEqual(config.listen_port, 8791)
        self.assertEqual(config.upstream_base_url, "https://api.deepseek.com")
        self.assertTrue(config.holiday_exempt)
        self.assertEqual(config.max_body_bytes, 67108864)
        self.assertEqual(config.log_path, "logs/gate.jsonl")
        self.assertEqual(config.holidays_path, "holidays-cn.json")
        self.assertIn("api-docs.deepseek.com", config.schedule_source)
        self.assertEqual(
            [w.to_dict() for w in config.peak_windows],
            [
                {"days": ["Mon", "Tue", "Wed", "Thu", "Fri"],
                 "startUtc": "01:00", "endUtc": "04:00"},
                {"days": ["Mon", "Tue", "Wed", "Thu", "Fri"],
                 "startUtc": "06:00", "endUtc": "10:00"},
            ],
        )

    def test_ps1_scripts_exist_and_start_proxy_reads_config(self):
        for name in ("set-gate.ps1", "start-proxy.ps1", "stop-proxy.ps1", "README.md"):
            self.assertTrue(os.path.isfile(os.path.join(GATE_DIR, name)), name)


if __name__ == "__main__":
    unittest.main(verbosity=2)