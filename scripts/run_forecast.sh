#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C UV_LINK_MODE=copy GIT_TERMINAL_PROMPT=0
export CUDA_VISIBLE_DEVICES= OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1
unset PYTHONOPTIMIZE
REPO=arumajirou/loto_rl_forecast_platform
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
STATE="$HOME/.local/state/loto-rl-dev"
EXPECTED="${1:?supply verified commit}"
DATA="${2:-/mnt/e/env/ts/loto_forecast_platform}"
MODE="${3:-historical}"
[[ "$MODE" == historical || "$MODE" == refresh ]]
mkdir -p "$STATE"
RID="forecast-$(date -u +%Y%m%dT%H%M%SZ)-$$"
OUT="$STATE/$RID"
mkdir "$OUT"
STEP=preflight
finish() { rc=$?; printf '%s\n' "$rc" > "$OUT/exitcode.txt"; printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"; }
trap finish EXIT
exec > >(tee "$OUT/run.log") 2>&1
exec </dev/null
# Separate timed subprocesses from terminal job control.
bounded() { setsid --wait timeout --kill-after=30s "$@" </dev/null; }
exec 9>>"$STATE/bootstrap.lock"
flock -n -x 9 || { echo 'BLOCKED: existing writer'; exit 75; }
cd "$ROOT"
[[ "$(git branch --show-current)" == "$BRANCH" && "$(git rev-parse HEAD)" == "$EXPECTED" ]]
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
[[ "$(git remote get-url origin)" == "git@github.com:$REPO.git" || "$(git remote get-url origin)" == "https://github.com/$REPO.git" ]]
[[ -d "$DATA" ]]
api() { bounded 30s gh api "$1" --jq "$2"; }
gate() {
    [[ "$(api user .login)" == arumajirou ]]
    [[ "$(api "repos/$REPO" .private)" == true ]]
    [[ "$(api "repos/$REPO/actions/permissions" .enabled)" == false ]]
    [[ "$(api "repos/$REPO/actions/runners" .total_count)" == 0 ]]
    [[ "$(api "repos/$REPO/branches/$BRANCH" .commit.sha)" == "$EXPECTED" ]]
}
gate
MAIN="$(api "repos/$REPO/branches/main" .commit.sha)"
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
STEP=quality
echo "STEP=$STEP"
git worktree add --detach "$OUT/worktree" "$EXPECTED"
cd "$OUT/worktree"
bounded 8m uv lock --check
bounded 12m uv sync --locked
bounded 5m uv run --locked --no-sync ruff format src tests
bounded 5m uv run --locked --no-sync ruff check .
bounded 5m uv run --locked --no-sync ruff format --check .
bounded 5m uv run --locked --no-sync mypy src
echo "STEP=pytest"
bounded 10m uv run --locked --no-sync pytest -v --cov=loto_rl --junitxml="$OUT/pytest.xml"
if [[ "$MODE" == refresh ]]; then
    STEP=refresh
    echo "STEP=$STEP"
    REFRESH_RC=0
    bounded 15m uv run --locked --no-sync python -m loto_rl.refresh --source "$DATA" --out "$OUT/fresh" || REFRESH_RC=$?
    [[ "$REFRESH_RC" == 0 || "$REFRESH_RC" == 2 ]]
    DATA="$OUT/fresh/accepted"
fi
STEP=predict
echo "STEP=$STEP"
RC=0
bounded 10m uv run --locked --no-sync python -m loto_rl.forecast --data-root "$DATA" --out "$OUT" || RC=$?
[[ "$RC" == 0 || "$RC" == 2 ]]
STEP=evidence
echo "STEP=$STEP"
mkdir -p docs/evidence
EVIDENCE="docs/evidence/$RID.md"
python3 - "$OUT" "$EVIDENCE" "$EXPECTED" <<'PY'
import json
import sys
from pathlib import Path
out, evidence, sha = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
report = json.loads((out / 'predictions.json').read_text())
lines = ['# Local next-draw forecast', '', f'Input commit: {sha} <!-- pragma: allowlist secret -->', '', 'CPU contextual reward policy; fixed last-50 holdout. Independent review: PENDING. Not certified for prospective performance.', 'Quality checks: PASS.']
freshness = out / 'fresh' / 'freshness.json'
if freshness.is_file():
    fresh = json.loads(freshness.read_text())
    lines.extend(['', '## Input refresh', f'- status: {fresh["status"]}', f'- observed_at: {fresh["observed_at"]}', f'- source: {fresh["source"]}', '- official_crosscheck: PENDING'])
    for game, item in fresh['games'].items():
        lines.append(f'- {game}: ' + str({k: v for k, v in item.items() if not k.endswith('sha256')}))
        for key, value in item.items():
            if key.endswith('sha256'):
                lines.append(f'- {game} {key}: {value} <!-- pragma: allowlist secret -->')
for game, r in report['games'].items():
    lines.extend(['', f'## {game}', f'Status: {r["status"]}'])
    if r['status'] == 'PREDICTED':
        for key in ('rows', 'train_rows', 'holdout_rows', 'as_of_draw', 'as_of_date', 'next_draw_no', 'primary_legal_ticket', 'predictions', 'metrics'):
            lines.append(f'- {key}: {r[key]}')
        for key in ('data_sha256', 'prediction_sha256'):
            lines.append(f'- {key}: {r[key]} <!-- pragma: allowlist secret -->')
    else:
        lines.append(f'- reason: {r["reason"]}')
evidence.write_text('\n'.join(lines) + '\n', encoding='utf-8')
PY
git add -u -- src tests
git add -- "$EVIDENCE"
[[ -z "$(git diff --name-only)" && -z "$(git ls-files --others --exclude-standard)" ]]
git diff --cached --check
while IFS= read -r path; do
    case "$path" in src/loto_rl/forecast.py|tests/test_forecast.py|src/loto_rl/refresh.py|tests/test_refresh.py|"$EVIDENCE") ;; *) echo "BLOCKED: unexpected changed path"; exit 1;; esac
done < <(git diff --cached --name-only)
TREE="$(git write-tree)"
STEP=scan
echo "STEP=$STEP"
mkdir "$OUT/controls" "$OUT/scan-tree"
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; "$SCANNER" scan --all-files positive.txt > "$OUT/positive.json"; "$SCANNER" scan --all-files negative.txt > "$OUT/negative.json")
git archive "$TREE" | tar -xf - -C "$OUT/scan-tree"
(cd "$OUT/scan-tree"; bounded 5m "$SCANNER" scan --all-files > "$OUT/scan.json")
python3 - "$OUT" <<'PY'
import json
import sys
from pathlib import Path
p = Path(sys.argv[1])
def count(name):
    return sum(len(v) for v in json.loads((p / name).read_text())['results'].values())
if count('positive.json') < 1 or count('negative.json') or count('scan.json'):
    raise SystemExit('BLOCKED: scanner gate')
print('SECRET_FINDINGS=0')
PY
STEP=delivery
echo "STEP=$STEP"
gate
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
git commit -m "research: record local next-draw forecast"
NEW="$(git rev-parse HEAD)"
[[ "$(git rev-parse HEAD^{tree})" == "$TREE" ]]
bounded 2m git push origin "HEAD:refs/heads/$BRANCH"
[[ "$(api "repos/$REPO/branches/$BRANCH" .commit.sha)" == "$NEW" ]]
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
STEP=complete
if [[ "$RC" == 0 && "$MODE" == refresh ]]; then
    echo STATUS=REFRESHED_FORECAST_OUTPUT_UNCONFIRMED
elif [[ "$RC" == 0 ]]; then echo STATUS=FORECAST_OUTPUT_PASS; else echo STATUS=FORECAST_PARTIAL_OR_BLOCKED; fi
printf 'REMOTE_SHA=%s\nEVIDENCE=%s\nPREDICTIONS=%s/predictions.csv\n' "$NEW" "$EVIDENCE" "$OUT"
exit "$RC"
