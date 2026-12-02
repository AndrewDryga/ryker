#!/usr/bin/env python3
"""Summarize recorded model-world evaluations by label and time."""

import argparse
import json
import os
from pathlib import Path
import sys


def summarize(path):
    with path.open(encoding="utf-8") as report:
        document = json.load(report)
    summary = document.get("summary") or {}
    candidate = summary.get("candidate")
    if not isinstance(candidate, dict):
        return None

    passed = candidate.get("passed") or 0
    total = candidate.get("total") or 0
    if type(passed) is not int or type(total) is not int:
        raise ValueError("invalid candidate counts")

    judged = []
    for observation in document.get("results") or []:
        if observation.get("lane") == "candidate":
            quality = observation.get("quality") or {}
            decision = quality.get("decision") or {}
            verdict = decision.get("overall_pass")
            if verdict is not None:
                judged.append(verdict is True)

    rate = passed / total * 100 if total > 0 else None
    judge = sum(judged) / len(judged) * 100 if judged else None
    paired = summary.get("paired")
    regressions = (paired.get("regressions") or 0) if isinstance(paired, dict) else None
    return passed, total, rate, judge, regressions


def percent(value):
    return "  n/a" if value is None else f"{value:5.1f}%"


def delta(current, previous):
    if current is None or previous is None:
        return ""
    change = current - previous
    return "     =" if abs(change) < 0.05 else f"{change:+6.1f}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "history", type=Path, nargs="?",
        default=os.getenv("EVAL_HISTORY") or Path.home() / ".local/state/ryker/eval-history",
        help="directory containing world reports (defaults to EVAL_HISTORY or ~/.local/state/ryker/eval-history)",
    )
    history = parser.parse_args().history
    if not history.is_dir():
        sys.exit(f"eval-trend: {history} does not exist; no model evaluation has recorded a result yet")
    reports = sorted(path for path in history.glob("*.json") if path.is_file() and not path.is_symlink())
    if not reports:
        sys.exit(f"eval-trend: {history} holds no results yet; run a model evaluation first")

    print(f"model-world evaluation trend — {history}\n")
    skipped = []
    runs = 0
    current = None
    for path in reports:
        label, separator, stamp = path.stem.rpartition("-")
        if not separator:
            label = stamp
        try:
            row = summarize(path)
            if row is None:
                skipped.append(path.stem)
                continue
        except (OSError, ValueError, TypeError, AttributeError):
            # A malformed world report still counts as a run and keeps its place.
            row = None

        if label != current:
            if current is not None:
                print()
            current = label
            print(current)
            last_rate = last_judge = None
        runs += 1
        if row is None:
            print(f"  {stamp}  UNREADABLE — this result could not be read as a report")
            continue

        passed, total, rate, judge, regressions = row
        paired = f"  regressions {regressions}" if regressions is not None else ""
        print(f"  {stamp}  {passed:4}/{total:<4}  {percent(rate)}  judge {percent(judge)}{paired}"
              f"   {delta(rate, last_rate)} {delta(judge, last_judge)}")
        if rate is not None:
            last_rate = rate
        if judge is not None:
            last_judge = judge

    if not runs:
        print("  no readable world reports")
    print(f'\n{runs} run(s). "judge n/a" means no candidate observation of that run was judged;')
    print("regressions are counted only for a paired run.")
    if skipped:
        print(f"{len(skipped)} file(s) are not world reports: {', '.join(skipped)}")


if __name__ == "__main__":
    main()
