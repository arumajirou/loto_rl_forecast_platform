"""CPU-only, full-feedback contextual reward policy for next-draw research."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import os
from collections import Counter, defaultdict
from datetime import date, datetime
from itertools import pairwise
from pathlib import Path
from typing import Any

SPECS = {
    "mini": (5, 31),
    "loto6": (6, 43),
    "loto7": (7, 37),
    "bingo5": (8, 40),
    "numbers3": (3, 9),
    "numbers4": (4, 9),
}
METHODS = ("contextual_reward", "empirical_hit", "midpoint", "persistence")
Draw = tuple[int, date, tuple[int, ...]]


def bounds(game: str, pos: int) -> tuple[int, int]:
    count, high = SPECS[game]
    if game.startswith("numbers"):
        return 0, 9
    if game == "bingo5":
        return 5 * pos + 1, 5 * pos + 5
    return pos + 1, high - count + pos + 1


def load(path: Path, game: str) -> list[Draw]:
    count, _ = SPECS[game]
    prefix = "d" if game.startswith("numbers") else "n"
    columns = [f"{prefix}{i + 1}" for i in range(count)]
    rows: list[Draw] = []
    with path.open(encoding="utf-8-sig", newline="") as stream:
        reader = csv.DictReader(stream)
        if not {"draw_no", "draw_date", *columns}.issubset(reader.fieldnames or []):
            raise ValueError("INVALID_SCHEMA")
        for row in reader:
            if row.get("game", game) != game:
                raise ValueError("WRONG_GAME")
            number = int(row["draw_no"])
            when = datetime.fromisoformat(row["draw_date"]).date()
            values = tuple(int(row[c]) for c in columns)
            if number < 1 or when > date.today():
                raise ValueError("INVALID_DRAW")
            for i, value in enumerate(values):
                lo, hi = bounds(game, i)
                if not lo <= value <= hi:
                    raise ValueError("OUT_OF_RANGE")
            if game in ("mini", "loto6", "loto7") and any(
                a >= b for a, b in pairwise(values)
            ):
                raise ValueError("UNORDERED_DRAW")
            rows.append((number, when, values))
    rows.sort()
    if any(b[0] != a[0] + 1 or b[1] <= a[1] for a, b in pairwise(rows)):
        raise ValueError("DRAW_GAP_DUPLICATE_OR_DATE_ORDER")
    return rows


def fingerprint(rows: list[Draw]) -> str:
    payload = [(n, d.isoformat(), v) for n, d, v in rows]
    return hashlib.sha256(
        json.dumps(payload, separators=(",", ":")).encode()
    ).hexdigest()


def discover(root: Path) -> dict[str, list[Path]]:
    found: dict[str, list[Path]] = {g: [] for g in SPECS}
    for directory, dirs, names in os.walk(root):
        depth = len(Path(directory).relative_to(root).parts)
        dirs[:] = sorted(
            d
            for d in dirs
            if not d.startswith(".")
            and d
            not in {
                "venv",
                "audit",
                "models",
                "node_modules",
                "docs",
                "features",
                "__pycache__",
            }
            and depth < 6
        )
        for game in SPECS:
            for name in sorted(set(names) & {f"{game}.csv", f"canonical_{game}.csv"}):
                path = Path(directory) / name
                if not path.is_symlink() and path.stat().st_size <= 64 * 1024 * 1024:
                    found[game].append(path)
    return found


def choose(paths: list[Path], game: str) -> list[Draw]:
    valid: dict[str, list[Draw]] = {}
    for path in paths:
        try:
            rows = load(path, game)
        except (ValueError, TypeError, OSError, csv.Error):
            continue
        valid[fingerprint(rows)] = rows
    if len(valid) != 1:
        raise ValueError("AMBIGUOUS_INPUT" if valid else "MISSING_VALID_INPUT")
    return next(iter(valid.values()))


class Policy:
    """Full feedback: every possible integer action has a known past reward."""

    def __init__(self, history: list[int], lo: int, hi: int) -> None:
        self.lo, self.hi = lo, hi
        self.global_counts = Counter(history)
        self.context: dict[int, Counter[int]] = defaultdict(Counter)
        for previous, actual in pairwise(history):
            self.context[self.bucket(previous)][actual] += 1
        self.mid = (lo + hi) / 2
        self.total = len(history)

    def bucket(self, value: int) -> int:
        return (value - self.lo) // 3

    @staticmethod
    def hits(counts: Counter[int], action: int) -> int:
        return sum(counts[a] for a in range(action - 1, action + 2))

    def predict(self, previous: int, method: str) -> int:
        if method == "persistence":
            return previous
        if method == "midpoint":
            return (self.lo + self.hi) // 2
        local = self.context.get(self.bucket(previous), Counter())
        return max(
            range(self.lo, self.hi + 1),
            key=lambda a: (
                self.hits(local, a) + 20 * self.hits(self.global_counts, a) / self.total
                if method == "contextual_reward"
                else self.hits(self.global_counts, a),
                -abs(a - self.mid),
                -a,
            ),
        )


def metrics(errors: list[int]) -> dict[str, float]:
    mse = sum(e * e for e in errors) / len(errors)
    return {
        "hit_at_1": sum(abs(e) <= 1 for e in errors) / len(errors),
        "mae": sum(abs(e) for e in errors) / len(errors),
        "mse": mse,
        "rmse": math.sqrt(mse),
    }


def evaluate(rows: list[Draw], game: str, holdout: int = 50) -> dict[str, Any]:
    if holdout < 1 or len(rows) < holdout + 50:
        raise ValueError("INSUFFICIENT_HISTORY")
    train, test = rows[:-holdout], rows[-holdout:]
    count, _ = SPECS[game]
    predictions: dict[str, list[int]] = {m: [] for m in METHODS}
    scores: dict[str, Any] = {}
    for method in METHODS:
        per_position = []
        by_draw: list[list[int]] = [[] for _ in test]
        for pos in range(count):
            lo, hi = bounds(game, pos)
            history = [r[2][pos] for r in train]
            policy = Policy(history, lo, hi)
            previous = history[-1]
            errors = []
            for i, row in enumerate(test):
                actual = row[2][pos]
                error = policy.predict(previous, method) - actual
                errors.append(error)
                by_draw[i].append(error)
                previous = actual
            per_position.append(metrics(errors))
            full = [r[2][pos] for r in rows]
            predictions[method].append(Policy(full, lo, hi).predict(full[-1], method))
        scores[method] = {
            **metrics([e for draw in by_draw for e in draw]),
            "all_positions_hit": sum(all(abs(e) <= 1 for e in draw) for draw in by_draw)
            / holdout,
            "positions": per_position,
        }
    next_values = predictions["contextual_reward"]
    legal_ticket = game not in ("mini", "loto6", "loto7") or all(
        a < b for a, b in pairwise(next_values)
    )
    result = {
        "game": game,
        "rows": len(rows),
        "train_rows": len(train),
        "holdout_rows": holdout,
        "as_of_draw": rows[-1][0],
        "as_of_date": rows[-1][1].isoformat(),
        "next_draw_no": rows[-1][0] + 1,
        "data_sha256": fingerprint(rows),
        "predictions": predictions,
        "metrics": scores,
        "primary_legal_ticket": legal_ticket,
    }
    result["prediction_sha256"] = hashlib.sha256(
        json.dumps(
            {
                "game": game,
                "as_of_draw": result["as_of_draw"],
                "data_sha256": result["data_sha256"],
                "predictions": predictions,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode()
    ).hexdigest()
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-root", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--holdout", type=int, default=50)
    args = parser.parse_args()
    if not args.data_root.is_dir() or args.holdout < 1:
        parser.error("invalid data root or holdout")
    args.out.mkdir(parents=True, exist_ok=True)
    candidates = discover(args.data_root)
    results: dict[str, Any] = {}
    for game in SPECS:
        try:
            result = evaluate(choose(candidates[game], game), game, args.holdout)
            results[game] = {"status": "PREDICTED", **result}
            print(
                game,
                result["next_draw_no"],
                result["predictions"]["contextual_reward"],
                flush=True,
            )
        except ValueError as exc:
            results[game] = {"status": "BLOCKED", "reason": str(exc)}
            print(game, "BLOCKED", str(exc), flush=True)
            for path in candidates[game]:
                print("INPUT_CANDIDATE", path, flush=True)
    report = {
        "method": "full_feedback_contextual_reward_v1",
        "games": results,
        "warning": "Research position predictions, not guaranteed winnings or validated betting tickets.",
    }
    with (args.out / "predictions.json").open("x", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2, allow_nan=False)
    with (args.out / "predictions.csv").open(
        "x", encoding="utf-8", newline=""
    ) as stream:
        writer = csv.writer(stream)
        writer.writerow(("game", "next_draw_no", "position", *METHODS))
        for game, result in results.items():
            if result["status"] == "PREDICTED":
                for pos in range(SPECS[game][0]):
                    writer.writerow(
                        (
                            game,
                            result["next_draw_no"],
                            pos + 1,
                            *(result["predictions"][m][pos] for m in METHODS),
                        )
                    )
    return 0 if all(r["status"] == "PREDICTED" for r in results.values()) else 2


if __name__ == "__main__":
    raise SystemExit(main())
