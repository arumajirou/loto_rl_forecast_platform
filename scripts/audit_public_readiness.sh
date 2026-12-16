#!/usr/bin/env bash
# Read-only pre-publication inventory and secret scan. Never changes visibility.
set -Eeuo pipefail
umask 077
export LC_ALL=C GIT_TERMINAL_PROMPT=0
unset PYTHONOPTIMIZE
REPO=arumajirou/loto_rl_forecast_platform
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
STATE="$HOME/.local/state/loto-rl-dev"
EXPECTED="${1:?verified branch SHA required}"
[[ "$EXPECTED" =~ ^[0-9a-f]{40}$ ]]
mkdir -p "$STATE"
OUT="$STATE/public-audit-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$OUT"
STEP=preflight
finish() { rc=$?; printf '%s\n' "$rc" > "$OUT/exitcode.txt"; printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"; }
trap finish EXIT
exec </dev/null
bounded() { setsid --wait timeout --kill-after=10s "$@"; }
api() { bounded 90s gh api "$@"; }
exec 9>>"$STATE/bootstrap.lock"
flock -n -x 9
cd "$ROOT"
[[ "$(git branch --show-current)" == "$BRANCH" && "$(git rev-parse HEAD)" == "$EXPECTED" ]]
[[ -z "$(git status --porcelain --untracked-files=all)" ]]
URL="$(git remote get-url origin)"
[[ "$URL" == "git@github.com:$REPO.git" || "$URL" == "https://github.com/$REPO.git" ]]
[[ "$(api user --jq .login)" == arumajirou ]]
[[ "$(api "repos/$REPO" --jq .private)" == true ]]
[[ "$(api "repos/$REPO/actions/permissions" --jq .enabled)" == false ]]
[[ "$(api "repos/$REPO/actions/runners" --jq .total_count)" == 0 ]]
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
STEP=inventory
echo "STEP=$STEP"
bounded 90s git ls-remote --refs "$URL" > "$OUT/refs-before.txt"
bounded 5m git clone --mirror -- "$URL" "$OUT/mirror.git" > "$OUT/clone.log" 2>&1
[[ "$(git -C "$OUT/mirror.git" rev-parse "refs/heads/$BRANCH")" == "$EXPECTED" ]]
bounded 2m git -C "$OUT/mirror.git" fsck --full > "$OUT/fsck.log" 2>&1
mkdir "$OUT/scope" "$OUT/scope/objects" "$OUT/controls"
for endpoint in issues issues/comments pulls releases; do
    name="${endpoint//\//-}"
    query='per_page=100'
    [[ "$endpoint" != issues && "$endpoint" != pulls ]] || query+='&state=all'
    api --paginate "repos/$REPO/$endpoint?$query" > "$OUT/$name.pages"
done
for endpoint in runs artifacts; do
    api "repos/$REPO/actions/$endpoint?per_page=1" --jq .total_count > "$OUT/$endpoint-count.txt"
done
STEP=materialize
echo "STEP=$STEP"
bounded 5m python3 - "$OUT" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

out = Path(sys.argv[1])
mirror = out / "mirror.git"
scope = out / "scope"

def git(*args):
    return subprocess.check_output(["git", "-C", str(mirror), *args])

refs = set(out.joinpath("refs-before.txt").read_text().splitlines())
local = set(git("for-each-ref", "--format=%(objectname)%09%(refname)").decode().splitlines())
if local != refs:
    raise SystemExit("BLOCKED: mirror ref mismatch")
counts = {"blob": 0, "commit": 0, "tag": 0, "tree": 0}
objects = git("cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype) %(objectsize)").decode().splitlines()
if len(objects) > 10000:
    raise SystemExit("BLOCKED: object budget")
size_total = 0
for line in objects:
    sha, kind, size = line.split()
    counts[kind] += 1
    if kind == "tree":
        continue
    size_total += int(size)
    if int(size) > 8 * 1024 * 1024 or size_total > 64 * 1024 * 1024:
        raise SystemExit("BLOCKED: object size budget")
    data = git("cat-file", kind, sha)
    if len(data) != int(size) or b"\0" in data:
        raise SystemExit("BLOCKED: non-text or invalid object")
    data.decode("utf-8", errors="strict")
    (scope / "objects" / f"{kind}-{sha}.txt").write_bytes(data)

paths = set()
for sha in git("rev-list", "--all").decode().splitlines():
    for record in git("ls-tree", "-r", "-z", sha).split(b"\0"):
        if not record:
            continue
        meta, name = record.split(b"\t", 1)
        if meta.split()[1] != b"blob" or meta.startswith(b"120000 "):
            raise SystemExit("BLOCKED: nonregular historical path")
        paths.add(name.decode("utf-8", errors="strict"))
(scope / "historical-paths.json").write_text(json.dumps(sorted(paths), indent=2))

def pages(name):
    raw = (out / f"{name}.pages").read_text(encoding="utf-8")
    decoder = json.JSONDecoder()
    items = []
    seen = set()
    count = 0
    while raw.strip():
        raw = raw.lstrip()
        page, end = decoder.raw_decode(raw)
        raw = raw[end:]
        count += 1
        if not isinstance(page, list) or count > 1000:
            raise SystemExit("BLOCKED: invalid pagination")
        for item in page:
            if not isinstance(item, dict) or type(item.get("id")) is not int or item["id"] in seen:
                raise SystemExit("BLOCKED: invalid or duplicate page item")
            seen.add(item["id"])
            items.append(item)
    if not count:
        raise SystemExit("BLOCKED: empty pagination response")
    (scope / f"{name}.json").write_text(json.dumps(items, indent=2, ensure_ascii=False), encoding="utf-8")
    return items

issues, comments = pages("issues"), pages("issues-comments")
if len({c["id"] for c in comments}) != len(comments) or sum(i["comments"] for i in issues) != len(comments):
    raise SystemExit("BLOCKED: issue comment inventory mismatch")
if pages("pulls") or pages("releases") or any(int((out / f"{name}-count.txt").read_text()) for name in ("runs", "artifacts")):
    raise SystemExit("BLOCKED: additional PR/release/Actions asset audit required")
# Preserve the original JSON and add plain body text to scan multiline material.
for name, items in (("issues", issues), ("comments", comments)):
    for item in items:
        (scope / f"{name}-{item['id']}.txt").write_text(str(item.get("title") or "") + "\n" + str(item.get("body") or ""))
summary = {"refs": len(refs), "objects": counts, "historical_paths": len(paths), "issues": len(issues), "comments": len(comments)}
(out / "inventory.json").write_text(json.dumps(summary, indent=2))
print(json.dumps(summary))
PY
STEP=scan
echo "STEP=$STEP"
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; bounded 2m "$SCANNER" --cores 1 scan --all-files positive.txt > "$OUT/positive.json"; bounded 2m "$SCANNER" --cores 1 scan --all-files negative.txt > "$OUT/negative.json")
(cd "$OUT/scope"; bounded 10m "$SCANNER" --cores 1 scan --all-files --disable-filter detect_secrets.filters.allowlist.is_line_allowlisted > "$OUT/scan.json")
STEP=readback
echo "STEP=$STEP"
bounded 90s git ls-remote --refs "$URL" > "$OUT/refs-after.txt"
cmp "$OUT/refs-before.txt" "$OUT/refs-after.txt"
[[ "$(api "repos/$REPO" --jq .private)" == true ]]
[[ "$(api "repos/$REPO/actions/permissions" --jq .enabled)" == false ]]
[[ "$(api "repos/$REPO/actions/runners" --jq .total_count)" == 0 ]]
python3 - "$OUT" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
def findings(name):
    return sum(len(items) for items in json.loads((out / f"{name}.json").read_text())["results"].values())
if findings("positive") < 1 or findings("negative") != 0:
    raise SystemExit("BLOCKED: scanner controls")
manifest = {str(p.relative_to(out)): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((out / "scope").rglob("*")) if p.is_file()}
(out / "manifest.json").write_text(json.dumps(manifest, indent=2))
print(f"SCANNER_FINDINGS={findings('scan')}")
print("STATUS=MANUAL_PUBLIC_REVIEW_REQUIRED")
print("REPOSITORY_VISIBILITY_UNCHANGED=PASS")
PY
STEP=review_required
# Neither zero findings nor a clean mirror certifies all server-side objects or licenses.
exit 2
