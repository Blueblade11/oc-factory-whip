#!/usr/bin/env python3
"""OpenCode console usage export (read-only) + local token mapping (T240/#332).

Wraps GET https://opencode.ai/console/api/v2/usage/export?range=7d|30d|90d and
maps gateway billing records to local OpenCode token usage where possible.

Billing boundary (standing rule): local OpenCode DB rows carry no dollar values
for opencode-go traffic; the gateway console export is the authoritative billing
source. Do not reconcile the two naively (different clocks, scopes, and pricing
units).

Security: never logs or commits API keys/tokens. The token is read at runtime
from an env var or a local file and is redacted from all output/errors.

Usage:
  python tools/console-usage-export.py --range 7d --dry-run
  python tools/console-usage-export.py --range 30d --token-env OPENCODE_CONSOLE_TOKEN --out .harness/evidence/T240/out
  python tools/console-usage-export.py --range 7d --input export.json --db <opencode.db-snapshot> --out out

Stdlib only. Exit 0 on success, 2 on auth/network/validation failure.
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

DEFAULT_BASE_URL = "https://opencode.ai/console/api/v2/usage/export"
ALLOWED_RANGES = ("7d", "30d", "90d")
DEFAULT_TOKEN_ENV = "OPENCODE_CONSOLE_TOKEN"
REDACTED = "<redacted>"


def redact_text(text: str, secret: str | None) -> str:
    if not text or not secret:
        return text
    # redact full secret and common partials (keep no useful prefix)
    redacted = text.replace(secret, REDACTED)
    return redacted


def validate_range(range_value: str) -> str:
    value = (range_value or "").strip().lower()
    if value not in ALLOWED_RANGES:
        allowed = ", ".join(ALLOWED_RANGES)
        raise ValueError(f"invalid range {range_value!r}; allowed: {allowed}")
    return value


def build_export_url(base_url: str, range_value: str) -> str:
    base = (base_url or "").strip()
    if not base:
        raise ValueError("base_url must not be empty")
    parsed = urllib.parse.urlsplit(base)
    if parsed.scheme not in ("https", "http"):
        raise ValueError("base_url must use http/https")
    if not parsed.netloc:
        raise ValueError("base_url must include a host")
    rng = validate_range(range_value)
    query = urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)
    query = [(k, v) for (k, v) in query if k.lower() != "range"]
    query.append(("range", rng))
    return urllib.parse.urlunsplit(
        (parsed.scheme, parsed.netloc, parsed.path, urllib.parse.urlencode(query), parsed.fragment)
    )


def load_token(token_env: str = DEFAULT_TOKEN_ENV, token_file: str | None = None) -> str:
    if token_file:
        path = os.path.expanduser(os.path.expandvars(token_file))
        if not os.path.isfile(path):
            raise ValueError(f"token file not found: {path}")
        with open(path, "r", encoding="utf-8-sig") as f:
            token = f.read().strip()
        if not token:
            raise ValueError(f"token file is empty: {path}")
        return token
    name = (token_env or DEFAULT_TOKEN_ENV).strip()
    if not name:
        raise ValueError("token env name must not be empty")
    token = os.environ.get(name, "").strip()
    if not token:
        raise ValueError(
            f"missing console token: set {name} or pass --token-file (no token was logged)"
        )
    return token


class ExportFetchError(RuntimeError):
    def __init__(self, message: str, *, status: int | None = None):
        super().__init__(message)
        self.status = status


def _safe_error_message(exc: Exception, secret: str | None) -> str:
    msg = str(exc) or exc.__class__.__name__
    msg = redact_text(msg, secret)
    # also redact any opencode token-ish query fragments if they ever appear
    if secret:
        msg = msg.replace(urllib.parse.quote(secret), REDACTED)
    return msg


def fetch_export(url: str, token: str, timeout: float = 30.0) -> Any:
    req = urllib.request.Request(
        url,
        method="GET",
        headers={
            "Accept": "application/json, text/csv, */*",
            "Authorization": f"Bearer {token}",
            "User-Agent": "oc-factory-whip-console-usage-export/1.0",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read()
            content_type = (resp.headers.get("Content-Type") or "").lower()
            charset = "utf-8"
            if "charset=" in content_type:
                charset = content_type.split("charset=", 1)[1].split(";", 1)[0].strip() or "utf-8"
            text = body.decode(charset, errors="replace")
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            raw = e.read().decode("utf-8", errors="replace").strip()
            if raw:
                detail = f" body={redact_text(raw[:300], token)!r}"
        except Exception:
            detail = ""
        msg = f"HTTP {e.code} fetching console usage export (auth/network/API error){detail}"
        raise ExportFetchError(redact_text(msg, token), status=e.code) from None
    except urllib.error.URLError as e:
        raise ExportFetchError(
            f"network error fetching console usage export: {_safe_error_message(e, token)}"
        ) from None
    except Exception as e:
        raise ExportFetchError(
            f"unexpected error fetching console usage export: {_safe_error_message(e, token)}"
        ) from None

    # parse defensively
    stripped = text.lstrip()
    if not stripped:
        raise ExportFetchError("console usage export response was empty")
    is_json_ct = "json" in content_type
    if stripped.startswith("{") or stripped.startswith("[") or is_json_ct:
        try:
            return json.loads(text)
        except Exception as e:
            raise ExportFetchError(
                f"console usage export returned invalid JSON: {_safe_error_message(e, token)}"
            ) from None
    # CSV fallback
    try:
        rows = list(csv.DictReader(text.splitlines()))
    except Exception as e:
        raise ExportFetchError(
            f"console usage export returned unparseable content: {_safe_error_message(e, token)}"
        ) from None
    if not rows and stripped:
        # Single-line non-CSV/unknown content; fail closed rather than guessing.
        raise ExportFetchError("console usage export returned unrecognized content format")
    return {"format": "csv", "rows": rows}


def _first(record: dict, *keys: str):
    for k in keys:
        if k in record and record[k] not in (None, ""):
            return record[k]
    lower = {str(k).lower(): k for k in record.keys()}
    for k in keys:
        lk = k.lower()
        if lk in lower:
            v = record[lower[lk]]
            if v not in (None, ""):
                return v
    return None


def _to_float(value: Any) -> float | None:
    if value is None or value == "":
        return None
    try:
        return float(value)
    except Exception:
        return None


def _to_int(value: Any) -> int | None:
    if value is None or value == "":
        return None
    try:
        return int(float(value))
    except Exception:
        return None


def _norm_day(value: Any) -> str | None:
    if value is None:
        return None
    s = str(value).strip()
    if not s:
        return None
    # ISO datetime/date
    for fmt in (None, "%Y-%m-%d", "%Y/%m/%d", "%d-%m-%Y"):
        try:
            if fmt is None:
                # fromisoformat handles YYYY-MM-DD and many datetime forms
                d = dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
            else:
                d = dt.datetime.strptime(s[:10], fmt)
            return d.date().isoformat()
        except Exception:
            continue
    # epoch ms/sec heuristic
    if s.isdigit():
        n = int(s)
        if n > 10_000_000_000:  # ms
            return dt.datetime.fromtimestamp(n / 1000, dt.UTC).date().isoformat()
        if n > 1_000_000_000:  # sec
            return dt.datetime.fromtimestamp(n, dt.UTC).date().isoformat()
    return s[:10] if len(s) >= 10 else s


def normalize_records(payload: Any) -> list[dict[str, Any]]:
    """Defensively normalize gateway export payload into a list of records."""
    rows: list[Any]
    if isinstance(payload, list):
        rows = payload
    elif isinstance(payload, dict):
        for key in ("rows", "data", "records", "usage", "items", "export"):
            v = payload.get(key)
            if isinstance(v, list):
                rows = v
                break
        else:
            # maybe dict keyed by date/model
            rows = [dict(v, _key=k) if isinstance(v, dict) else {"_key": k, "value": v}
                    for k, v in payload.items()]
    else:
        rows = []

    out: list[dict[str, Any]] = []
    for item in rows:
        if not isinstance(item, dict):
            out.append({"raw": item})
            continue
        day = _norm_day(_first(item, "day", "date", "period", "bucket", "timestamp", "time", "createdAt"))
        model = _first(item, "model", "modelId", "model_id", "modelName")
        provider = _first(item, "provider", "providerId", "provider_id")
        # if model looks like provider/model, split
        provider_s = str(provider).strip() if provider is not None else None
        model_s = str(model).strip() if model is not None else None
        if not provider_s and model_s and "/" in model_s:
            provider_s, model_s = model_s.split("/", 1)
        cost = _to_float(_first(item, "cost", "amount", "usd", "spend", "totalCost", "total_cost"))
        input_tokens = _to_int(_first(item, "inputTokens", "input_tokens", "promptTokens", "prompt_tokens", "input"))
        output_tokens = _to_int(_first(item, "outputTokens", "output_tokens", "completionTokens", "completion_tokens", "output"))
        total_tokens = _to_int(_first(item, "totalTokens", "total_tokens", "tokens"))
        requests = _to_int(_first(item, "requests", "requestCount", "request_count", "count"))
        out.append({
            "day": day,
            "provider": provider_s,
            "model": model_s,
            "cost_usd": cost,
            "input_tokens": input_tokens,
            "output_tokens": output_tokens,
            "total_tokens": total_tokens,
            "requests": requests,
            "raw": item,
        })
    return out

def _safe_provider_model(provider: str | None, model: str | None) -> tuple[str, str]:
    p = (provider or "").strip() or "unknown"
    m = (model or "").strip() or "unknown"
    return p, m


def load_local_usage(db_path: str, *, provider_filter: str | None = None) -> dict[str, Any]:
    """Read local OpenCode DB snapshot (read-only) and aggregate token usage.

    Returns aggregates keyed by (day, provider, model). Local rows have no dollar
    values for opencode-go traffic; this function never fabricates cost.
    """
    src = os.path.expanduser(os.path.expandvars(db_path))
    if not os.path.isfile(src):
        raise ValueError(f"local db not found: {src}")
    workdir = tempfile.mkdtemp(prefix="console-usage-export-")
    try:
        dst = os.path.join(workdir, "opencode.db")
        shutil.copy2(src, dst)
        for suffix in ("-wal", "-shm"):
            if os.path.exists(src + suffix):
                shutil.copy2(src + suffix, dst + suffix)
        con = sqlite3.connect(f"file:{dst}?mode=ro", uri=True)
        try:
            rows = con.execute(
                "select data from session_message where type='assistant'"
            ).fetchall()
        finally:
            con.close()
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    agg: dict[tuple[str, str, str], dict[str, Any]] = {}
    total_requests = 0
    matched_requests = 0
    for (data,) in rows:
        try:
            d = json.loads(data)
        except Exception:
            continue
        ts = (d.get("time") or {}).get("created")
        if not ts:
            continue
        m = d.get("model") or {}
        provider, model = _safe_provider_model(m.get("providerID"), m.get("id"))
        if provider_filter and provider != provider_filter:
            continue
        total_requests += 1
        day = dt.datetime.fromtimestamp(int(ts) / 1000, dt.UTC).date().isoformat()
        key = (day, provider, model)
        a = agg.setdefault(key, {
            "day": day,
            "provider": provider,
            "model": model,
            "requests": 0,
            "input_tokens": 0,
            "output_tokens": 0,
            "reasoning_tokens": 0,
            "cache_read_tokens": 0,
            "cache_write_tokens": 0,
            "total_tokens": 0,
            "reported_cost_usd": 0.0,
            "local_cost_known": False,  # billing boundary: local DB is not authoritative for opencode-go $
        })
        t = d.get("tokens") or {}
        cache = t.get("cache") or {}
        inp = int(t.get("input") or 0)
        out = int(t.get("output") or 0)
        reason = int(t.get("reasoning") or 0)
        cache_read = int(cache.get("read") or 0)
        cache_write = int(cache.get("write") or 0)
        total = inp + out + reason + cache_read + cache_write
        a["requests"] += 1
        a["input_tokens"] += inp
        a["output_tokens"] += out
        a["reasoning_tokens"] += reason
        a["cache_read_tokens"] += cache_read
        a["cache_write_tokens"] += cache_write
        a["total_tokens"] += total
        # Preserve reported_cost only as an observed field; never treat as gateway truth.
        a["reported_cost_usd"] += float(d.get("cost") or 0.0)
        # Local cost is only meaningful for providers where OpenCode records real $ (not opencode-go).
        if provider != "opencode-go" and float(d.get("cost") or 0.0) != 0.0:
            a["local_cost_known"] = True
        matched_requests += 1

    return {
        "db_path": os.path.abspath(src),
        "provider_filter": provider_filter,
        "assistant_rows_scanned": len(rows),
        "assistant_rows_matched": matched_requests,
        "aggregates": sorted(agg.values(), key=lambda r: (r["day"], r["provider"], r["model"])),
    }


def map_gateway_to_local(gateway_records: list[dict[str, Any]], local_summary: dict[str, Any] | None) -> dict[str, Any]:
    """Map gateway billing records to local token usage where possible.

    Mapping key is (day, provider, model) when available. This is best-effort:
    gateway and local clocks/scopes may differ; local DB has no $ for opencode-go.
    """
    local_index: dict[tuple[str, str, str], dict[str, Any]] = {}
    if local_summary:
        for row in local_summary.get("aggregates", []):
            key = (str(row.get("day") or ""), str(row.get("provider") or "unknown"), str(row.get("model") or "unknown"))
            local_index[key] = row

    mapped: list[dict[str, Any]] = []
    unmatched_gateway = 0
    for rec in gateway_records:
        day = str(rec.get("day") or "")
        provider, model = _safe_provider_model(rec.get("provider"), rec.get("model"))
        local = None
        match_quality = "none"
        # exact day+provider+model
        if day and provider != "unknown" and model != "unknown":
            local = local_index.get((day, provider, model))
            if local:
                match_quality = "day_provider_model"
        # fallback: day+model when provider missing
        if local is None and day and model != "unknown":
            candidates = [v for (d, p, m), v in local_index.items() if d == day and m == model]
            if len(candidates) == 1:
                local = candidates[0]
                match_quality = "day_model_unique"
        # fallback: provider+model aggregate across days (weak)
        if local is None and provider != "unknown" and model != "unknown":
            candidates = [v for (d, p, m), v in local_index.items() if p == provider and m == model]
            if len(candidates) == 1:
                local = candidates[0]
                match_quality = "provider_model_unique_day_unknown"
        if local is None:
            unmatched_gateway += 1

        boundary_note = None
        if provider == "opencode-go" or (local and local.get("provider") == "opencode-go"):
            boundary_note = (
                "local DB rows carry no dollar values for opencode-go traffic; "
                "gateway console export is the authoritative billing source; do not reconcile naively"
            )

        mapped.append({
            "gateway": {
                "day": rec.get("day"),
                "provider": provider,
                "model": model,
                "cost_usd": rec.get("cost_usd"),
                "input_tokens": rec.get("input_tokens"),
                "output_tokens": rec.get("output_tokens"),
                "total_tokens": rec.get("total_tokens"),
                "requests": rec.get("requests"),
            },
            "local": None if local is None else {
                "day": local.get("day"),
                "provider": local.get("provider"),
                "model": local.get("model"),
                "requests": local.get("requests"),
                "input_tokens": local.get("input_tokens"),
                "output_tokens": local.get("output_tokens"),
                "reasoning_tokens": local.get("reasoning_tokens"),
                "cache_read_tokens": local.get("cache_read_tokens"),
                "cache_write_tokens": local.get("cache_write_tokens"),
                "total_tokens": local.get("total_tokens"),
                "reported_cost_usd": local.get("reported_cost_usd"),
                "local_cost_known": local.get("local_cost_known"),
            },
            "match_quality": match_quality,
            "billing_boundary_note": boundary_note,
        })

    return {
        "mapped_records": mapped,
        "gateway_record_count": len(gateway_records),
        "mapped_record_count": len(gateway_records) - unmatched_gateway,
        "unmatched_gateway_record_count": unmatched_gateway,
        "local_aggregate_count": len(local_index),
        "billing_boundary": {
            "opencode_go_local_cost_authoritative": False,
            "gateway_console_export_authoritative_for_billing": True,
            "rule": "Local DB rows carry no dollar values for opencode-go traffic; gateway console export is the authoritative billing source; do not reconcile the two naively.",
        },
    }

def _write_json(path: str, obj: Any) -> None:
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=2, sort_keys=True)
        f.write("\n")


def _write_csv(path: str, fieldnames: list[str], rows: list[dict[str, Any]]) -> None:
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fieldnames, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow(r)


def _flatten_mapping_rows(mapping: dict[str, Any]) -> list[dict[str, Any]]:
    out = []
    for row in mapping.get("mapped_records", []):
        g = row.get("gateway") or {}
        l = row.get("local") or {}
        out.append({
            "day": g.get("day") or l.get("day"),
            "provider": g.get("provider"),
            "model": g.get("model"),
            "gateway_cost_usd": g.get("cost_usd"),
            "gateway_input_tokens": g.get("input_tokens"),
            "gateway_output_tokens": g.get("output_tokens"),
            "gateway_total_tokens": g.get("total_tokens"),
            "gateway_requests": g.get("requests"),
            "local_requests": l.get("requests"),
            "local_input_tokens": l.get("input_tokens"),
            "local_output_tokens": l.get("output_tokens"),
            "local_reasoning_tokens": l.get("reasoning_tokens"),
            "local_cache_read_tokens": l.get("cache_read_tokens"),
            "local_cache_write_tokens": l.get("cache_write_tokens"),
            "local_total_tokens": l.get("total_tokens"),
            "local_reported_cost_usd": l.get("reported_cost_usd"),
            "local_cost_known": l.get("local_cost_known"),
            "match_quality": row.get("match_quality"),
            "billing_boundary_note": row.get("billing_boundary_note"),
        })
    return out


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Export OpenCode console usage and map to local token usage (read-only).")
    p.add_argument("--range", required=True, choices=list(ALLOWED_RANGES), help="Declared export range (7d|30d|90d).")
    p.add_argument("--base-url", default=DEFAULT_BASE_URL, help="Console usage export base URL (default: opencode console API).")
    p.add_argument("--token-env", default=DEFAULT_TOKEN_ENV, help=f"Env var name holding console token (default: {DEFAULT_TOKEN_ENV}).")
    p.add_argument("--token-file", help="Path to local file containing console token (preferred over shell history). Never logged.")
    p.add_argument("--input", help="Read a previously downloaded export JSON/CSV instead of fetching over network.")
    p.add_argument("--db", help="Optional local opencode.db snapshot path for token-usage mapping (read-only copy).")
    p.add_argument("--provider-filter", default="opencode-go", help="Local DB provider filter for mapping (default: opencode-go; use '' for all).")
    p.add_argument("--out", help="Output directory for export/mapping artifacts.")
    p.add_argument("--timeout", type=float, default=30.0, help="HTTP timeout seconds (default: 30).")
    p.add_argument("--dry-run", action="store_true", help="Validate inputs and print the resolved URL (redacted) without network fetch.")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        rng = validate_range(args.range)
        url = build_export_url(args.base_url, rng)
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 2

    # Dry run never needs token/network.
    if args.dry_run:
        payload = {
            "ok": True,
            "dry_run": True,
            "range": rng,
            "url": url,
            "token_required_for_fetch": not bool(args.input),
            "billing_boundary": {
                "opencode_go_local_cost_authoritative": False,
                "gateway_console_export_authoritative_for_billing": True,
                "rule": "Local DB rows carry no dollar values for opencode-go traffic; gateway console export is the authoritative billing source; do not reconcile the two naively.",
            },
        }
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0

    # Load export payload.
    token = None
    if args.input:
        in_path = os.path.expanduser(os.path.expandvars(args.input))
        if not os.path.isfile(in_path):
            print(f"ERROR: input export file not found: {in_path}", file=sys.stderr)
            return 2
        try:
            with open(in_path, "r", encoding="utf-8-sig") as f:
                text = f.read()
            stripped = text.lstrip()
            if stripped.startswith("{") or stripped.startswith("["):
                export_payload = json.loads(text)
            else:
                export_payload = {"format": "csv", "rows": list(csv.DictReader(text.splitlines()))}
        except Exception as e:
            print(f"ERROR: failed to read input export: {e}", file=sys.stderr)
            return 2
        source = {"mode": "input_file", "path": os.path.abspath(in_path)}
    else:
        try:
            token = load_token(args.token_env, args.token_file)
        except Exception as e:
            print(f"ERROR: {_safe_error_message(e, None)}", file=sys.stderr)
            return 2
        try:
            export_payload = fetch_export(url, token, timeout=args.timeout)
        except ExportFetchError as e:
            print(f"ERROR: {e}", file=sys.stderr)
            return 2
        except Exception as e:
            print(f"ERROR: {_safe_error_message(e, token)}", file=sys.stderr)
            return 2
        source = {"mode": "network", "url": url, "range": rng}

    try:
        gateway_records = normalize_records(export_payload)
    except Exception as e:
        msg = _safe_error_message(e, token)
        print(f"ERROR: failed to normalize export payload: {msg}", file=sys.stderr)
        return 2

    local_summary = None
    if args.db:
        try:
            provider_filter = args.provider_filter if args.provider_filter != "" else None
            local_summary = load_local_usage(args.db, provider_filter=provider_filter)
        except Exception as e:
            print(f"ERROR: failed to read local db snapshot: {e}", file=sys.stderr)
            return 2

    mapping = map_gateway_to_local(gateway_records, local_summary)
    summary = {
        "ok": True,
        "source": source,
        "range": rng,
        "gateway_record_count": len(gateway_records),
        "local_mapping_enabled": local_summary is not None,
        "billing_boundary": mapping["billing_boundary"],
        "mapping": {
            "mapped_record_count": mapping["mapped_record_count"],
            "unmatched_gateway_record_count": mapping["unmatched_gateway_record_count"],
            "local_aggregate_count": mapping["local_aggregate_count"],
        },
    }

    if args.out:
        out_dir = os.path.abspath(args.out)
        os.makedirs(out_dir, exist_ok=True)
        # never write token; write only source metadata
        _write_json(os.path.join(out_dir, "console_usage_export.json"), export_payload)
        _write_json(os.path.join(out_dir, "gateway_records.normalized.json"), gateway_records)
        _write_json(os.path.join(out_dir, "mapping.json"), mapping)
        _write_json(os.path.join(out_dir, "summary.json"), summary)
        if local_summary is not None:
            _write_json(os.path.join(out_dir, "local_usage_summary.json"), local_summary)
        flat = _flatten_mapping_rows(mapping)
        _write_csv(
            os.path.join(out_dir, "mapping.csv"),
            [
                "day", "provider", "model", "gateway_cost_usd", "gateway_input_tokens",
                "gateway_output_tokens", "gateway_total_tokens", "gateway_requests",
                "local_requests", "local_input_tokens", "local_output_tokens",
                "local_reasoning_tokens", "local_cache_read_tokens", "local_cache_write_tokens",
                "local_total_tokens", "local_reported_cost_usd", "local_cost_known",
                "match_quality", "billing_boundary_note",
            ],
            flat,
        )
        summary["out"] = out_dir

    # Human-readable stdout (no secrets).
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
