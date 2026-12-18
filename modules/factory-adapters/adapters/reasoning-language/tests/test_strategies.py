"""Tests for strategies.py (EXP-003).

pytest-style test functions, but written without importing pytest so the same
file runs under `python -m pytest` AND the plain-python runner
(`python tests/run-tests.py`) when pytest is absent.
"""
from __future__ import annotations

import json
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent  # tools/reasoning-language/
sys.path.insert(0, str(ROOT))

import strategies  # noqa: E402


def _run_cli(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, str(ROOT / "strategies.py"), *args],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=60,
    )


def test_valid_strategies_render_nonempty():
    assert set(strategies.STRATEGIES.keys()) == {"english", "chinese", "adaptive"}
    for name in strategies.STRATEGIES:
        frag = strategies.render(name)
        assert isinstance(frag, str) and frag.strip(), name


def test_unknown_strategy_render_raises():
    for bad in ("klingon", "", "English", None):
        try:
            strategies.render(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"render({bad!r}) did not raise ValueError")


def test_unknown_strategy_cli_rejected():
    proc = _run_cli("render", "--strategy", "klingon")
    assert proc.returncode != 0
    # argparse rejects unknown choices; also exercise the library path via
    # a valid-choice CLI run to make sure render works end-to-end:
    ok = _run_cli("render", "--strategy", "adaptive")
    assert ok.returncode == 0
    assert ok.stdout.strip() == strategies.render("adaptive").strip()


def test_nonenglish_fragments_mandate_english_final_response():
    for name in ("chinese", "adaptive"):
        frag = " ".join(strategies.render(name).split())
        assert "final response to the user must" in frag, name
        assert "English" in frag, name


def test_chinese_fragment_content():
    frag = " ".join(strategies.render("chinese").split())
    assert "简体中文" in frag
    # code preservation (case-insensitive: strong-explicit wording capitalises
    # the list at sentence start; the property is the list's presence)
    low = frag.lower()
    assert "never" in low and "translate code" in low
    assert "code, identifiers, file paths" in low
    # strong-explicit treatment: mandates the entire reasoning process in Chinese
    assert "entire" in low and "reasoning" in low


def test_adaptive_fragment_content():
    frag = " ".join(strategies.render("adaptive").split())
    assert "mixture" in frag
    assert "Do not force a language switch" in frag


def test_english_render_is_explicit_english_instruction():
    frag = strategies.render("english")
    assert "entirely in English" in frag
    assert "Reason" in frag


def test_cli_render_chinese_utf8():
    # regression: Windows cp1252 consoles must not crash on 简体中文 output
    proc = _run_cli("render", "--strategy", "chinese")
    assert proc.returncode == 0, proc.stderr
    assert "简体中文" in proc.stdout


def test_validate_accepts_example():
    errors = strategies.validate_config(str(ROOT / "config.example.json"))
    assert errors == [], errors


def test_validate_rejects_bad_strategy_values():
    with tempfile.TemporaryDirectory() as td:
        bad_agent = pathlib.Path(td) / "bad-agent.json"
        bad_agent.write_text(json.dumps(
            {"default": "english", "agents": {"plan": "klingon"}}), encoding="utf-8")
        assert strategies.validate_config(str(bad_agent))

        bad_default = pathlib.Path(td) / "bad-default.json"
        bad_default.write_text(json.dumps({"default": "russian"}), encoding="utf-8")
        assert strategies.validate_config(str(bad_default))

        missing_default = pathlib.Path(td) / "missing.json"
        missing_default.write_text(json.dumps({"agents": {}}), encoding="utf-8")
        assert strategies.validate_config(str(missing_default))

        not_json = pathlib.Path(td) / "broken.json"
        not_json.write_text("{not json", encoding="utf-8")
        assert strategies.validate_config(str(not_json))


def test_validate_cli_exit_codes():
    ok = _run_cli("validate", "--config", str(ROOT / "config.example.json"))
    assert ok.returncode == 0, ok.stderr
    with tempfile.TemporaryDirectory() as td:
        bad = pathlib.Path(td) / "bad.json"
        bad.write_text(json.dumps({"default": "nope"}), encoding="utf-8")
        proc = _run_cli("validate", "--config", str(bad))
        assert proc.returncode != 0
        assert "ERROR" in proc.stderr


def test_config_schema_matches_module():
    schema = json.loads((ROOT / "config.schema.json").read_text(encoding="utf-8"))
    assert schema["$schema"] == "http://json-schema.org/draft-07/schema#"
    enum = schema["properties"]["default"]["enum"]
    assert sorted(enum) == sorted(strategies.STRATEGIES.keys())
    assert sorted(
        schema["properties"]["agents"]["additionalProperties"]["enum"]
    ) == sorted(strategies.STRATEGIES.keys())