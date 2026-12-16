#!/usr/bin/env bash
# Private-side preparation only. No Git history import, commit, push or publication.
set -Eeuo pipefail
umask 077
export LC_ALL=C GIT_TERMINAL_PROMPT=0 UV_LINK_MODE=copy
export CUDA_VISIBLE_DEVICES= OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1
unset PYTHONOPTIMIZE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
REPO=arumajirou/loto_rl_forecast_platform
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
SOURCE=3722bdbee354cbb343269a72bf78d138dac1479d
STATE="$HOME/.local/state/loto-rl-dev"
EXPECTED="${1:?verified preparation commit required}"
[[ "$EXPECTED" =~ ^[0-9a-f]{40}$ ]]
mkdir -p "$STATE"
OUT="$STATE/public-snapshot-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$OUT"
STEP=preflight
finish() { rc=$?; printf '%s\n' "$rc" > "$OUT/exitcode.txt"; printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"; }
trap finish EXIT
exec </dev/null
bounded() { setsid --wait timeout --kill-after=10s "$@"; }
api() { bounded 30s gh api "$1" --jq "$2"; }
exec 9>>"$STATE/bootstrap.lock"
flock -n -x 9
cd "$ROOT"
[[ "$(git branch --show-current)" == "$BRANCH" && "$(git rev-parse HEAD)" == "$EXPECTED" ]]
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
URL="$(git remote get-url origin)"
[[ "$URL" == "git@github.com:$REPO.git" || "$URL" == "https://github.com/$REPO.git" ]]
git merge-base --is-ancestor "$SOURCE" "$EXPECTED"
gate() {
    [[ "$(api user .login)" == arumajirou ]]
    [[ "$(api "repos/$REPO" .full_name)" == "$REPO" ]]
    [[ "$(api "repos/$REPO" .private)" == true ]]
    [[ "$(api "repos/$REPO/actions/permissions" .enabled)" == false ]]
    [[ "$(api "repos/$REPO/actions/runners" .total_count)" == 0 ]]
    [[ "$(api "repos/$REPO/branches/$BRANCH" .commit.sha)" == "$EXPECTED" ]]
}
gate
MAIN="$(api "repos/$REPO/branches/main" .commit.sha)"
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
STEP=extract
echo "STEP=$STEP"
mkdir "$OUT/snapshot" "$OUT/controls"
bounded 2m python3 - "$SOURCE" "$OUT" <<'PY'
import json
import re
import subprocess
import sys
from pathlib import Path

source, out = sys.argv[1], Path(sys.argv[2])
dest = out / "snapshot"
paths = [
    ".gitignore", ".python-version", "pyproject.toml", "uv.lock", "docs/RESEARCH_PLAN.md",
    "src/loto_rl/__init__.py", "src/loto_rl/__main__.py", "src/loto_rl/catalog.py",
    "src/loto_rl/classify.py", "src/loto_rl/forecast.py", "src/loto_rl/refresh.py",
    "tests/test_catalog.py", "tests/test_cli.py", "tests/test_expanded.py",
    "tests/test_forecast.py", "tests/test_refresh.py",
]

def git(*args):
    return subprocess.check_output(["git", *args])

original = {}
for path in paths:
    row = git("ls-tree", source, "--", path).decode().strip()
    meta, name = row.split("\t", 1)
    mode, kind, blob = meta.split()
    if name != path or mode not in ("100644", "100755") or kind != "blob":
        raise SystemExit("BLOCKED: nonregular source path")
    data = git("cat-file", "blob", blob)
    if b"\0" in data or len(data) > 8 * 1024 * 1024:
        raise SystemExit("BLOCKED: nontext or oversized blob")
    data.decode("utf-8", errors="strict")
    target = dest / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)
    original[path] = blob

files = {
    "README.md": """# Loto RL Forecast Platform

Research software for six lottery games and 33 univariate series. Includes public model metadata intake, strict CSV validation, a bounded data refresh client, a contextual reward policy and baseline forecasts. No deep RL training or pretrained model runtime is implemented. No predictive advantage is certified.

## Local verification

Requires Python 3.13 and uv. Run from this checkout:

```sh
bash scripts/check.sh
```

For research, use local directories outside the checkout:

```sh
uv run --locked loto-rl --db /path/to/local/catalog.sqlite collect --snapshot first --max-pages 10 --budget 180
uv run --locked python -m loto_rl.forecast --data-root /path/to/local/data --out /path/to/local/output
```

Keep raw datasets, SQLite, credentials, model weights and raw logs outside Git. The refresh source is not an official result certification. See docs/RESEARCH_PLAN.md for the evaluation design. Do not interpret research outputs as guaranteed lottery winnings.
""",
    "AGENTS.md": """# Development and publication safety
Use a feature branch. No direct main updates, merge, force push or CI activation without separate authorization. CPU <= 8, GPU exclusive 1, writer 1. Use fixed revisions, locked dependencies, chronological tests, independent review, exact-candidate secret and privacy scans and manifest hashes. Never commit personal email addresses, credentials, raw data, model weights, raw logs or private evidence. Use a verified repository-local noreply identity for commits and verify both author and committer. Keep local tests and outputs outside tracked files. No automated publication or push from the local checker.
""",
    "scripts/check.sh": """#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C UV_LINK_MODE=copy
export CUDA_VISIBLE_DEVICES= OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1
unset PYTHONOPTIMIZE
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
timeout --kill-after=10s 5m uv lock --check
timeout --kill-after=10s 12m uv sync --locked
timeout --kill-after=10s 5m uv run --locked --no-sync ruff check .
timeout --kill-after=10s 5m uv run --locked --no-sync ruff format --check .
timeout --kill-after=10s 5m uv run --locked --no-sync mypy src
timeout --kill-after=10s 10m uv run --locked --no-sync pytest -q --cov=loto_rl
""",
}
for path, content in files.items():
    target = dest / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")

# Compare against historical personal addresses without printing their values.
emails = {line.strip().casefold() for line in git("log", "--all", "--format=%ae%n%ce").decode().splitlines() if line.strip() and not line.endswith("@users.noreply.github.com") and line != "noreply@github.com"}
for path in sorted(dest.rglob("*")):
    if not path.is_file():
        continue
    text = path.read_text(encoding="utf-8")
    if any(email in text.casefold() for email in emails):
        raise SystemExit("BLOCKED: historical email in candidate")
    if re.search(r"/mnt/[a-z]/|/home/|loto_handoff_audit_batch|arumajirou/loto_rl_forecast_platform(?!_public)", text):
        raise SystemExit("BLOCKED: private path/reference in candidate")
    for match in re.finditer(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", text):
        if not match.group().lower().endswith(".invalid"):
            raise SystemExit("BLOCKED: email-like string in candidate")
(out / "source-blobs.json").write_text(json.dumps(original, indent=2))
print(f"SOURCE_FILES={len(original)}")
print(f"GENERATED_FILES={len(files)}")
print("PRIVACY_STRING_CHECK=PASS")
PY
STEP=scan
echo "STEP=$STEP"
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; bounded 2m "$SCANNER" --cores 1 scan --all-files positive.txt > "$OUT/positive.json"; bounded 2m "$SCANNER" --cores 1 scan --all-files negative.txt > "$OUT/negative.json")
(cd "$OUT/snapshot"; bounded 5m "$SCANNER" --cores 1 scan --all-files --disable-filter detect_secrets.filters.allowlist.is_line_allowlisted > "$OUT/scan.json")
python3 - "$OUT" <<'PY'
import hashlib
import json
import sys
from pathlib import Path
out = Path(sys.argv[1])
def count(name):
    return sum(len(v) for v in json.loads((out / (name + ".json")).read_text())["results"].values())
if count("positive") < 1 or count("negative") or count("scan"):
    raise SystemExit("BLOCKED: scanner gate")
manifest = {str(p.relative_to(out / "snapshot")): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((out / "snapshot").rglob("*")) if p.is_file()}
(out / "manifest.json").write_text(json.dumps(manifest, indent=2))
print("SECRET_FINDINGS=0")
PY
STEP=quality
echo "STEP=$STEP"
cp -a "$OUT/snapshot" "$OUT/check"
(cd "$OUT/check"; bounded 40m bash scripts/check.sh)
STEP=licenses
echo "STEP=$STEP"
(cd "$OUT/check"; bounded 2m uv run --locked --no-sync python - <<'PY'
import importlib.metadata as md
import json
import tomllib
from pathlib import Path
rows = []
for p in tomllib.loads(Path("uv.lock").read_text())["package"]:
    if "registry" not in p.get("source", {}):
        continue
    try:
        dist = md.distribution(p["name"])
    except md.PackageNotFoundError:
        rows.append({"name": p["name"], "version": p["version"], "status": "NOT_INSTALLED_REVIEW_REQUIRED"})
        continue
    if dist.version != p["version"]:
        raise SystemExit("BLOCKED: dependency version mismatch")
    m = dist.metadata
    rows.append({"name": p["name"], "version": dist.version, "expression": m.get("License-Expression"), "license": m.get("License"), "classifiers": [c for c in m.get_all("Classifier", []) if c.startswith("License ::")], "license_files": m.get_all("License-File", []), "status": "METADATA_ONLY_REVIEW_REQUIRED"})
print(json.dumps({"project_license": "UNSELECTED", "build_backend": "hatchling: separate license/version review required", "dependencies": rows}, indent=2))
PY
) > "$OUT/dependency-licenses.json"
STEP=readback
echo "STEP=$STEP"
gate
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
[[ "$(git rev-parse HEAD)" == "$EXPECTED" && -z "$(git status --porcelain --untracked-files=all)" ]]
python3 - "$OUT" <<'PY'
import hashlib
import json
import sys
from pathlib import Path
out = Path(sys.argv[1])
root = out / "snapshot"
expected = json.loads((out / "manifest.json").read_text())
actual = {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(root.rglob("*")) if p.is_file()}
if actual != expected or (root / ".git").exists():
    raise SystemExit("BLOCKED: snapshot changed")
print("SNAPSHOT_MANIFEST=PASS")
print("SOURCE_HISTORY_PRESERVED=PASS")
print("PROJECT_LICENSE=UNSELECTED")
print("STATUS=PUBLIC_CANDIDATE_REVIEW_REQUIRED")
PY
STEP=review_required
# No new repository or publication until rights, privacy and independent review pass.
exit 2
