"""DeepSeek UTC price gate -- pure gate logic (no server I/O, no network).

This module decides whether a DeepSeek API request may proceed under
DeepSeek's official peak/off-peak pricing schedule. It is deliberately
dependency-free (Python standard library only) and contains NO local-time
usage anywhere: every decision is computed from explicit UTC fields, which
makes the evaluator DST-independent by construction.

Schedule (owner-confirmed 2026-12-16, source:
https://api-docs.deepseek.com/quick_start/pricing fetched 2026-12-16):

  * Peak hours, Mon-Fri ONLY (UTC): 01:00-04:00 and 06:00-10:00.
    Windows are start-INCLUSIVE, end-EXCLUSIVE (04:00:00 sharp is off-peak).
  * Chinese public holidays: off-peak ALL DAY (holiday exemption overrides
    peak windows).
  * All other hours, including full weekends: off-peak.

The schedule is data-driven: ``peakWindowsUtc`` lives in the gate config
(array of ``{days[], startUtc, endUtc}`` objects) and the holiday calendar
lives in a JSON file. Nothing here is hard-coded.

Fail-closed contract: any problem loading or validating the config/calendar
raises :class:`GateError`; callers must refuse to run (or block requests)
rather than guess.
"""

from __future__ import annotations

import json
import os
import re
import urllib.parse
from dataclasses import dataclass
from datetime import date, datetime, time, timedelta, timezone

__all__ = [
    "WEEKDAY_NAMES",
    "GateError",
    "GateConfigError",
    "HolidayCalendarError",
    "PeakWindow",
    "GateConfig",
    "HolidayCalendar",
    "Decision",
    "load_config",
    "load_holidays",
    "evaluate",
    "next_peak_boundary",
    "resolve_path",
]

#: Weekday names as used in config ``days[]`` entries and weekday fields.
WEEKDAY_NAMES = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")

_CONFIG_REQUIRED_KEYS = frozenset(
    {
        "enabled",
        "listenHost",
        "listenPort",
        "upstreamBaseUrl",
        "holidayExempt",
        "peakWindowsUtc",
        "maxBodyBytes",
        "logPath",
        "holidaysPath",
        "scheduleSource",
    }
)
# Additive key shared with the PowerShell dispatch gate (#998/#1003). The
# Python HTTP proxy is schedule-only (it sees direct api.deepseek.com traffic),
# but it must parse the same shipped gate-config.json without failing startup.
_CONFIG_OPTIONAL_KEYS = frozenset({"exemptProviders"})
_CONFIG_ALLOWED_KEYS = _CONFIG_REQUIRED_KEYS | _CONFIG_OPTIONAL_KEYS
_WINDOW_REQUIRED_KEYS = frozenset({"days", "startUtc", "endUtc"})
_HOLIDAYS_REQUIRED_KEYS = frozenset({"coverage", "sources"})

_TIME_RE = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")
_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_YEAR_RE = re.compile(r"^\d{4}$")


class GateError(Exception):
    """Base class for all gate configuration / evaluation problems."""


class GateConfigError(GateError):
    """The gate config file is missing, unreadable, or invalid."""


class HolidayCalendarError(GateError):
    """The holiday calendar file is missing, unreadable, or invalid."""


# --------------------------------------------------------------------------
# Data model
# --------------------------------------------------------------------------


@dataclass(frozen=True)
class PeakWindow:
    """One peak window: ``days`` (weekday names) x [start, end) UTC time."""

    days: tuple  # tuple[str, ...] subset of WEEKDAY_NAMES, unique
    start: time  # UTC, inclusive
    end: time  # UTC, exclusive (start < end; no midnight crossing)

    def to_dict(self) -> dict:
        return {
            "days": list(self.days),
            "startUtc": self.start.strftime("%H:%M"),
            "endUtc": self.end.strftime("%H:%M"),
        }

    def contains(self, weekday_name: str, utc_time: time) -> bool:
        """True when ``weekday_name`` at ``utc_time`` is inside this window.

        Start-inclusive, end-exclusive: 04:00:00 sharp for a 01:00-04:00
        window is OFF-peak.
        """
        return weekday_name in self.days and self.start <= utc_time < self.end


@dataclass(frozen=True)
class GateConfig:
    """Validated gate configuration (see ``gate-config.json`` schema)."""

    enabled: bool
    listen_host: str
    listen_port: int
    upstream_base_url: str
    holiday_exempt: bool
    peak_windows: tuple  # tuple[PeakWindow, ...]
    max_body_bytes: int
    log_path: str
    holidays_path: str
    schedule_source: str
    config_path: str  # absolute path the config was loaded from
    exempt_providers: tuple = ()  # optional additive key; schedule-only proxy

    @property
    def config_dir(self) -> str:
        """Directory containing the config file (base for relative paths)."""
        return os.path.dirname(self.config_path)


@dataclass(frozen=True)
class Decision:
    """Result of evaluating one UTC instant against the schedule.

    ``reason_code`` is one of:

    * ``off_peak``       -- allowed; outside every peak window.
    * ``holiday_exempt`` -- allowed; Chinese public holiday override.
    * ``peak_window``    -- blocked; inside a configured peak window.
    * ``gate_error``     -- blocked (fail-closed); constructed by callers
      when evaluation itself raised unexpectedly.
    """

    allowed: bool
    reason_code: str
    details: dict


class HolidayCalendar:
    """Validated Chinese public-holiday calendar (flat YYYY-MM-DD lists)."""

    def __init__(self, by_year: dict, sources: dict, calendar_path: str):
        self._by_year = by_year  # dict[str, frozenset[date]]
        self.sources = sources
        self.calendar_path = calendar_path

    @property
    def years(self) -> list:
        """Sorted list of covered year strings, e.g. ``["2025", "2026"]``."""
        return sorted(self._by_year)

    def is_holiday(self, day: date) -> bool:
        """True only for dates inside an explicitly covered year.

        Strict direction: dates outside the coverage (e.g. 2028+) are NOT
        holidays -- they get normal (possibly peak) treatment.
        """
        year_dates = self._by_year.get(str(day.year))
        return year_dates is not None and day in year_dates


# --------------------------------------------------------------------------
# Loading / validation
# --------------------------------------------------------------------------


def resolve_path(base_dir: str, value: str) -> str:
    """Resolve a possibly-relative config value against ``base_dir``."""
    if os.path.isabs(value):
        return os.path.normpath(value)
    return os.path.normpath(os.path.join(base_dir, value))


def _require_mapping(obj, what: str, required: frozenset, allowed: frozenset = None) -> dict:
    if not isinstance(obj, dict):
        raise GateConfigError("%s: expected a JSON object, got %s" % (what, type(obj).__name__))
    known = required if allowed is None else allowed
    unknown = sorted(set(obj) - known)
    if unknown:
        raise GateConfigError("%s: unknown key(s) %s" % (what, ", ".join(repr(k) for k in unknown)))
    missing = sorted(required - set(obj))
    if missing:
        raise GateConfigError("%s: missing required key(s) %s" % (what, ", ".join(repr(k) for k in missing)))
    return obj


def _require_bool(obj: dict, key: str, what: str) -> bool:
    value = obj[key]
    if not isinstance(value, bool):
        raise GateConfigError("%s: key %r must be a boolean" % (what, key))
    return value


def _require_int(obj: dict, key: str, what: str) -> int:
    value = obj[key]
    if isinstance(value, bool) or not isinstance(value, int):
        raise GateConfigError("%s: key %r must be an integer" % (what, key))
    return value


def _require_str(obj: dict, key: str, what: str, allow_empty: bool = False) -> str:
    value = obj[key]
    if not isinstance(value, str):
        raise GateConfigError("%s: key %r must be a string" % (what, key))
    if not allow_empty and not value.strip():
        raise GateConfigError("%s: key %r must be a non-empty string" % (what, key))
    return value


def _parse_hhmm(value: str, what: str) -> time:
    if not isinstance(value, str) or not _TIME_RE.match(value):
        raise GateConfigError("%s: time %r must match HH:MM (24h, 00:00-23:59)" % (what, value))
    hour, minute = (int(part) for part in value.split(":"))
    return time(hour, minute)


def load_config(path) -> GateConfig:
    """Load and STRICTLY validate a gate config JSON file.

    Any unknown key (other than the additive optional ``exemptProviders``),
    missing key, or wrong type raises :class:`GateConfigError` (fail closed:
    callers must refuse to start). Relative ``logPath`` / ``holidaysPath``
    values are resolved by callers against :attr:`GateConfig.config_dir` via
    :func:`resolve_path`.
    """
    what = "gate config"
    try:
        with open(path, "r", encoding="utf-8-sig") as handle:
            raw = handle.read()
    except OSError as exc:
        raise GateConfigError("cannot read gate config %r: %s" % (path, exc)) from exc
    try:
        obj = json.loads(raw)
    except ValueError as exc:
        raise GateConfigError("gate config %r is not valid JSON: %s" % (path, exc)) from exc

    _require_mapping(obj, what, _CONFIG_REQUIRED_KEYS, _CONFIG_ALLOWED_KEYS)

    enabled = _require_bool(obj, "enabled", what)
    listen_host = _require_str(obj, "listenHost", what)
    listen_port = _require_int(obj, "listenPort", what)
    if not (0 <= listen_port <= 65535):
        raise GateConfigError("%s: listenPort must be 0-65535 (0 = OS-assigned)" % what)
    holiday_exempt = _require_bool(obj, "holidayExempt", what)

    upstream_base_url = _require_str(obj, "upstreamBaseUrl", what)
    try:
        parts = urllib.parse.urlsplit(upstream_base_url)
    except ValueError as exc:
        raise GateConfigError("%s: upstreamBaseUrl is not a valid URL: %s" % (what, exc)) from exc
    if parts.scheme not in ("http", "https"):
        raise GateConfigError("%s: upstreamBaseUrl scheme must be http or https" % what)
    if not parts.hostname:
        raise GateConfigError("%s: upstreamBaseUrl must include a host" % what)
    if parts.query or parts.fragment:
        raise GateConfigError("%s: upstreamBaseUrl must not contain a query or fragment" % what)

    raw_windows = obj["peakWindowsUtc"]
    if not isinstance(raw_windows, list):
        raise GateConfigError("%s: key 'peakWindowsUtc' must be an array" % what)
    windows = []
    for index, raw_window in enumerate(raw_windows):
        where = "%s peakWindowsUtc[%d]" % (what, index)
        _require_mapping(raw_window, where, _WINDOW_REQUIRED_KEYS)
        raw_days = raw_window["days"]
        if not isinstance(raw_days, list) or not raw_days:
            raise GateConfigError("%s: 'days' must be a non-empty array" % where)
        days = []
        for raw_day in raw_days:
            if not isinstance(raw_day, str) or raw_day not in WEEKDAY_NAMES:
                raise GateConfigError(
                    "%s: day %r must be one of %s" % (where, raw_day, ", ".join(WEEKDAY_NAMES))
                )
            if raw_day in days:
                raise GateConfigError("%s: duplicate day %r in 'days'" % (where, raw_day))
            days.append(raw_day)
        start = _parse_hhmm(raw_window["startUtc"], "%s 'startUtc'" % where)
        end = _parse_hhmm(raw_window["endUtc"], "%s 'endUtc'" % where)
        if start == end:
            raise GateConfigError("%s: startUtc and endUtc must differ" % where)
        if start > end:
            raise GateConfigError(
                "%s: windows must not cross midnight (split into two entries); got %s-%s"
                % (where, raw_window["startUtc"], raw_window["endUtc"])
            )
        windows.append(PeakWindow(days=tuple(days), start=start, end=end))

    max_body_bytes = _require_int(obj, "maxBodyBytes", what)
    if max_body_bytes <= 0:
        raise GateConfigError("%s: maxBodyBytes must be positive" % what)
    log_path = _require_str(obj, "logPath", what)
    holidays_path = _require_str(obj, "holidaysPath", what)
    schedule_source = _require_str(obj, "scheduleSource", what)

    # Optional provider-exemption list (#998): validated (fail closed on bad
    # type/entries) but not used by the schedule-only HTTP proxy.
    exempt_providers = []
    if "exemptProviders" in obj:
        raw_exempt = obj["exemptProviders"]
        if not isinstance(raw_exempt, list):
            raise GateConfigError("%s: key 'exemptProviders' must be an array" % what)
        for index, raw_provider in enumerate(raw_exempt):
            if not isinstance(raw_provider, str) or not raw_provider.strip():
                raise GateConfigError(
                    "%s: exemptProviders[%d] must be a non-empty string" % (what, index)
                )
            provider = raw_provider.strip().lower()
            if provider in exempt_providers:
                raise GateConfigError(
                    "%s: exemptProviders contains duplicate provider %r" % (what, provider)
                )
            exempt_providers.append(provider)

    return GateConfig(
        enabled=enabled,
        listen_host=listen_host,
        listen_port=listen_port,
        upstream_base_url=upstream_base_url,
        holiday_exempt=holiday_exempt,
        peak_windows=tuple(windows),
        max_body_bytes=max_body_bytes,
        log_path=log_path,
        holidays_path=holidays_path,
        schedule_source=schedule_source,
        config_path=os.path.abspath(path),
        exempt_providers=tuple(exempt_providers),
    )


def load_holidays(path) -> HolidayCalendar:
    """Load and STRICTLY validate the holiday calendar JSON file.

    Expected shape::

        {"coverage": {"2025": ["YYYY-MM-DD", ...], ...}, "sources": {...}}

    Unknown keys, malformed years, or invalid dates raise
    :class:`HolidayCalendarError` (fail closed at startup).
    """
    what = "holiday calendar"
    try:
        with open(path, "r", encoding="utf-8-sig") as handle:
            raw = handle.read()
    except OSError as exc:
        raise HolidayCalendarError("cannot read holiday calendar %r: %s" % (path, exc)) from exc
    try:
        obj = json.loads(raw)
    except ValueError as exc:
        raise HolidayCalendarError("holiday calendar %r is not valid JSON: %s" % (path, exc)) from exc

    if not isinstance(obj, dict):
        raise HolidayCalendarError("%s: expected a JSON object" % what)
    unknown = sorted(set(obj) - _HOLIDAYS_REQUIRED_KEYS)
    if unknown:
        raise HolidayCalendarError(
            "%s: unknown key(s) %s" % (what, ", ".join(repr(k) for k in unknown))
        )
    missing = sorted(_HOLIDAYS_REQUIRED_KEYS - set(obj))
    if missing:
        raise HolidayCalendarError(
            "%s: missing required key(s) %s" % (what, ", ".join(repr(k) for k in missing))
        )

    coverage = obj["coverage"]
    if not isinstance(coverage, dict):
        raise HolidayCalendarError("%s: 'coverage' must be an object" % what)
    sources = obj["sources"]
    if not isinstance(sources, dict):
        raise HolidayCalendarError("%s: 'sources' must be an object" % what)

    by_year = {}
    for year, raw_dates in coverage.items():
        if not isinstance(year, str) or not _YEAR_RE.match(year):
            raise HolidayCalendarError("%s: coverage year %r must be a 4-digit year string" % (what, year))
        if not isinstance(raw_dates, list):
            raise HolidayCalendarError("%s: coverage[%r] must be an array of YYYY-MM-DD strings" % (what, year))
        day_set = set()
        for raw_date in raw_dates:
            if not isinstance(raw_date, str) or not _DATE_RE.match(raw_date):
                raise HolidayCalendarError(
                    "%s: coverage[%r] entry %r is not a YYYY-MM-DD string" % (what, year, raw_date)
                )
            try:
                parsed = date.fromisoformat(raw_date)
            except ValueError as exc:
                raise HolidayCalendarError(
                    "%s: coverage[%r] entry %r is not a real calendar date" % (what, year, raw_date)
                ) from exc
            day_set.add(parsed)
        by_year[year] = frozenset(day_set)

    return HolidayCalendar(by_year=by_year, sources=sources, calendar_path=os.path.abspath(path))


# --------------------------------------------------------------------------
# Evaluation
# --------------------------------------------------------------------------


def _to_utc(utc_datetime: datetime) -> datetime:
    """Normalize an input datetime to UTC using ONLY UTC arithmetic.

    Aware datetimes are converted with :meth:`datetime.astimezone` against an
    explicit ``timezone.utc`` target (pure offset math, no local-time API).
    Naive datetimes are documented to be interpreted AS UTC.
    """
    if not isinstance(utc_datetime, datetime):
        raise GateError("evaluate() requires a datetime, got %r" % type(utc_datetime).__name__)
    if utc_datetime.tzinfo is None:
        return utc_datetime.replace(tzinfo=timezone.utc)
    return utc_datetime.astimezone(timezone.utc)


def evaluate(utc_datetime: datetime, config: GateConfig, holidays: HolidayCalendar) -> Decision:
    """Decide whether a request at ``utc_datetime`` (UTC) may proceed.

    Uses ONLY UTC fields of the input -- no local time, no ``time.localtime``
    calls, and no naive no-argument wall-clock calls -- so results are
    DST-independent by construction. Evaluation order:

    1. Holiday exemption (when ``config.holiday_exempt``) overrides peak.
    2. Peak window match: weekday in ``days`` AND ``start <= t < end``.
    3. Otherwise off-peak.
    """
    moment = _to_utc(utc_datetime)
    day = moment.date()
    weekday_name = WEEKDAY_NAMES[day.weekday()]
    clock = moment.time()

    if config.holiday_exempt and holidays.is_holiday(day):
        return Decision(
            allowed=True,
            reason_code="holiday_exempt",
            details={"date": day.isoformat(), "weekday": weekday_name},
        )

    for window in config.peak_windows:
        if window.contains(weekday_name, clock):
            return Decision(
                allowed=False,
                reason_code="peak_window",
                details={"date": day.isoformat(), "weekday": weekday_name, "window": window.to_dict()},
            )

    return Decision(
        allowed=True,
        reason_code="off_peak",
        details={"date": day.isoformat(), "weekday": weekday_name},
    )


def next_peak_boundary(
    utc_datetime: datetime, config: GateConfig, holidays: HolidayCalendar
):
    """Return the next peak-window start (UTC datetime) strictly after now.

    Scans up to 8 days ahead (a full week plus one day, so the result is
    always found for any weekly schedule). Holiday-exempt days are skipped
    when ``config.holiday_exempt`` is true, matching :func:`evaluate`.
    Returns ``None`` only if no window could start in the scan range.
    """
    now = _to_utc(utc_datetime)
    best = None
    for offset in range(0, 9):
        day = (now + timedelta(days=offset)).date()
        weekday_name = WEEKDAY_NAMES[day.weekday()]
        if config.holiday_exempt and holidays.is_holiday(day):
            continue
        for window in config.peak_windows:
            if weekday_name not in window.days:
                continue
            candidate = datetime.combine(day, window.start, tzinfo=timezone.utc)
            if candidate > now and (best is None or candidate < best):
                best = candidate
    return best