#!/usr/bin/env python3
"""Offline evidence gate for FEX comparisons. Never authorizes execution or promotion."""
import argparse
import hashlib
import importlib.util
import json
import pathlib
import re
import statistics
from frame_audit import summarize

spec = importlib.util.spec_from_file_location("session", pathlib.Path(__file__).with_name("audit-mobile-session.py"))
session = importlib.util.module_from_spec(spec)
spec.loader.exec_module(session)
VARIANTS = ("baseline", "protect", "guard", "both")
HASH = re.compile(r"[0-9a-f]{64}")
CONTEXT = ("device_model", "ios_version", "game_build", "scene", "resolution",
           "graphics_profile", "power_mode", "initial_thermal")
CHECKS = ("signed_install", "chinese_steam", "playable", "input", "audio", "save",
          "x64_smoke", "x86_protection", "x64_protection")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def audit(manifest, directory):
    errors = []
    runs = manifest.get("runs", [])
    context = manifest.get("context", {})
    if not all(isinstance(context.get(k), str) and context[k].strip() for k in CONTEXT):
        errors.append("missing matched context")
    if not re.fullmatch(r"[0-9a-f]{40}", str(manifest.get("source_sha", ""))):
        errors.append("missing source identity")
    game = manifest.get("game_exe", "")
    if not isinstance(game, str) or not re.fullmatch(r"[^/\\]+\.exe", game, re.I):
        errors.append("missing executable basename")
        game = None
    identities = manifest.get("identities", {})
    for variant in VARIANTS:
        identity = identities.get(variant, {})
        if not all(HASH.fullmatch(str(identity.get(k, ""))) for k in
                   ("ipa", "xtajit64", "xtajit")):
            errors.append(variant + ": missing package identity")
    counts = {v: {"cold": 0, "warm": 0} for v in VARIANTS}
    rates = {v: {"cold": [], "warm": []} for v in VARIANTS}
    seen = set()
    for index, run in enumerate(runs):
        prefix = "run " + str(index + 1)
        v, phase = run.get("variant"), run.get("phase")
        if v not in VARIANTS or phase not in ("cold", "warm"):
            errors.append(prefix + ": invalid variant/phase")
            continue
        if run.get("context") != context or run.get("identity") != identities.get(v):
            errors.append(prefix + ": context/identity mismatch")
            continue
        if not all(run.get(k) is True for k in CHECKS):
            errors.append(prefix + ": physical checks missing or failed")
            continue
        if run.get("crash") is not False or run.get("hang") is not False:
            errors.append(prefix + ": crash/hang unknown or present")
            continue
        name = run.get("log", "")
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9_-]+\.log", name):
            errors.append(prefix + ": invalid log name")
            continue
        path = directory / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 32 * 1024 * 1024:
            errors.append(prefix + ": missing or unsafe log")
            continue
        sha = digest(path)
        if sha in seen or sha != run.get("log_sha256"):
            errors.append(prefix + ": duplicate or mismatched log")
            continue
        seen.add(sha)
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        s, f = session.analyze(lines, game), summarize(lines)
        if (s["assessment"] != "game_spawn_only" or s["guard_page_failures"] or
                s["host_pc_leak_reports"] or s["peak_footprint_mb"] is None or
                f["observed_seconds"] < 1800 or not f["single_pacing_mode"] or
                f["peak_thermal_state"] not in ("nominal", "fair") or
                f["invalid_samples"] or f["gap_count"] or f["zero_frame_windows"]):
            errors.append(prefix + ": insufficient or adverse runtime evidence")
            continue
        counts[v][phase] += 1
        rates[v][phase].append(f["shown_fps"])
    for v in VARIANTS:
        for phase in ("cold", "warm"):
            if counts[v][phase] < 3:
                errors.append(v + "/" + phase + ": fewer than three valid runs")
    return {"status": "BLOCKED_PHYSICAL_DEVICE" if not runs else
            ("INCOMPLETE_EVIDENCE" if errors else "REVIEW_REQUIRED"),
            "counts": counts, "errors": errors,
            "median_window_fps": {v: {p: statistics.median(a) if a else None
                                      for p, a in phases.items()} for v, phases in rates.items()},
            "performance_verified": False, "promotion_authorized": False,
            "note": "Caller-supplied evidence; window FPS is not per-frame p95. Manual provenance review required."}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=pathlib.Path)
    args = parser.parse_args()
    data = json.loads(args.manifest.read_text())
    result = audit(data, args.manifest.parent)
    print(json.dumps(result, indent=2))
    return 0 if result["status"] == "REVIEW_REQUIRED" else 1


if __name__ == "__main__":
    raise SystemExit(main())
