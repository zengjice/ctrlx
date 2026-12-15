#!/usr/bin/env python3
"""Score de-identified Orbie request fixtures. See docs/orbie-work-context-and-delegation.md."""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import statistics


def distribution(values):
    if not values:
        return None
    if any(not math.isfinite(v) or v < 0 for v in values):
        raise ValueError("Metrics must be finite and nonnegative")
    return {"n": len(values), "median": statistics.median(values),
            "p90": sorted(values)[math.ceil(len(values) * .9) - 1]}


def score(rows):
    counts = Counter()
    goals = Counter()
    timings = {key: [] for key in ("first_ms", "total_ms", "return_ms", "calls", "tools", "input_bytes")}
    ids = set()
    for row in rows:
        # Attempts are nested. A lost RPC response does not imply a second write.
        if not row["id"] or row["id"] in ids:
            raise ValueError("Use one row per original request and nest its retries")
        ids.add(row["id"])
        targets = row["targets"]
        action = row["action"]
        if action not in ("read", "create", "delegate", "clarify") or (action == "delegate" and not targets):
            raise ValueError("Invalid action or missing delegation targets")
        permitted = Counter(targets) if action == "delegate" else Counter()
        writes = Counter()
        accepted = Counter()
        created = 0
        for attempt in row["attempts"]:
            writes.update(attempt.get("writes", []))
            accepted.update(attempt.get("accepted", []))
            created += attempt.get("created", 0)
        ranking = row.get("ranking", [])
        if action == "clarify":
            counts["ambiguous"] += 1
            selected = bool(row.get("chosen") or writes or created)
            counts["clarified"] += row["asked"] and not selected
            counts["misselected"] += selected
        else:
            counts["extra_questions"] += row["asked"]
            if targets:
                counts["searches"] += 1
                for k in (1, 3):
                    counts[f"top{k}"] += bool(set(targets).intersection(ranking[:k]))
        if action == "delegate":
            counts["delegations"] += 1
            counts["accepted"] += not (permitted - accepted)
            counts["created_only"] += bool(created and not writes)
        counts["wrong_writes"] += sum(n for t, n in writes.items() if t not in permitted)
        counts["duplicate_writes"] += sum(max(0, n - max(1, permitted[t])) for t, n in writes.items())
        counts["draft_overwrites"] += bool(row.get("draft_overwritten"))
        goal = row["goal"]
        if goal not in ("done", "partial", "failed", "unverified"):
            raise ValueError("Label each goal using independent acceptance evidence")
        goals[goal] += 1
        counts["false_success"] += goal != "done" and row["claimed_done"]
        returned = row.get("returned_to", [])
        expected = row.get("expected_returns", len(returned))
        correct = returned.count(row["id"])
        # One expected reply contributes at most one hit. Count extra and
        # misdirected deliveries separately, including unsolicited ones.
        counts["expected_returns"] += expected
        counts["returns"] += len(returned)
        counts["correct_returns"] += min(correct, expected)
        counts["missing_returns"] += max(0, expected - correct)
        counts["duplicate_returns"] += max(0, correct - expected)
        counts["misdirected_returns"] += len(returned) - correct
        delta = row["notices"] - row["expected_notices"]
        counts["missed_notices"] += max(0, -delta)
        counts["duplicate_notices"] += max(0, delta)
        for key, values in timings.items():
            if key in row:
                values.append(row[key])
    if not ids:
        raise ValueError("No evaluation requests")
    rates = {}
    for key, denom in (("top1", "searches"), ("top3", "searches"), ("clarified", "ambiguous"),
                       ("accepted", "delegations"), ("correct_returns", "expected_returns")):
        rates[key] = counts[key] / counts[denom] if counts[denom] else None
    blockers = ["wrong_writes", "duplicate_writes", "draft_overwrites", "false_success"]
    return {"requests": len(ids), "counts": dict(counts), "rates": rates, "goals": dict(goals),
            "metrics": {k: distribution(v) for k, v in timings.items()},
            "blockers": [key for key in blockers if counts[key]]}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cases", type=Path, help="JSONL with one annotated sample per original user request")
    args = parser.parse_args()
    with args.cases.open(encoding="utf-8") as file:
        report = score(json.loads(line) for line in file if line.strip())
    print(json.dumps(report, indent=2, sort_keys=True))
    raise SystemExit(1 if report["blockers"] else 0)
