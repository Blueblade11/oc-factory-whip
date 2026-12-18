"""DeepSeek UTC price gate -- local fail-closed HTTP proxy.

Binds a loopback port (default ``127.0.0.1:8791``) and forwards every
request to the upstream DeepSeek API (default ``https://api.deepseek.com``,
TLS verification ON) unless the UTC price gate blocks it:

* Blocked (inside a peak window, not a holiday) -> HTTP 402 with a fixed
  JSON error body; nothing is ever sent upstream.
* Off-peak / holiday / gate disabled -> forwarded (``enabled:false`` is a
  transparent passthrough; routing is preserved, logging still happens).
* Upstream or forwarding errors -> HTTP 502 JSON error. The proxy NEVER
  falls through to a direct connection.

Fail-closed at infrastructure level: the process refuses to start when the
config or holiday calendar is missing/corrupt/unknown-keyed, or when the
listen port is occupied.

Non-forwarded endpoints:
  GET /_gate/health -> 200 {"status":"ok"}
  GET /_gate/status -> current decision for the injected clock + schedule.

Logging: one JSONL record per request decision at ``logPath`` (relative
paths resolve against the config file's directory). Records contain ONLY:
ts, decision, reason, method, path, model (sanitized or null),
upstream_status, duration_ms. Request headers, Authorization values and
API keys are NEVER logged. Log-write failures fall back to stderr and never
crash the proxy.

Standard library only. Python 3.12+.
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
import re
import socket
import sys
import threading
import time as time_mod
import urllib.parse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import gate

__all__ = ["create_server", "main"]

MODEL_RE = re.compile(r"[A-Za-z0-9._-]{1,64}")

# Hop-by-hop / connection-specific headers that MUST NOT be forwarded
# (RFC 7230 6.1). Content-Length is recomputed from the buffered body;
# Host is set to the upstream target.
_REQUEST_HEADERS_SKIP = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "host",
        "content-length",
    }
)
_RESPONSE_HEADERS_SKIP = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
    }
)

UPSTREAM_TIMEOUT_SECONDS = 600.0  # connect AND inter-byte read timeout
STREAM_CHUNK_SIZE = 65536
MAX_LOG_PATH_LEN = 512


def _json_bytes(payload: dict) -> bytes:
    return json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


BLOCKED_BODY = _json_bytes(
    {
        "error": {
            "message": "DeepSeek price gate: request blocked during peak hours (UTC).",
            "type": "deepseek_price_gate",
            "code": "peak_hour_blocked",
        }
    }
)
UPSTREAM_ERROR_BODY = _json_bytes(
    {
        "error": {
            "message": "DeepSeek price gate: upstream request failed; request not delivered.",
            "type": "deepseek_price_gate",
            "code": "upstream_error",
        }
    }
)
BODY_TOO_LARGE_BODY = _json_bytes(
    {
        "error": {
            "message": "DeepSeek price gate: request body exceeds the configured limit.",
            "type": "deepseek_price_gate",
            "code": "body_too_large",
        }
    }
)
BAD_REQUEST_BODY = _json_bytes(
    {
        "error": {
            "message": "DeepSeek price gate: malformed request (chunked bodies are not supported).",
            "type": "deepseek_price_gate",
            "code": "bad_request",
        }
    }
)
GATE_ERROR_BODY = _json_bytes(
    {
        "error": {
            "message": "DeepSeek price gate: internal gate error; request blocked (fail closed).",
            "type": "deepseek_price_gate",
            "code": "gate_error",
        }
    }
)


# --------------------------------------------------------------------------
# stdout/stderr helpers (pythonw.exe has sys.stdout/stderr == None)
# --------------------------------------------------------------------------


def _out(message: str) -> None:
    try:
        if sys.stdout is not None:
            sys.stdout.write(message + "\n")
            sys.stdout.flush()
    except Exception:
        pass


def _err(message: str) -> None:
    try:
        if sys.stderr is not None:
            sys.stderr.write(message + "\n")
            sys.stderr.flush()
    except Exception:
        pass


# --------------------------------------------------------------------------
# JSONL decision log
# --------------------------------------------------------------------------


class DecisionLog:
    """Append-only JSONL decision log. Write failures never crash the proxy."""

    def __init__(self, path: str):
        self.path = path
        self._lock = threading.Lock()

    def ensure_directory(self) -> None:
        try:
            directory = os.path.dirname(self.path)
            if directory:
                os.makedirs(directory, exist_ok=True)
        except OSError as exc:
            _err("deepseek-price-gate: WARNING cannot create log directory %r: %s" % (self.path, exc))

    def record(self, decision: str, reason: str, method: str, path: str, model,
               upstream_status, duration_ms: float, ts: datetime) -> None:
        # Schema is FIXED: these fields only. Never add headers/keys/bodies.
        record = {
            "ts": ts.astimezone(timezone.utc).isoformat(timespec="milliseconds"),
            "decision": decision,  # allow | block | passthrough | error
            "reason": reason,
            "method": method,
            "path": path[:MAX_LOG_PATH_LEN],
            "model": model,  # sanitized string or None; nothing else from body
            "upstream_status": upstream_status,
            "duration_ms": round(duration_ms, 3),
        }
        line = json.dumps(record, separators=(",", ":"), ensure_ascii=False) + "\n"
        try:
            with self._lock:
                with open(self.path, "a", encoding="utf-8") as handle:
                    handle.write(line)
        except Exception as exc:  # noqa: BLE001 - logging must never crash
            _err("deepseek-price-gate: log write failed (%s); falling back to stderr" % type(exc).__name__)
            try:
                _err(line.rstrip("\n"))
            except Exception:
                pass


def extract_model(body: bytes):
    """Best-effort ``model`` field from a JSON request body, sanitized.

    Returns a string matching ``[A-Za-z0-9._-]{1,64}`` or ``None``. No other
    body content is ever returned or logged.
    """
    if not body:
        return None
    try:
        parsed = json.loads(body.decode("utf-8", errors="replace"))
    except Exception:
        return None
    if not isinstance(parsed, dict):
        return None
    model = parsed.get("model")
    if not isinstance(model, str):
        return None
    if MODEL_RE.fullmatch(model):
        return model
    return None


# --------------------------------------------------------------------------
# Upstream handling
# --------------------------------------------------------------------------


def parse_upstream(base_url: str) -> dict:
    """Split a validated upstream base URL into connection parts."""
    parts = urllib.parse.urlsplit(base_url)
    port = parts.port
    if port is None:
        port = 443 if parts.scheme == "https" else 80
    base_path = parts.path.rstrip("/")
    host_header = parts.hostname if port in ((443 if parts.scheme == "https" else 80),) else \
        "%s:%d" % (parts.hostname, port)
    return {
        "scheme": parts.scheme,
        "host": parts.hostname,
        "port": port,
        "base_path": base_path,
        "host_header": host_header,
    }


class UpstreamError(Exception):
    """Forwarding failed (connect error, upstream 5xx, protocol problem)."""

    def __init__(self, reason: str, upstream_status=None):
        super().__init__(reason)
        self.reason = reason
        self.upstream_status = upstream_status


class _QuietServer(ThreadingHTTPServer):
    """ThreadingHTTPServer that REFUSES to bind an occupied port.

    ``allow_reuse_address`` is forced off: on Windows SO_REUSEADDR would
    let a second process hijack an already-bound listen port, which would
    silently violate the fail-closed "refuse to start if occupied" rule.
    """

    daemon_threads = True
    allow_reuse_address = False

    def handle_error(self, request, client_address):
        # Per-connection errors must not kill the proxy; keep it terse and
        # free of header/secret content (BaseHTTPRequestHandler's default
        # prints a full traceback).
        _err("deepseek-price-gate: connection error from %s" % (client_address,))


class GateRequestHandler(BaseHTTPRequestHandler):
    """Forwards DeepSeek API traffic under the UTC price gate."""

    server_version = "DeepSeekPriceGate/1.0"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    # -- silence the default access log (we write structured JSONL instead) --
    def log_message(self, fmt, *args):  # noqa: D401 - deliberate no-op
        pass

    # -- HTTP method entry points ------------------------------------------

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PUT(self):
        self._handle("PUT")

    def do_PATCH(self):
        self._handle("PATCH")

    def do_DELETE(self):
        self._handle("DELETE")

    def do_HEAD(self):
        self._handle("HEAD")

    def do_OPTIONS(self):
        self._handle("OPTIONS")

    # -- core request pipeline ----------------------------------------------

    def _handle(self, method: str) -> None:
        srv = self.server
        started = time_mod.monotonic()
        config = srv.gate_config
        # Keep-alive connections reuse this handler instance: reset per-request
        # framing state before anything else.
        self._headers_sent = False
        self._client_chunked = False

        target_path = urllib.parse.urlsplit(self.path).path
        if target_path in ("/_gate/health", "/_gate/status"):
            # Drain any request body so keep-alive framing stays sane; the
            # gate endpoints never forward anything.
            try:
                self._read_body()
            except Exception:
                self.close_connection = True
            if target_path == "/_gate/health":
                self._respond(200, {"status": "ok"})
            else:
                self._handle_status()
            return

        # Read (and cap) the request body first: the model field is needed
        # for logging, and the body must be buffered before forwarding.
        try:
            body = self._read_body()
        except _BodyTooLarge:
            self._log_record("error", "body_too_large", method, None, None, started)
            self._respond_bytes(413, BODY_TOO_LARGE_BODY)
            return
        except _BadRequest as exc:
            self._log_record("error", "bad_request:%s" % exc, method, None, None, started)
            self._respond_bytes(400, BAD_REQUEST_BODY)
            return

        model = extract_model(body)

        # Gate disabled: transparent passthrough (routing preserved), but
        # decisions are still logged.
        if not config.enabled:
            self._forward_or_error(method, body, "passthrough", "disabled_passthrough", model, started)
            return

        try:
            decision = gate.evaluate(srv.now(), config, srv.holidays)
        except Exception as exc:  # noqa: BLE001 - fail closed on ANY gate error
            _err("deepseek-price-gate: gate evaluation error (blocking): %s" % exc)
            self._log_record("error", "gate_error:%s" % type(exc).__name__, method, model, None, started)
            self._respond_bytes(503, GATE_ERROR_BODY)
            return

        if not decision.allowed:
            # Blocked: 402, fixed JSON body, nothing leaves the machine.
            self._log_record("block", decision.reason_code, method, model, None, started)
            self._respond_bytes(402, BLOCKED_BODY)
            return

        self._forward_or_error(method, body, "allow", decision.reason_code, model, started)

    # -- body reading ---------------------------------------------------------

    def _read_body(self) -> bytes:
        transfer_encoding = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in transfer_encoding:
            raise _BadRequest("chunked-request-body")
        content_length = self.headers.get("Content-Length")
        length = 0
        if content_length is not None:
            try:
                length = int(content_length)
            except ValueError:
                raise _BadRequest("invalid-content-length") from None
            if length < 0:
                raise _BadRequest("negative-content-length")
        max_body = self.server.gate_config.max_body_bytes
        if length > max_body:
            raise _BodyTooLarge()
        if length == 0:
            return b""
        data = bytearray()
        while len(data) < length:
            chunk = self.rfile.read(length - len(data))
            if not chunk:
                raise _BadRequest("truncated-body")
            data.extend(chunk)
        return bytes(data)

    # -- forwarding -------------------------------------------------------------

    def _forward_or_error(self, method: str, body: bytes, log_decision: str,
                          log_reason: str, model, started: float) -> None:
        """Forward to upstream; on failure answer 502 (never direct-connect)."""
        try:
            upstream_status = self._forward(method, body)
        except UpstreamError as exc:
            self._log_record("error", exc.reason, method, model, exc.upstream_status, started)
            if not self._headers_sent:
                self._respond_bytes(502, UPSTREAM_ERROR_BODY)
            else:
                # Headers already went out; the only honest move is to end
                # the connection so the client sees a failed response.
                self.close_connection = True
            return
        except Exception as exc:  # noqa: BLE001 - unexpected, still fail closed
            _err("deepseek-price-gate: unexpected forwarding error: %r" % exc)
            self._log_record("error", "forward_unexpected_error", method, model, None, started)
            if not self._headers_sent:
                self._respond_bytes(502, UPSTREAM_ERROR_BODY)
            else:
                self.close_connection = True
            return
        self._log_record(log_decision, log_reason, method, model, upstream_status, started)

    def _forward(self, method: str, body: bytes) -> int:
        """Send the request upstream and stream the response back.

        Returns the upstream status code. Raises :class:`UpstreamError` on
        any failure (before or after response headers are relayed).
        """
        srv = self.server
        upstream = srv.upstream

        headers = []
        for name, value in self.headers.items():
            if name.lower() in _REQUEST_HEADERS_SKIP:
                continue
            headers.append((name, value))
        headers.append(("Host", upstream["host_header"]))

        conn = None
        resp = None
        try:
            if upstream["scheme"] == "https":
                conn = http.client.HTTPSConnection(
                    upstream["host"], upstream["port"], timeout=UPSTREAM_TIMEOUT_SECONDS
                )  # TLS certificate verification is ON (default ssl context)
            else:
                conn = http.client.HTTPConnection(
                    upstream["host"], upstream["port"], timeout=UPSTREAM_TIMEOUT_SECONDS
                )
            path = upstream["base_path"] + self.path  # method/path/query verbatim
            # Low-level flow: http.client's request() wants a headers MAPPING
            # (it calls .items()), which would collapse duplicate header
            # lines; putrequest/putheader/endheaders preserve them verbatim.
            # Host + Content-Length are set explicitly (hop-by-hop headers
            # were already filtered out of `headers`).
            conn.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
            for name, value in headers:
                conn.putheader(name, value)
            conn.putheader("Content-Length", str(len(body)))
            conn.endheaders(body)
            resp = conn.getresponse()

            if resp.status >= 500:
                # Upstream failure: never relay a 5xx as if it were ours;
                # map to a single 502 JSON error (fail closed).
                upstream_status = resp.status
                try:
                    resp.read()
                except Exception:
                    pass
                raise UpstreamError("upstream_5xx", upstream_status)

            self._send_response_headers(resp, method)
            self._stream_body(resp, method)
            return resp.status
        except UpstreamError:
            raise
        except (http.client.HTTPException, OSError, socket.timeout) as exc:
            reason = "upstream_connect_error" if conn is None or not self._headers_sent \
                else "upstream_stream_error"
            if isinstance(exc, socket.timeout):
                reason = "upstream_timeout" if not self._headers_sent else "upstream_stream_timeout"
            raise UpstreamError(reason) from exc
        finally:
            for closer in (resp, conn):
                if closer is not None:
                    try:
                        closer.close()
                    except Exception:
                        pass

    def _send_response_headers(self, resp, method: str) -> None:
        """Relay upstream response headers (minus hop-by-hop) to the client.

        Framing: if upstream declared Content-Length it is relayed verbatim;
        otherwise (SSE / chunked / close-delimited) the body is re-chunked
        with ``Transfer-Encoding: chunked`` so HTTP/1.1 keep-alive framing
        stays correct while each upstream chunk is flushed immediately.
        """
        resp_headers = resp.getheaders()
        has_content_length = any(name.lower() == "content-length" for name, _ in resp_headers)
        bodyless = resp.status in (204, 304) or method == "HEAD"

        self._headers_sent = True
        self.send_response(resp.status)
        for name, value in resp_headers:
            if name.lower() in _RESPONSE_HEADERS_SKIP:
                continue
            if bodyless and name.lower() in ("content-length", "transfer-encoding"):
                continue
            self.send_header(name, value)
        if not bodyless and not has_content_length:
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self._client_chunked = (not bodyless) and (not has_content_length)

    def _stream_body(self, resp, method: str) -> None:
        bodyless = resp.status in (204, 304) or method == "HEAD"
        if bodyless:
            return
        while True:
            try:
                # read1() returns as soon as ANY data is available (SSE),
                # instead of blocking until STREAM_CHUNK_SIZE accumulates.
                chunk = resp.read1(STREAM_CHUNK_SIZE)
            except AttributeError:
                chunk = resp.read(STREAM_CHUNK_SIZE)
            except (http.client.HTTPException, OSError, socket.timeout) as exc:
                raise UpstreamError("upstream_stream_error" if not isinstance(exc, socket.timeout)
                                    else "upstream_stream_timeout") from exc
            if not chunk:
                break
            try:
                if self._client_chunked:
                    self.wfile.write(b"%x\r\n" % len(chunk))
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                else:
                    self.wfile.write(chunk)
                self.wfile.flush()
            except OSError as exc:
                # Client went away mid-stream; nothing to fix upstream-side.
                raise UpstreamError("client_disconnect") from exc
        if self._client_chunked:
            try:
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            except OSError:
                pass

    # -- gate-local endpoints ----------------------------------------------------

    def _handle_status(self) -> None:
        srv = self.server
        config = srv.gate_config
        moment = srv.now()
        if moment.tzinfo is None:
            moment = moment.replace(tzinfo=timezone.utc)
        moment_utc = moment.astimezone(timezone.utc)
        day = moment_utc.date()
        weekday_name = gate.WEEKDAY_NAMES[day.weekday()]

        try:
            decision = gate.evaluate(moment_utc, config, srv.holidays)
        except Exception as exc:  # noqa: BLE001 - status must still answer
            decision = gate.Decision(False, "gate_error", {"error": type(exc).__name__})
        try:
            boundary = gate.next_peak_boundary(moment_utc, config, srv.holidays)
        except Exception:
            boundary = None

        payload = {
            "status": "ok",
            "enabled": config.enabled,
            "listen": "%s:%d" % (config.listen_host, config.listen_port),
            "upstreamBaseUrl": config.upstream_base_url,
            "now": {
                "ts": moment_utc.isoformat(),
                "date": day.isoformat(),
                "weekday": weekday_name,
                "holiday": bool(srv.holidays.is_holiday(day)),
            },
            "decision": {
                "allowed": decision.allowed,
                "reason": decision.reason_code,
                "nextPeakBoundaryUtc": boundary.isoformat() if boundary is not None else None,
            },
            "schedule": {
                "holidayExempt": config.holiday_exempt,
                "peakWindowsUtc": [window.to_dict() for window in config.peak_windows],
                "scheduleSource": config.schedule_source,
            },
            "holidayCoverageYears": srv.holidays.years,
            "maxBodyBytes": config.max_body_bytes,
        }
        self._respond(200, payload)

    # -- response helpers -----------------------------------------------------------

    _headers_sent = False
    _client_chunked = False

    def _respond(self, status: int, payload: dict) -> None:
        self._respond_bytes(status, _json_bytes(payload))

    def _respond_bytes(self, status: int, payload: bytes) -> None:
        self._headers_sent = True
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
        self.wfile.flush()

    # -- logging ---------------------------------------------------------------------

    def _log_record(self, decision: str, reason: str, method: str, model,
                    upstream_status, started: float) -> None:
        duration_ms = (time_mod.monotonic() - started) * 1000.0
        self.server.decision_log.record(
            decision=decision,
            reason=reason,
            method=method,
            path=self.path,
            model=model,
            upstream_status=upstream_status,
            duration_ms=duration_ms,
            ts=self.server.now(),
        )


class _BodyTooLarge(Exception):
    pass


class _BadRequest(Exception):
    pass


# --------------------------------------------------------------------------
# Server construction / entry point
# --------------------------------------------------------------------------


def create_server(config: gate.GateConfig, holidays: gate.HolidayCalendar,
                  now=None, host: str = None, port: int = None) -> _QuietServer:
    """Build the proxy server (binds immediately; raises OSError if busy).

    ``now`` is the injectable clock (callable returning an aware datetime);
    it defaults to ``lambda: datetime.now(timezone.utc)``. ``host``/``port``
    override the config values (tests use ``port=0`` for an ephemeral bind).
    """
    bind_host = host if host is not None else config.listen_host
    bind_port = port if port is not None else config.listen_port
    upstream = parse_upstream(config.upstream_base_url)
    log_path = gate.resolve_path(config.config_dir, config.log_path)

    server = _QuietServer((bind_host, bind_port), GateRequestHandler)
    server.gate_config = config
    server.holidays = holidays
    server.upstream = upstream
    server.decision_log = DecisionLog(log_path)
    server.now = now if now is not None else (lambda: datetime.now(timezone.utc))
    server.decision_log.ensure_directory()
    return server


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        prog="proxy.py",
        description="Local fail-closed DeepSeek UTC price-gate proxy (loopback only).",
    )
    default_config = os.path.join(os.path.dirname(os.path.abspath(__file__)), "gate-config.json")
    parser.add_argument(
        "--config",
        default=default_config,
        help="path to gate-config.json (default: %(default)s)",
    )
    args = parser.parse_args(argv)

    # Fail closed at infrastructure level: config + calendar must load.
    try:
        config = gate.load_config(args.config)
        holidays = gate.load_holidays(gate.resolve_path(config.config_dir, config.holidays_path))
    except gate.GateError as exc:
        _err("deepseek-price-gate: refusing to start (config/calendar): %s" % exc)
        return 2
    except OSError as exc:
        _err("deepseek-price-gate: refusing to start (cannot read config/calendar): %s" % exc)
        return 2

    try:
        server = create_server(config, holidays)
    except OSError as exc:
        _err(
            "deepseek-price-gate: refusing to start (cannot bind %s:%d - port occupied?): %s"
            % (config.listen_host, config.listen_port, exc)
        )
        return 3

    _out(
        "deepseek-price-gate: listening on http://%s:%d (upstream %s, enabled=%s, log=%s)"
        % (
            config.listen_host,
            server.server_address[1],
            config.upstream_base_url,
            config.enabled,
            server.decision_log.path,
        )
    )
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())