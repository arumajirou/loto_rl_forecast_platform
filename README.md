# loto_rl_forecast_platform
Independent reinforcement-learning forecasting research. Initial candidate: public Hub metadata intake, resumable SQLite snapshots, conservative classification hints. No training or model loading is implemented. See docs/CHECKPOINT.md and GitHub issues #1–4.

Run from a private local data directory with an existing parent directory:

```sh
uv sync --locked
uv run --locked loto-rl --db /path/to/local/catalog.sqlite collect --snapshot first --max-pages 10 --budget 180
uv run --locked loto-rl --db /path/to/local/catalog.sqlite status --snapshot first
uv run --locked loto-rl --db /path/to/local/catalog.sqlite classify --snapshot first
```

Exit 75 means incomplete or deferred; resume the same snapshot. An observed traversal is not an immutable global model census. Metadata alone never certifies forecasting or runtime. Keep SQLite and exports outside Git.
