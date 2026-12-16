#!/usr/bin/env bash
# Prepare a new local root commit only. Never creates or publishes a remote.
set -Eeuo pipefail
umask 077
export LC_ALL=C GIT_TERMINAL_PROMPT=0
unset PYTHONOPTIMIZE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
REPO=arumajirou/loto_rl_forecast_platform
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
STATE="$HOME/.local/state/loto-rl-dev"
EXPECTED="${1:?verified preparation commit required}"
SOURCE=3722bdbee354cbb343269a72bf78d138dac1479d
PREV="$STATE/public-snapshot-20261216T095046Z-3154441"
[[ "$EXPECTED" =~ ^[0-9a-f]{40}$ ]]
OUT="$STATE/public-root-$(date -u +%Y%m%dT%H%M%SZ)-$$"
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
[[ "$(git remote get-url origin)" == "git@github.com:$REPO.git" || "$(git remote get-url origin)" == "https://github.com/$REPO.git" ]]
git merge-base --is-ancestor "$SOURCE" "$EXPECTED"
gate() {
    [[ "$(api user .login)" == arumajirou ]]
    [[ "$(api "repos/$REPO" .private)" == true ]]
    [[ "$(api "repos/$REPO/actions/permissions" .enabled)" == false ]]
    [[ "$(api "repos/$REPO/actions/runners" .total_count)" == 0 ]]
    [[ "$(api "repos/$REPO/branches/$BRANCH" .commit.sha)" == "$EXPECTED" ]]
}
gate
MAIN="$(api "repos/$REPO/branches/main" .commit.sha)"
ACCOUNT_ID="$(api user .id)"
[[ "$ACCOUNT_ID" =~ ^[1-9][0-9]*$ ]]
[[ "$(cat "$PREV/exitcode.txt")" == 2 ]]
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
STEP=verify_snapshot
mkdir "$OUT/candidate" "$OUT/controls" "$OUT/empty-template" "$OUT/scan-tree"
bounded 2m python3 - "$SOURCE" "$PREV" "$OUT" "$ACCOUNT_ID" <<'PY'
import ast
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

source, prev, out, account_id = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
root = out / "candidate"
snapshot = prev / "snapshot"
paths = [
    ".gitignore", ".python-version", "pyproject.toml", "uv.lock", "docs/RESEARCH_PLAN.md",
    "src/loto_rl/__init__.py", "src/loto_rl/__main__.py", "src/loto_rl/catalog.py",
    "src/loto_rl/classify.py", "src/loto_rl/forecast.py", "src/loto_rl/refresh.py",
    "tests/test_catalog.py", "tests/test_cli.py", "tests/test_expanded.py",
    "tests/test_forecast.py", "tests/test_refresh.py",
]
def git(*args):
    return subprocess.check_output(["git", *args])
# Read literal templates from the pinned, previously verified generator; never execute it.
script = git("show", "b305dc804f0f1fd79eedbf35471b6794ed38ef8f:scripts/prepare_public_snapshot.sh").decode()
body = script.split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
assignments = [node.value for node in ast.parse(body).body if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "files" for t in node.targets)]
if len(assignments) != 1:
    raise SystemExit("BLOCKED: generator template mismatch")
generated = ast.literal_eval(assignments[0])
if set(generated) != {"README.md", "AGENTS.md", "scripts/check.sh"} or any(not isinstance(v, str) for v in generated.values()):
    raise SystemExit("BLOCKED: generated file inventory")
allowed = set(paths) | set(generated)
def digest(data):
    return hashlib.sha256(data).hexdigest()
if snapshot.is_symlink() or not snapshot.is_dir():
    raise SystemExit("BLOCKED: invalid snapshot")
entries = list(snapshot.rglob("*"))
if any(p.is_symlink() or not (p.is_file() or p.is_dir()) for p in entries):
    raise SystemExit("BLOCKED: invalid snapshot entry")
if {str(p.relative_to(snapshot)) for p in entries if p.is_file()} != allowed:
    raise SystemExit("BLOCKED: unexpected snapshot files")
manifest = json.loads((prev / "manifest.json").read_text())
if set(manifest) != allowed:
    raise SystemExit("BLOCKED: manifest paths")
emails = {e.casefold() for e in git("log", "--all", "--format=%ae%n%ce").decode().splitlines() if e and not e.endswith("@users.noreply.github.com") and e != "noreply@github.com"}
for path in sorted(allowed):
    data = (snapshot / path).read_bytes()
    if digest(data) != manifest[path]:
        raise SystemExit("BLOCKED: manifest mismatch")
    if path in generated:
        if data != generated[path].encode("utf-8"):
            raise SystemExit("BLOCKED: generated file mismatch")
    elif data != git("show", source + ":" + path):
        raise SystemExit("BLOCKED: source blob mismatch")
    text = data.decode("utf-8", errors="strict")
    if any(e in text.casefold() for e in emails) or re.search(r"/mnt/[a-z]/|/home/|loto_handoff_audit_batch|arumajirou/loto_rl_forecast_platform(?!_public)", text):
        raise SystemExit("BLOCKED: private content")
    target = root / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)
# Isolate Git identity, hooks and configuration from the source repository.
env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0")
def newgit(*args):
    return subprocess.check_output(["git", "-C", str(root), *args], env=env)
email = account_id + "+arumajirou@users.noreply.github.com"
newgit("init", "--initial-branch=main", "--template=" + str(out / "empty-template"))
for key, value in (("user.name", "arumajirou"), ("user.email", email), ("commit.gpgsign", "false"), ("core.hooksPath", os.devnull), ("core.autocrlf", "false")):
    newgit("config", "--local", key, value)
newgit("add", "--", *sorted(allowed))
if set(newgit("ls-files", "-z").decode().split("\0")) - {""} != allowed:
    raise SystemExit("BLOCKED: staged paths")
for path in sorted(allowed):
    if digest(newgit("show", ":" + path)) != manifest[path]:
        raise SystemExit("BLOCKED: staged content mismatch")
newgit("commit", "--no-gpg-sign", "-m", "Initial research source snapshot")
sha = newgit("rev-parse", "HEAD").decode().strip()
if newgit("rev-list", "--all").decode().splitlines() != [sha] or newgit("log", "-1", "--format=%ae%n%ce").decode().splitlines() != [email, email] or newgit("remote").strip() or newgit("status", "--porcelain").strip():
    raise SystemExit("BLOCKED: independent history verification")
for path in sorted(allowed):
    data = newgit("show", "HEAD:" + path)
    if digest(data) != manifest[path]:
        raise SystemExit("BLOCKED: committed content mismatch")
    p = out / "scan-tree" / path
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(data)
(out / "commit-object.txt").write_bytes(newgit("cat-file", "commit", sha))
(out / "root-sha.txt").write_text(sha + "\n")
print("SNAPSHOT_EXACT_MATCH=PASS")
print("ROOT_COMMIT_COUNT=1")
print("NOREPLY_AUTHOR_COMMITTER=PASS")
print("NO_SOURCE_HISTORY=PASS")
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
STEP=readback
gate
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
[[ "$(git rev-parse HEAD)" == "$EXPECTED" && -z "$(git status --porcelain --untracked-files=all)" ]]
printf 'ROOT_SHA=%s\n' "$(cat "$OUT/root-sha.txt")"
echo SOURCE_HISTORY_PRESERVED=PASS
echo PROJECT_LICENSE=NONE_SELECTED
echo STATUS=ROOT_READY_INDEPENDENT_REVIEW_REQUIRED
STEP=review_required
exit 2
