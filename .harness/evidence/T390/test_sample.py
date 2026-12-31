#!/usr/bin/env python3
"""Hermetic unit + fixed-now end-to-end tests for T390 sample.py (T1143 / #1190).

No live state is read or written: synthetic SQLite fixtures, temp log/config files
and a temp --out directory only. Deterministic (fixed --now).
"""
from __future__ import annotations

import datetime
import io
import json
import os
import pathlib
import sqlite3
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

HERE = pathlib.Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import sample  # noqa: E402

UTC = datetime.timezone.utc
NOW = "2026-12-31T10:26:58Z"
RESTART = "2026-12-31T10:15:11.118Z"


def ts(s):
    return sample.parse_ts(s)


def ms_of(s):
    return sample.ms(ts(s))


SCHEMA = """
CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT);
CREATE TABLE session_v2 (id TEXT PRIMARY KEY, agent TEXT, project_id TEXT,
                         parent_id TEXT, time_created INTEGER);
CREATE TABLE session_message (session_id TEXT, type TEXT, data TEXT,
                              time_created INTEGER, time_updated INTEGER, seq INTEGER);
"""


def new_db():
    con = sqlite3.connect(":memory:")
    con.executescript(SCHEMA)
    con.execute("insert into project (id, worktree) values (?, ?)", ("p1", "F:/proj"))
    return con


def add_session(con, sid, agent="orchestrator", parent_id=None, created="2026-12-30T00:00:00Z"):
    con.execute(
        "insert into session_v2 (id, agent, project_id, parent_id, time_created) values (?,?,?,?,?)",
        (sid, agent, "p1", parent_id, ms_of(created)))


def add_assistant(con, sid, when, provider="opencode-go", model="hy4-flash", variant="default",
                  output=500, reasoning=0, seq=1):
    data = {
        "time": {"created": ms_of(when)},
        "tokens": {"output": output, "reasoning": reasoning},
        "model": {"providerID": provider, "id": model, "variant": variant},
    }
    t = ms_of(when)
    con.execute(
        "insert into session_message (session_id, type, data, time_created, time_updated, seq) values (?,?,?,?,?,?)",
        (sid, "assistant", json.dumps(data), t, t, seq))


def add_compaction(con, sid, when, status="completed", reason="auto"):
    data = {"model": {"providerID": "opencode-go", "id": "hy4-flash", "variant": "default"},
            "status": status, "reason": reason}
    t = ms_of(when)
    con.execute(
        "insert into session_message (session_id, type, data, time_created, time_updated, seq) values (?,?,?,?,?,?)",
        (sid, "compaction", json.dumps(data), t, t, 0))


def add_brief(con, child_sid, parent_sid, when, text):
    add_session(con, child_sid, agent="implementer", parent_id=parent_sid, created=when)
    t = ms_of(when)
    con.execute(
        "insert into session_message (session_id, type, data, time_created, time_updated, seq) values (?,?,?,?,?,?)",
        (child_sid, "user", json.dumps({"text": text}), t, t, 1))


def make_window_dict(requests=100, compactions=1, briefs=10, over=3, duration_s=3600,
                     hy4_default=0, hy4_total=None, orch_affected=0):
    if hy4_total is None:
        hy4_total = hy4_default
    return {
        "window": {"from_utc": "2026-12-31T09:15:11Z", "to_utc": "2026-12-31T10:15:11Z",
                   "duration_s": duration_s, "duration_hours": round(duration_s / 3600.0, 6)},
        "orchestrator": {"requests": requests, "compaction_events": compactions,
                         "affected_model_orchestrator_requests": orch_affected},
        "briefs": {"count": briefs, "over_guideline_count": over},
        "hy4_flash_model": {"total": hy4_total, "default_variant_requests": hy4_default},
    }


LOG_TEXT = (
    'timestamp=2026-12-30T15:40:00.000Z level=info run=oldrun message="server start" role=server\n'
    'timestamp=2026-12-30T15:45:00.000Z level=info run=oldrun message="server stop" role=server\n'
    'timestamp=%s level=info run=newrun message="server start" role=server\n' % RESTART
)
CFG_DOC = {
    "providers": {"opencode-go": {"models": {"hy4-flash": {"settings": {"reasoningEffort": "none"}}}}}
}


class TestHelpers(unittest.TestCase):
    def test_parse_and_format_timestamp_roundtrip(self):
        self.assertEqual(sample.fmt(sample.parse_ts("2026-12-31T10:15:11.118Z")), "2026-12-31T10:15:11Z")
        self.assertEqual(sample.fmt(sample.parse_ts("2026-12-31T10:15:11Z")), "2026-12-31T10:15:11Z")
        self.assertEqual(sample.utc(sample.ms(ts("2026-12-31T10:15:11Z"))), "2026-12-31T10:15:11Z")
        self.assertIsNone(sample.utc(0))

    def test_pct_and_percentile(self):
        self.assertEqual(sample.pct(1, 4), 25.0)
        self.assertEqual(sample.pct(0, 0), 0.0)
        self.assertIsNone(sample.percentile([], 0.5))
        self.assertEqual(sample.percentile([10], 0.9), 10)
        self.assertAlmostEqual(sample.percentile([0, 10], 0.5), 5.0)

    def test_brief_metrics_strips_harness_prologue(self):
        text = ("You are a subagent spawned by another session.\n\n"
                "[Worktree isolation] path x\n\n"
                "Task T1143 (#1190): fix the sampler. Prove: tests. Evidence report commit please. "
                + "x" * 1600)
        m = sample.brief_metrics(text)
        self.assertTrue(m["over_guideline"])
        self.assertTrue(m["has_task_id"])
        self.assertTrue(m["has_issue_ref"])
        self.assertTrue(m["has_scope_or_acceptance"])
        self.assertTrue(m["has_report_or_evidence"])
        self.assertLess(m["chars"], m["total_chars"])

    def test_brief_guideline_short_brief_not_over(self):
        m = sample.brief_metrics("Task T123 (#456): tiny scope")
        self.assertFalse(m["over_guideline"])
        self.assertTrue(m["has_task_id"])


class TestWindowMetricsPure(unittest.TestCase):
    def test_module_has_no_global_args_dependency(self):
        self.assertFalse(hasattr(sample, "args"))
        # signature accepts project explicitly
        import inspect
        params = inspect.signature(sample.window_metrics).parameters
        self.assertIn("project", params)
        self.assertEqual(params["project"].default, sample.DEFAULT_PROJECT)

    def test_window_metrics_usable_without_main(self):
        con = new_db()
        add_session(con, "orch1")
        add_assistant(con, "orch1", "2026-12-31T10:20:00Z", output=100, reasoning=0)
        add_assistant(con, "orch1", "2026-12-31T10:21:00Z", provider="opencode", model="hy4-flash-free",
                      variant="none", output=50, reasoning=0)
        w = sample.window_metrics(con, "Z:/does/not/exist.log", {"orch1"},
                                  ts("2026-12-31T10:15:11Z"), ts(NOW), project="F:/proj")
        self.assertEqual(w["orchestrator"]["requests"], 2)
        self.assertEqual(w["window"]["duration_s"], int((ts(NOW) - ts("2026-12-31T10:15:11Z")).total_seconds()))
        self.assertAlmostEqual(w["window"]["duration_hours"], w["window"]["duration_s"] / 3600.0, places=5)
        self.assertEqual(w["hy4_flash_model"]["total"], 1)
        self.assertEqual(w["hy4_flash_model"]["default_variant_requests"], 1)

    def test_window_metrics_project_filter_and_briefs(self):
        con = new_db()
        add_session(con, "orch1")
        add_session(con, "other", agent="orchestrator")
        con.execute("update project set worktree='F:/other' where id='p1'")
        con.execute("insert into project (id, worktree) values ('p2','F:/proj')")
        con.execute("update session_v2 set project_id='p2' where id='orch1'")
        add_assistant(con, "orch1", "2026-12-31T10:20:00Z")
        add_brief(con, "child1", "orch1", "2026-12-31T10:20:00Z", "Task T9 (#9): " + "y" * 2000)
        w = sample.window_metrics(con, "Z:/none.log", set(), ts("2026-12-31T10:15:11Z"), ts(NOW),
                                  project="F:/proj")
        self.assertEqual(w["orchestrator"]["requests"], 1)
        self.assertEqual(w["briefs"]["count"], 1)
        self.assertEqual(w["briefs"]["over_guideline_count"], 1)


class TestRateNormalization(unittest.TestCase):
    def test_compute_rates_normalizes_counts(self):
        w = make_window_dict(requests=200, compactions=4, briefs=10, over=3, duration_s=7200,
                             hy4_default=5)
        r = sample.compute_rates(w)
        self.assertEqual(r["compactions_per_100_requests"], 2.0)
        self.assertEqual(r["compactions_per_hour"], 2.0)
        self.assertEqual(r["orchestrator_requests_per_hour"], 100.0)
        self.assertEqual(r["brief_over_guideline_rate_pct"], 30.0)
        self.assertEqual(r["duration_hours"], 2.0)

    def test_compute_rates_empty_window_none_safe(self):
        w = make_window_dict(requests=0, compactions=0, briefs=0, over=0, duration_s=600)
        r = sample.compute_rates(w)
        self.assertIsNone(r["compactions_per_100_requests"])
        self.assertEqual(r["compactions_per_hour"], 0.0)
        self.assertEqual(r["brief_over_guideline_rate_pct"], 0.0)

    def test_compute_rates_derives_duration_from_timestamps(self):
        w = {"window": {"from_utc": "2026-12-31T09:15:11Z", "to_utc": "2026-12-31T10:15:11Z"},
             "orchestrator": {"requests": 10, "compaction_events": 1},
             "briefs": {"count": 2, "over_guideline_count": 1},
             "hy4_flash_model": {"total": 0, "default_variant_requests": 0}}
        r = sample.compute_rates(w)
        self.assertEqual(r["duration_hours"], 1.0)
        self.assertEqual(r["compactions_per_100_requests"], 10.0)

    def test_short_post_window_regression_detected_by_rate(self):
        # Realistic PRE: 11358 reqs / 117 compactions over 7d (1.03 per 100 reqs).
        # Short POST: 12 reqs with 3 compactions => 25 per 100 reqs.
        # Raw-count rule (post > pre*1.5+2 => >177) could never trip; rate rule does.
        pre = make_window_dict(requests=11358, compactions=117, briefs=940, over=661,
                               duration_s=7 * 86400, hy4_default=15676)
        post = make_window_dict(requests=12, compactions=3, briefs=1, over=0,
                                duration_s=708, hy4_default=12)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "FAIL_ROLLBACK_RECOMMENDED")
        self.assertTrue(ev["rollback_recommended"])
        self.assertGreater(ev["post_rates"]["compactions_per_100_requests"],
                           ev["thresholds"]["compaction_rate_per_100_requests"])

    def test_compaction_rate_below_threshold_passes(self):
        pre = make_window_dict(requests=11358, compactions=117, briefs=940, over=661,
                               duration_s=7 * 86400, hy4_default=15676)
        post = make_window_dict(requests=20, compactions=0, briefs=4, over=0,
                                duration_s=708, hy4_default=12)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "PASS_NO_REGRESSION")
        self.assertFalse(ev["rollback_recommended"])

    def test_single_compaction_does_not_trip_absolute_minimum(self):
        pre = make_window_dict(requests=1000, compactions=0, briefs=10, over=5, duration_s=3600)
        post = make_window_dict(requests=10, compactions=1, briefs=1, over=0, duration_s=600,
                                hy4_default=10)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "PASS_NO_REGRESSION")
        self.assertLess(1, sample.MIN_POST_COMPACTIONS_FOR_TRIP)

    def test_zero_post_orchestrator_requests_skips_compaction_rate(self):
        pre = make_window_dict(requests=1000, compactions=10, briefs=10, over=5, duration_s=3600)
        post = make_window_dict(requests=0, compactions=0, briefs=0, over=0, duration_s=600,
                                hy4_default=10)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "PASS_NO_REGRESSION")
        self.assertIsNone(ev["thresholds"]["compaction_rate_per_100_requests"])

    def test_brief_over_rate_regression_trips_even_at_high_pre_rate(self):
        # PRE 70.3% over-guideline; threshold is 87.9% (cap 95), so 100% POST trips.
        pre = make_window_dict(requests=1000, compactions=0, briefs=940, over=661, duration_s=86400)
        post = make_window_dict(requests=10, compactions=0, briefs=6, over=6, duration_s=600,
                                hy4_default=10)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "FAIL_ROLLBACK_RECOMMENDED")
        self.assertLessEqual(ev["thresholds"]["brief_over_guideline_rate_pct"], 100.0)
        self.assertGreater(ev["post_rates"]["brief_over_guideline_rate_pct"],
                           ev["thresholds"]["brief_over_guideline_rate_pct"])
        any("brief over-guideline rate" in r for r in ev["reasons"])

    def test_brief_rate_not_evaluated_under_min_post_briefs(self):
        pre = make_window_dict(requests=1000, compactions=0, briefs=100, over=10, duration_s=86400)
        post = make_window_dict(requests=10, compactions=0, briefs=4, over=4, duration_s=600,
                                hy4_default=10)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "PASS_NO_REGRESSION")
        self.assertIsNone(ev["thresholds"]["brief_over_guideline_rate_pct"])


class TestFloorAndVerdictSemantics(unittest.TestCase):
    def test_inconclusive_below_default_variant_floor(self):
        pre = make_window_dict(hy4_default=15000)
        post = make_window_dict(hy4_default=9)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "INCONCLUSIVE_NO_POST_CHANGE_SAMPLE")
        self.assertFalse(ev["rollback_recommended"])
        self.assertFalse(ev["post_change_sample_present"])

    def test_none_only_post_requests_do_not_satisfy_floor(self):
        # 25 explicit #none post requests, 0 default-variant => still INCONCLUSIVE.
        pre = make_window_dict(hy4_default=15000)
        post = make_window_dict(hy4_default=0, hy4_total=25)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "INCONCLUSIVE_NO_POST_CHANGE_SAMPLE")
        self.assertFalse(ev["rollback_recommended"])
        self.assertEqual(ev["post_hy4_total"], 25)
        self.assertEqual(ev["default_variant_post_requests"], 0)

    def test_current_evidence_shape_remains_inconclusive_no_rollback(self):
        # Mirrors the recorded T390 snapshot: PRE 7d with 117 compactions / 661 over
        # briefs, POST 11.8 min with 0 hy4 requests and 20 orchestrator requests.
        pre = make_window_dict(requests=11358, compactions=117, briefs=940, over=661,
                               duration_s=7 * 86400, hy4_default=15676, hy4_total=25079)
        post = make_window_dict(requests=20, compactions=0, briefs=4, over=0,
                                duration_s=708, hy4_default=0, hy4_total=0)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "INCONCLUSIVE_NO_POST_CHANGE_SAMPLE")
        self.assertFalse(ev["rollback_recommended"])
        # rates are still reported even when inconclusive
        self.assertEqual(ev["pre_rates"]["compactions_per_100_requests"], 1.03)
        self.assertEqual(ev["pre_rates"]["brief_over_guideline_rate_pct"], 70.3)

    def test_floor_met_without_regression_passes(self):
        pre = make_window_dict(requests=11358, compactions=117, briefs=940, over=661,
                               duration_s=7 * 86400, hy4_default=15676)
        post = make_window_dict(requests=20, compactions=1, briefs=4, over=1,
                                duration_s=708, hy4_default=10)
        ev = sample.evaluate_verdict(pre, post)
        self.assertEqual(ev["verdict"], "PASS_NO_REGRESSION")
        self.assertTrue(ev["post_change_sample_present"])


class TestFixedNowEndToEnd(unittest.TestCase):
    def _run(self, build_post):
        tmp = tempfile.mkdtemp(prefix="t390-test-")
        db_path = os.path.join(tmp, "opencode.db")
        out_dir = os.path.join(tmp, "out")
        log_path = os.path.join(tmp, "opencode.log")
        cfg_path = os.path.join(tmp, "opencode.json")
        with open(log_path, "w", encoding="utf-8", newline="\n") as f:
            f.write(LOG_TEXT)
        with open(cfg_path, "w", encoding="utf-8") as f:
            json.dump(CFG_DOC, f)
        con = sqlite3.connect(db_path)
        con.executescript(SCHEMA)
        con.execute("insert into project (id, worktree) values ('p1', 'F:/proj')")
        # PRE: orchestrator traffic + compactions + over-guideline briefs
        add_session(con, "orch1")
        for i in range(5):
            add_assistant(con, "orch1", "2026-12-27T00:00:0%dZ" % i)
        add_compaction(con, "orch1", "2026-12-27T00:01:00Z")
        for i in range(3):
            add_brief(con, "cpre%d" % i, "orch1", "2026-12-27T00:02:0%dZ" % i,
                      "Task T%d (#%d): " % (100 + i, 200 + i) + "z" * 2000)
        build_post(con)
        con.commit()
        con.close()
        argv = ["sample.py", "--db", db_path, "--log", log_path, "--config", cfg_path,
                "--project", "F:/proj", "--orchestrator-session", "orch1",
                "--now", NOW, "--out", out_dir]
        buf = io.StringIO()
        with mock.patch.object(sys, "argv", argv), redirect_stdout(buf):
            rc = sample.main()
        with open(os.path.join(out_dir, "sample-report.json"), encoding="utf-8") as f:
            report = json.load(f)
        return rc, report, buf.getvalue()

    def test_e2e_fixed_now_no_post_default_sample_is_inconclusive(self):
        def post(con):
            # orchestrator post traffic on a non-affected model only, and 12 #none
            # hy4-flash requests that must NOT satisfy the default-variant floor.
            add_assistant(con, "orch1", "2026-12-31T10:20:00Z", provider="opencode",
                          model="hy4-flash-free", variant="none")
            add_session(con, "worker1", agent="implementer")
            for i in range(12):
                add_assistant(con, "worker1", "2026-12-31T10:20:%02dZ" % i,
                              variant="none", output=300, reasoning=0)
        rc, report, out = self._run(post)
        self.assertEqual(rc, 3)
        self.assertEqual(report["verdict"], "INCONCLUSIVE_NO_POST_CHANGE_SAMPLE")
        self.assertFalse(report["rollback_recommended"])
        self.assertEqual(report["post_window"]["hy4_flash_model"]["total"], 12)
        self.assertEqual(report["post_window"]["hy4_flash_model"]["default_variant_requests"], 0)
        self.assertEqual(report["min_post_hy4_default_requests_floor"], 10)
        self.assertFalse(report["post_change_sample_present"])
        self.assertIn("pre_rates", report)
        self.assertIn("rollback_thresholds", report)
        self.assertIn("VERDICT: INCONCLUSIVE_NO_POST_CHANGE_SAMPLE", out)

    def test_e2e_fixed_now_default_variant_floor_met_passes(self):
        def post(con):
            add_assistant(con, "orch1", "2026-12-31T10:20:00Z", provider="opencode",
                          model="hy4-flash-free", variant="none")
            add_session(con, "worker1", agent="implementer")
            for i in range(12):
                add_assistant(con, "worker1", "2026-12-31T10:20:%02dZ" % i,
                              provider="opencode-go", model="hy4-flash", variant="default",
                              output=300, reasoning=0)
        rc, report, out = self._run(post)
        self.assertEqual(rc, 0)
        self.assertEqual(report["verdict"], "PASS_NO_REGRESSION")
        self.assertFalse(report["rollback_recommended"])
        self.assertEqual(report["post_window"]["hy4_flash_model"]["default_variant_requests"], 12)
        self.assertTrue(report["post_change_sample_present"])
        self.assertIn("rate normalization", out)

    def test_e2e_fixed_now_rate_threshold_trips_on_compaction_burst(self):
        def post(con):
            add_session(con, "worker1", agent="implementer")
            for i in range(12):
                add_assistant(con, "worker1", "2026-12-31T10:20:%02dZ" % i,
                              provider="opencode-go", model="hy4-flash", variant="default",
                              output=300, reasoning=0)
            # 10 orchestrator requests in POST with 3 compactions => 30/100 req vs
            # PRE 1/5 = 20/100 req => threshold 20*1.5+1 = 31 => would NOT trip.
            # Use 2 orchestrator requests + 3 compactions => 150/100 req => trips.
            add_assistant(con, "orch1", "2026-12-31T10:21:00Z")
            add_assistant(con, "orch1", "2026-12-31T10:21:10Z")
            add_compaction(con, "orch1", "2026-12-31T10:21:20Z")
            add_compaction(con, "orch1", "2026-12-31T10:21:30Z")
            add_compaction(con, "orch1", "2026-12-31T10:21:40Z")
        rc, report, out = self._run(post)
        self.assertEqual(report["post_rates"]["compactions_per_100_requests"], 150.0)
        self.assertEqual(report["pre_rates"]["compactions_per_100_requests"], 20.0)
        self.assertEqual(report["rollback_thresholds"]["compaction_rate_per_100_requests"], 31.0)
        self.assertEqual(rc, 1)
        self.assertEqual(report["verdict"], "FAIL_ROLLBACK_RECOMMENDED")
        self.assertTrue(report["rollback_recommended"])
        self.assertIn("compaction rate increased", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
