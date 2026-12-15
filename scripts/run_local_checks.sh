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
EXPECTED="${1:?supply verified remote commit SHA}"
mkdir -p "$STATE"
RID="verify-$(date -u +%Y%m%dT%H%M%SZ)-$$"
OUT="$STATE/$RID"
mkdir "$OUT"
STEP=preflight
finish() {
    rc=$?
    printf '%s\n' "$rc" > "$OUT/exitcode.txt"
    printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"
}
trap finish EXIT
exec > >(tee "$OUT/run.log") 2>&1
exec 9>>"$STATE/bootstrap.lock"
if ! flock -n -x 9; then
    echo 'BLOCKED: bootstrap.lock held; close the previous Codex/launcher normally.'
    lslocks -n -o PID,COMMAND,MODE,PATH | grep -F "$STATE/bootstrap.lock" || true
    exit 75
fi
cd "$ROOT"
[[ "$(git rev-parse --show-toplevel)" == "$ROOT" ]]
[[ "$(git remote get-url origin)" == "git@github.com:$REPO.git" || "$(git remote get-url origin)" == "https://github.com/$REPO.git" ]]
[[ "$(git branch --show-current)" == "$BRANCH" ]]
[[ "$(git rev-parse HEAD)" == "$EXPECTED" ]]
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
api() { timeout 30s gh api "$1" --jq "$2"; }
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
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* ]]
[[ "$("$SCANNER" --version)" == 1.5.0 ]]
STEP=isolated_worktree
WT="$OUT/worktree"
git worktree add --detach "$WT" "$EXPECTED"
cd "$WT"
STEP=quality
# Local-first formatting and dependency locking are confined to this worktree.
timeout 8m uv lock
timeout 12m uv sync --locked
timeout 5m uv run --locked --no-sync ruff format src tests
timeout 5m uv run --locked --no-sync ruff check .
timeout 5m uv run --locked --no-sync ruff format --check .
timeout 5m uv run --locked --no-sync mypy src
timeout 10m uv run --locked --no-sync pytest -q --cov=loto_rl --cov-report=term-missing --junitxml="$OUT/pytest.xml"
STEP=scanner_controls
mkdir "$OUT/controls"
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; "$SCANNER" scan --all-files positive.txt > "$OUT/positive.json"; "$SCANNER" scan --all-files negative.txt > "$OUT/negative.json")
python3 - "$OUT" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
assert any(json.loads((p / 'positive.json').read_text())['results'].values())
assert not any(json.loads((p / 'negative.json').read_text())['results'].values())
PY
STEP=exact_candidate
git add -u -- src tests
git add -- uv.lock
[[ -z "$(git diff --name-only)" ]]
[[ -z "$(git ls-files --others --exclude-standard)" ]]
git diff --cached --check
TREE="$(git write-tree)"
scan_tree() {
    local tree="$1" name="$2"
    mkdir "$OUT/$name"
    git archive "$tree" | tar -xf - -C "$OUT/$name"
    (cd "$OUT/$name"; timeout 5m "$SCANNER" scan --all-files > "$OUT/$name.json")
    python3 - "$OUT/$name.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    count = sum(len(v) for v in json.load(f)['results'].values())
print(f'SECRET_FINDINGS={count}')
if count:
    raise SystemExit('BLOCKED: secret scanner findings')
PY
}
scan_tree "$TREE" source-scan
STEP=evidence
mkdir -p docs/evidence
EVIDENCE="docs/evidence/$RID.md"
python3 - "$OUT/pytest.xml" "$EVIDENCE" "$RID" "$EXPECTED" "$TREE" <<'PY'
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
xml, dst, run, base, tree = sys.argv[1:]
suites = ET.parse(xml).getroot()
if suites.tag == 'testsuites':
    suites = list(suites)
else:
    suites = [suites]
counts = {k: sum(int(s.attrib.get(k, '0')) for s in suites) for k in ('tests','failures','errors','skipped')}
assert counts['tests'] > 0 and not counts['failures'] and not counts['errors']
Path(dst).write_text(f'# Local verification {run}\n\nInput commit: {base} <!-- pragma: allowlist secret -->\nTested source tree: {tree} <!-- pragma: allowlist secret -->\n\nRuff check/format, mypy, uv lock/sync, pytest and source scan: PASS.\nPytest: {counts}.\nScanner controls: PASS. Independent review: PENDING. Live catalog: NOT_RUN.\nRL00-02: PARTIALLY_VERIFIED.\n', encoding='utf-8')
PY
git add -- "$EVIDENCE"
FINAL_TREE="$(git write-tree)"
scan_tree "$FINAL_TREE" final-scan
STEP=delivery
gate
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
[[ -z "$(git diff --name-only)" ]]
git commit -m "test: lock and verify RL00-02 local candidate"
NEW="$(git rev-parse HEAD)"
[[ "$(git rev-parse HEAD^{tree})" == "$FINAL_TREE" ]]
# Normal fast-forward push only; no main, no force, no merge.
timeout 2m git push origin "HEAD:refs/heads/$BRANCH"
[[ "$(api "repos/$REPO/branches/$BRANCH" .commit.sha)" == "$NEW" ]]
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
STEP=complete
printf 'STATUS=LOCAL_CANDIDATE_PASS\nREMOTE_SHA=%s\nEVIDENCE=%s\nINDEPENDENT_REVIEW=PENDING\n' "$NEW" "$EVIDENCE"
