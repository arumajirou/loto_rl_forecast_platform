#!/usr/bin/env bash
# Publish only the independently reviewed, already staged source-only root.
set -Eeuo pipefail
umask 077
export LC_ALL=C GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1
unset PYTHONOPTIMIZE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
SOURCE=arumajirou/loto_rl_forecast_platform
DEST=arumajirou/loto_rl_forecast_platform_public
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
STATE="$HOME/.local/state/loto-rl-dev"
SHA=dcb7e8dab5fe08a8ccda9ae011d83b6226b32d28
TREE=c10f1891cec99fa00b622218c70dd3fceff0dad0
EXPECTED="${1:?fixed source HEAD required}"
REVIEW="${2:?independent PASS review comment ID required}"
[[ "$EXPECTED" =~ ^[0-9a-f]{40}$ && "$REVIEW" =~ ^[1-9][0-9]*$ ]]
OUT="$STATE/public-final-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$OUT" "$OUT/home" "$OUT/controls" "$OUT/scan-tree"
STEP=preflight
finish() { rc=$?; printf '%s\n' "$rc" > "$OUT/exitcode.txt"; printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"; }
trap finish EXIT
exec </dev/null
CPUS="$(python3 -c 'import os; print(",".join(map(str, sorted(os.sched_getaffinity(0))[:8])))')"
[[ -n "$CPUS" ]]
taskset -pc "$CPUS" "$$" >/dev/null
api() { timeout --kill-after=10s 60s gh api --hostname github.com "$@"; }
field() { api "$1" --jq "$2"; }
ngit() {
    local -a clean=(env)
    local key
    while IFS= read -r key; do [[ "$key" != GIT_* ]] || clean+=(-u "$key"); done < <(compgen -e)
    timeout --kill-after=10s 3m "${clean[@]}" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 git -c pack.threads=8 -c core.hooksPath=/dev/null -c credential.helper= -c 'credential.helper=!gh auth git-credential' -c http.followRedirects=false "$@"
}
exec 9>>"$STATE/bootstrap.lock"
flock -n -x 9
cd "$ROOT"
[[ "$(git branch --show-current)" == "$BRANCH" && "$(git rev-parse HEAD)" == "$EXPECTED" && -z "$(git status --porcelain --untracked-files=all)" ]]
source_gate() {
    [[ "$(field user .login)" == arumajirou ]]
    [[ "$(field "repos/$SOURCE" .private)" == true ]]
    [[ "$(field "repos/$SOURCE/branches/$BRANCH" .commit.sha)" == "$EXPECTED" ]]
    [[ "$(field "repos/$SOURCE/actions/permissions" .enabled)" == false ]]
    [[ "$(field "repos/$SOURCE/actions/runners" .total_count)" == 0 ]]
}
dest_gate() {
    local visibility="$1"
    [[ "$(field "repos/$DEST" .id)" == 1499044601 ]]
    [[ "$(field "repos/$DEST" .full_name)" == "$DEST" && "$(field "repos/$DEST" .visibility)" == "$visibility" ]]
    [[ "$(field "repos/$DEST" .fork)" == false && "$(field "repos/$DEST" .default_branch)" == main ]]
    [[ "$(field "repos/$DEST/branches/main" .commit.sha)" == "$SHA" ]]
    [[ "$(field "repos/$DEST/actions/permissions" .enabled)" == false ]]
    for endpoint in runners runs artifacts; do [[ "$(field "repos/$DEST/actions/$endpoint?per_page=1" .total_count)" == 0 ]]; done
    for endpoint in 'issues?state=all' 'pulls?state=all' releases; do [[ "$(field "repos/$DEST/$endpoint" length)" == 0 ]]; done
    [[ "$(ngit ls-remote --refs "https://github.com/$DEST.git")" == "$SHA"$'\trefs/heads/main' ]]
}
source_gate
MAIN="$(field "repos/$SOURCE/branches/main" .commit.sha)"
dest_gate private
STEP=independent_review
api "repos/$SOURCE/issues/comments/$REVIEW" > "$OUT/review.json"
python3 - "$OUT/review.json" "$SOURCE" "$DEST" "$SHA" "$TREE" <<'PY'
import json, sys
from pathlib import Path
p, source, dest, sha, tree = sys.argv[1:]
r = json.loads(Path(p).read_text())
required = {"INDEPENDENT_JUDGE=PASS", "REPOSITORY=" + dest, "ROOT_SHA=" + sha, "TREE_SHA=" + tree, "PRIVACY=PASS", "RIGHTS=PASS", "NO_SOURCE_HISTORY=PASS", "PUBLICATION_READY=PASS"}
if r.get("issue_url") != "https://api.github.com/repos/" + source + "/issues/1" or r.get("author_association") not in {"OWNER", "MEMBER", "COLLABORATOR"} or not required.issubset(set(r.get("body", "").splitlines())):
    raise SystemExit("BLOCKED: independent review record absent or invalid")
PY
STEP=scan
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
ngit clone --mirror "https://github.com/$DEST.git" "$OUT/mirror.git"
[[ "$(ngit -C "$OUT/mirror.git" rev-list --all)" == "$SHA" && "$(ngit -C "$OUT/mirror.git" rev-parse "$SHA^{tree}")" == "$TREE" ]]
[[ "$(ngit -C "$OUT/mirror.git" for-each-ref --format='%(objectname) %(refname)')" == "$SHA refs/heads/main" ]]
ngit -C "$OUT/mirror.git" fsck --full --strict --no-reflogs --unreachable > "$OUT/fsck.txt" 2>&1
[[ ! -s "$OUT/fsck.txt" ]]
ID="$(field user .id)"
[[ "$ID" =~ ^[1-9][0-9]*$ ]]
EMAIL="$ID+arumajirou@users.noreply.github.com"
[[ "$(ngit -C "$OUT/mirror.git" log -1 --format='%ae%n%ce' "$SHA")" == "$EMAIL"$'\n'"$EMAIL" ]]
ngit -C "$OUT/mirror.git" archive "$SHA" | tar -xf - -C "$OUT/scan-tree"
ngit -C "$OUT/mirror.git" cat-file commit "$SHA" > "$OUT/commit-object.txt"
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; timeout 2m "$SCANNER" --cores 1 scan --all-files positive.txt > "$OUT/positive.json"; timeout 2m "$SCANNER" --cores 1 scan --all-files negative.txt > "$OUT/negative.json")
(cd "$OUT/scan-tree"; timeout 5m "$SCANNER" --cores 1 scan --all-files --disable-filter detect_secrets.filters.allowlist.is_line_allowlisted > "$OUT/scan.json")
(cd "$OUT"; timeout 2m "$SCANNER" --cores 1 scan --all-files commit-object.txt > "$OUT/commit-scan.json")
python3 - "$OUT" <<'PY'
import json, sys, hashlib
from pathlib import Path
out = Path(sys.argv[1])
def count(name):
    return sum(len(v) for v in json.loads((out / (name + '.json')).read_text())['results'].values())
if count('positive') < 1 or count('negative') or count('scan') or count('commit-scan'):
    raise SystemExit('BLOCKED: scanner gate')
root = out / 'scan-tree'
files = {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(root.rglob('*')) if p.is_file()}
if len(files) != 19 or any(p.is_symlink() for p in root.rglob('*')):
    raise SystemExit('BLOCKED: file inventory')
(out / 'manifest.json').write_text(json.dumps(files, indent=2))
print('SECRET_FINDINGS=0')
PY
STEP=publish
source_gate
dest_gate private
[[ "$(field "repos/$SOURCE/branches/main" .commit.sha)" == "$MAIN" ]]
# No automatic retries: publication cannot revoke copies already downloaded.
api -X PATCH "repos/$DEST" -f visibility=public > "$OUT/visibility-response.json"
STEP=public_readback
dest_gate public
[[ "$(field "repos/$DEST" .private)" == false ]]
env -i PATH="$PATH" HOME="$OUT/home" curl -q -fsS --max-time 30 "https://api.github.com/repos/$DEST" > "$OUT/anonymous.json"
python3 - "$OUT/anonymous.json" "$DEST" <<'PY'
import json, sys
from pathlib import Path
r = json.loads(Path(sys.argv[1]).read_text())
assert r['full_name'] == sys.argv[2] and r['visibility'] == 'public' and r['private'] is False
PY
[[ "$(env -i PATH="$PATH" HOME="$OUT/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 timeout 60s git -c credential.helper= -c http.followRedirects=false ls-remote --refs "https://github.com/$DEST.git")" == "$SHA"$'\trefs/heads/main' ]]
source_gate
[[ "$(field "repos/$SOURCE/branches/main" .commit.sha)" == "$MAIN" ]]
echo REPOSITORY_PUBLIC=PASS
echo PUBLIC_ACCESS=PASS
echo REMOTE_READBACK=PASS
echo ACTIONS_DISABLED=PASS
echo SOURCE_HISTORY_PRESERVED=PASS
echo STATUS=PUBLIC_VERIFIED
STEP=complete
