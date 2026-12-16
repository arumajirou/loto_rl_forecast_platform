#!/usr/bin/env bash
# Create an independent PRIVATE staging repository. Never change visibility.
set -Eeuo pipefail
umask 077
export LC_ALL=C GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1
unset PYTHONOPTIMIZE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
SOURCE=arumajirou/loto_rl_forecast_platform
DEST=arumajirou/loto_rl_forecast_platform_public
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
STATE="$HOME/.local/state/loto-rl-dev"
CANDIDATE="$STATE/public-root-20261216T095707Z-3176517/candidate"
PREV="$STATE/public-snapshot-20261216T095046Z-3154441"
SHA=dcb7e8dab5fe08a8ccda9ae011d83b6226b32d28
EXPECTED="${1:?fixed delivery SHA required}"
[[ "$EXPECTED" =~ ^[0-9a-f]{40}$ ]]
OUT="$STATE/public-stage-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$OUT"
STEP=preflight
finish() { rc=$?; printf '%s\n' "$rc" > "$OUT/exitcode.txt"; printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"; }
trap finish EXIT
exec </dev/null
bounded() { timeout --kill-after=10s "$@"; }
api() { bounded 60s gh api --hostname github.com "$@"; }
field() { api "$1" --jq "$2"; }
# Keep user/system Git settings and injected GIT_* variables out of network operations.
ngit() {
    local -a clean=(env)
    local key
    while IFS= read -r key; do [[ "$key" != GIT_* ]] || clean+=(-u "$key"); done < <(compgen -e)
    timeout --kill-after=10s 3m "${clean[@]}" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 git -c core.hooksPath=/dev/null -c credential.helper= -c 'credential.helper=!gh auth git-credential' -c http.followRedirects=false "$@"
}
exec 9>>"$STATE/bootstrap.lock"
flock -n -x 9
cd "$ROOT"
[[ "$(git branch --show-current)" == "$BRANCH" && "$(git rev-parse HEAD)" == "$EXPECTED" ]]
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
source_gate() {
    [[ "$(field user .login)" == arumajirou ]]
    [[ "$(field "repos/$SOURCE" .full_name)" == "$SOURCE" ]]
    [[ "$(field "repos/$SOURCE" .private)" == true ]]
    [[ "$(field "repos/$SOURCE/branches/$BRANCH" .commit.sha)" == "$EXPECTED" ]]
    [[ "$(field "repos/$SOURCE/actions/permissions" .enabled)" == false ]]
    [[ "$(field "repos/$SOURCE/actions/runners" .total_count)" == 0 ]]
}
source_gate
MAIN="$(field "repos/$SOURCE/branches/main" .commit.sha)"
ID="$(field user .id)"
[[ "$ID" =~ ^[1-9][0-9]*$ ]]
EMAIL="$ID+arumajirou@users.noreply.github.com"
[[ "$(cat "${CANDIDATE%/candidate}/exitcode.txt")" == 2 ]]
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
STEP=verify_candidate
# Reconstruct a fresh, isolated bare Git database from exactly the approved commit.
mkdir "$OUT/controls" "$OUT/scan-tree" "$OUT/empty-template"
[[ ! -L "$CANDIDATE" && -d "$CANDIDATE/.git" && ! -L "$CANDIDATE/.git" ]]
[[ "$(ngit -C "$CANDIDATE" rev-parse HEAD)" == "$SHA" ]]
[[ "$(ngit -C "$CANDIDATE" rev-list --all)" == "$SHA" ]]
ngit -C "$CANDIDATE" bundle create "$OUT/root.bundle" refs/heads/main >/dev/null
ngit init --bare --template="$OUT/empty-template" "$OUT/root.git" >/dev/null
ngit -C "$OUT/root.git" fetch --no-tags "$OUT/root.bundle" refs/heads/main:refs/heads/main >/dev/null
ngit -C "$OUT/root.git" symbolic-ref HEAD refs/heads/main
verify_root() {
    local dir="$1"
    [[ "$(ngit -C "$dir" for-each-ref --format='%(objectname) %(refname)')" == "$SHA refs/heads/main" ]]
    [[ "$(ngit -C "$dir" rev-list --all)" == "$SHA" ]]
    [[ "$(ngit -C "$dir" log -1 --format='%ae%n%ce' "$SHA")" == "$EMAIL"$'\n'"$EMAIL" ]]
    ngit -C "$dir" fsck --full --strict --no-reflogs --unreachable > "$OUT/fsck.txt" 2>&1
    [[ ! -s "$OUT/fsck.txt" ]]
    # Verify exact object set; no extra unreachable objects or alternates.
    [[ ! -e "$dir/objects/info/alternates" ]]
    ngit -C "$dir" rev-list --objects --all | cut -d' ' -f1 | sort -u > "$OUT/reachable.txt"
    ngit -C "$dir" cat-file --batch-all-objects --batch-check='%(objectname)' | sort -u > "$OUT/objects.txt"
    cmp "$OUT/reachable.txt" "$OUT/objects.txt"
}
verify_root "$OUT/root.git"
# Do not extract arbitrary tar entries. Verify exact committed regular blobs against the prior manifest.
python3 - "$OUT" "$PREV" "$SHA" <<'PY'
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path
out, prev, sha = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
repo = out / "root.git"
def git(*args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    return subprocess.check_output(["git", "--git-dir", str(repo), *args], env=env)
manifest = json.loads((prev / "manifest.json").read_text())
allowed = {".gitignore", ".python-version", "pyproject.toml", "uv.lock", "README.md", "AGENTS.md", "docs/RESEARCH_PLAN.md", "scripts/check.sh", "src/loto_rl/__init__.py", "src/loto_rl/__main__.py", "src/loto_rl/catalog.py", "src/loto_rl/classify.py", "src/loto_rl/forecast.py", "src/loto_rl/refresh.py", "tests/test_catalog.py", "tests/test_cli.py", "tests/test_expanded.py", "tests/test_forecast.py", "tests/test_refresh.py"}
if set(manifest) != allowed:
    raise SystemExit("BLOCKED: unexpected manifest")
seen = set()
for row in git("ls-tree", "-rz", sha).split(b"\0"):
    if not row:
        continue
    info, name = row.split(b"\t", 1)
    mode, kind, blob = info.decode().split()
    path = name.decode()
    if mode != "100644" or kind != "blob" or path not in allowed or path in seen:
        raise SystemExit("BLOCKED: unexpected path or mode")
    data = git("cat-file", "blob", blob)
    if hashlib.sha256(data).hexdigest() != manifest[path]:
        raise SystemExit("BLOCKED: manifest hash")
    p = out / "scan-tree" / path
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(data)
    seen.add(path)
if seen != allowed:
    raise SystemExit("BLOCKED: missing file")
(out / "commit-object.txt").write_bytes(git("cat-file", "commit", sha))
print("EXACT_ROOT_MANIFEST=PASS")
PY
STEP=scan
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; bounded 2m "$SCANNER" --cores 1 scan --all-files positive.txt > "$OUT/positive.json"; bounded 2m "$SCANNER" --cores 1 scan --all-files negative.txt > "$OUT/negative.json")
(cd "$OUT/scan-tree"; bounded 5m "$SCANNER" --cores 1 scan --all-files --disable-filter detect_secrets.filters.allowlist.is_line_allowlisted > "$OUT/scan.json")
(cd "$OUT"; bounded 2m "$SCANNER" --cores 1 scan --all-files commit-object.txt > "$OUT/commit-scan.json")
python3 - "$OUT" <<'PY'
import json
import sys
from pathlib import Path
out = Path(sys.argv[1])
def count(name):
    return sum(len(v) for v in json.loads((out / (name + ".json")).read_text())["results"].values())
if count("positive") < 1 or count("negative") or count("scan") or count("commit-scan"):
    raise SystemExit("BLOCKED: scanner gate")
print("SECRET_FINDINGS=0")
PY
STEP=create_private_destination
source_gate
# Only create when the authenticated lookup explicitly returns 404. Do not overwrite an existing repository.
if api "repos/$DEST" > "$OUT/destination.json" 2> "$OUT/lookup.err"; then
    echo 'DESTINATION_EXISTS: refusing automatic adoption'
    exit 3
fi
grep -Eq 'HTTP 404' "$OUT/lookup.err" || { echo 'BLOCKED: destination lookup failed'; exit 1; }
api -X POST user/repos -f name=loto_rl_forecast_platform_public -F private=true -F auto_init=false -F has_wiki=false -F has_discussions=false -f description='Independent lottery forecasting research source snapshot' > "$OUT/created.json"
[[ "$(field "repos/$DEST" .full_name)" == "$DEST" && "$(field "repos/$DEST" .private)" == true && "$(field "repos/$DEST" .fork)" == false ]]
STEP=disable_destination_actions
# Change settings of the NEW destination only, before pushing any files.
api -X PUT "repos/$DEST/actions/permissions" -F enabled=false >/dev/null
dest_gate() {
    [[ "$(field "repos/$DEST" .full_name)" == "$DEST" ]]
    [[ "$(field "repos/$DEST" .private)" == true ]]
    [[ "$(field "repos/$DEST" .fork)" == false ]]
    [[ "$(field "repos/$DEST/actions/permissions" .enabled)" == false ]]
    [[ "$(field "repos/$DEST/actions/runners" .total_count)" == 0 ]]
    [[ "$(field "repos/$DEST/actions/runs?per_page=1" .total_count)" == 0 ]]
}
dest_gate
URL="https://github.com/$DEST.git"
ngit ls-remote --refs "$URL" > "$OUT/refs-before.txt"
[[ ! -s "$OUT/refs-before.txt" ]]
STEP=push
source_gate
dest_gate
ngit -C "$OUT/root.git" push --porcelain "$URL" "$SHA:refs/heads/main"
STEP=readback
ngit ls-remote --refs "$URL" > "$OUT/refs-after.txt"
[[ "$(cat "$OUT/refs-after.txt")" == "$SHA"$'\trefs/heads/main' ]]
ngit clone --mirror --template="$OUT/empty-template" "$URL" "$OUT/readback.git" >/dev/null
verify_root "$OUT/readback.git"
[[ "$(field "repos/$DEST/branches/main" .commit.sha)" == "$SHA" ]]
[[ "$(field "repos/$DEST" .default_branch)" == main ]]
dest_gate
source_gate
[[ "$(field "repos/$SOURCE/branches/main" .commit.sha)" == "$MAIN" ]]
echo DESTINATION_PRIVATE=PASS
echo NO_SOURCE_HISTORY=PASS
echo NOREPLY_AUTHOR_COMMITTER=PASS
echo ACTIONS_DISABLED=PASS
echo SOURCE_HISTORY_PRESERVED=PASS
echo REMOTE_READBACK=PASS
printf 'ROOT_SHA=%s\n' "$SHA"
echo STATUS=STAGED_PRIVATE_INDEPENDENT_REVIEW_REQUIRED
STEP=review_required
exit 2
