from datetime import date, timedelta

import pytest

from loto_rl.forecast import METHODS, SPECS, Policy, bounds, evaluate, load, metrics


def rows_for(game):
    count, _ = SPECS[game]
    return [
        (
            i + 1,
            date(2020, 1, 1) + timedelta(days=i),
            tuple(bounds(game, p)[0] + i % 3 for p in range(count)),
        )
        for i in range(110)
    ]


@pytest.mark.parametrize("game", SPECS)
def test_all_games(game):
    result = evaluate(rows_for(game), game)
    assert result["next_draw_no"] == 111
    assert result["train_rows"] == 60
    assert len(result["prediction_sha256"]) == 64
    for method in METHODS:
        assert len(result["predictions"][method]) == SPECS[game][0]
        for pos, value in enumerate(result["predictions"][method]):
            lo, hi = bounds(game, pos)
            assert lo <= value <= hi
        assert 0 <= result["metrics"][method]["hit_at_1"] <= 1
    assert result == evaluate(rows_for(game), game)


def test_reward_and_metrics():
    policy = Policy([0, 1, 2] * 30, 0, 9)
    assert policy.predict(0, "empirical_hit") == 1
    assert metrics([0, 1, -2])["hit_at_1"] == 2 / 3
    assert policy.predict(8, "persistence") == 8


def test_loader(tmp_path):
    path = tmp_path / "numbers3.csv"
    path.write_text(
        "draw_no,draw_date,d1,d2,d3\n2,2020-01-02,1,2,3\n1,2020-01-01,0,1,2\n"
    )
    assert load(path, "numbers3")[0][2] == (0, 1, 2)
    path.write_text("draw_no,draw_date,d1,d2,d3\n1,2020-01-01,0,1,10\n")
    with pytest.raises(ValueError, match="OUT_OF_RANGE"):
        load(path, "numbers3")


def test_short_history():
    with pytest.raises(ValueError, match="INSUFFICIENT_HISTORY"):
        evaluate(rows_for("loto7")[:90], "loto7")


def test_discovery_and_cli(tmp_path, monkeypatch):
    import csv
    import json
    import sys

    from loto_rl.forecast import main

    data = tmp_path / "data"
    data.mkdir()
    with (data / "numbers3.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(("draw_no", "draw_date", "d1", "d2", "d3"))
        writer.writerows((n, d.isoformat(), *v) for n, d, v in rows_for("numbers3"))
    out = tmp_path / "out"
    monkeypatch.setattr(
        sys, "argv", ["forecast", "--data-root", str(data), "--out", str(out)]
    )
    assert main() == 2
    result = json.loads((out / "predictions.json").read_text())["games"]
    assert result["numbers3"]["status"] == "PREDICTED"
    assert result["loto7"]["status"] == "BLOCKED"
    assert len((out / "predictions.csv").read_text().splitlines()) == 4
