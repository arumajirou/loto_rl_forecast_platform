#!/usr/bin/env bash
# Collect evidence for the exact staged publication, not the private research history.
set -Eeuo pipefail
umask 077
export LC_ALL=C GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 UV_LINK_MODE=copy
export CUDA_VISIBLE_DEVICES= OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=1
unset PYTHONOPTIMIZE GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
SOURCE=arumajirou/loto_rl_forecast_platform
DEST=arumajirou/loto_rl_forecast_platform_public
SHA=dcb7e8dab5fe08a8ccda9ae011d83b6226b32d28
TREE=c10f1891cec99fa00b622218c70dd3fceff0dad0
BASE=3722bdbee354cbb343269a72bf78d138dac1479d
BRANCH=feat/rl00-02-foundation
ROOT=/mnt/e/env/ts/loto_rl_forecast_platform
STATE="$HOME/.local/state/loto-rl-dev"
EXPECTED="${1:?fixed source HEAD required}"
[[ "$EXPECTED" =~ ^[0-9a-f]{40}$ ]]
OUT="$STATE/public-judge-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$OUT" "$OUT/review" "$OUT/controls" "$OUT/check" "$OUT/template"
STEP=preflight
finish() { rc=$?; printf '%s\n' "$rc" > "$OUT/exitcode.txt"; printf 'STEP=%s\nEXIT_CODE=%s\nOUT=%s\n' "$STEP" "$rc" "$OUT"; }
trap finish EXIT
exec </dev/null
CPUS="$(python3 -c 'import os; print(",".join(map(str,sorted(os.sched_getaffinity(0))[:8])))')"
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
gate() {
    [[ "$(field user .login)" == arumajirou ]]
    [[ "$(field "repos/$SOURCE" .id)" == 1497901701 && "$(field "repos/$SOURCE" .private)" == true ]]
    [[ "$(field "repos/$SOURCE/branches/$BRANCH" .commit.sha)" == "$EXPECTED" ]]
    [[ "$(field "repos/$DEST" .id)" == 1499044601 && "$(field "repos/$DEST" .private)" == true ]]
    [[ "$(field "repos/$DEST" .fork)" == false && "$(field "repos/$DEST" .default_branch)" == main ]]
    for repo in "$SOURCE" "$DEST"; do
        [[ "$(field "repos/$repo/actions/permissions" .enabled)" == false && "$(field "repos/$repo/actions/runners" .total_count)" == 0 ]]
    done
    for endpoint in runs artifacts; do [[ "$(field "repos/$DEST/actions/$endpoint?per_page=1" .total_count)" == 0 ]]; done
    for endpoint in 'issues?state=all' 'pulls?state=all' releases; do [[ "$(field "repos/$DEST/$endpoint" length)" == 0 ]]; done
    [[ "$(ngit ls-remote --refs "https://github.com/$DEST.git")" == "$SHA"$'\trefs/heads/main' ]]
}
gate
MAIN="$(field "repos/$SOURCE/branches/main" .commit.sha)"
ID="$(field user .id)"
[[ "$ID" =~ ^[1-9][0-9]*$ ]]
STEP=scope
ngit clone --mirror --template="$OUT/template" "https://github.com/$DEST.git" "$OUT/review/mirror.git"
ngit -C "$OUT/review/mirror.git" fsck --full --strict --no-reflogs --unreachable > "$OUT/fsck.txt" 2>&1
[[ ! -s "$OUT/fsck.txt" && ! -e "$OUT/review/mirror.git/objects/info/alternates" ]]
python3 - "$OUT" "$SHA" "$TREE" "$BASE" "$ID" <<'PY'
import hashlib, json, os, re, subprocess, sys
from pathlib import Path
out, sha, tree, base, uid = Path(sys.argv[1]), *sys.argv[2:]
mirror = out / 'review/mirror.git'
source = Path.cwd()
env = {k:v for k,v in os.environ.items() if not k.startswith('GIT_')}
env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
def git(repo, *args):
    return subprocess.check_output(['git','-C',str(repo),*args], env=env)
assert git(mirror,'rev-list','--all').decode().splitlines() == [sha]
assert git(mirror,'rev-parse',sha+'^{tree}').decode().strip() == tree
assert git(mirror,'for-each-ref','--format=%(objectname) %(refname)').decode().strip() == sha+' refs/heads/main'
assert sha not in git(source,'rev-list','--all').decode().splitlines()
assert len(git(mirror,'rev-list','--parents','--all').decode().split()) == 1
email = uid+'+arumajirou@users.noreply.github.com'
assert git(mirror,'log','-1','--format=%ae%n%ce').decode().splitlines() == [email,email]
reachable = {x.split()[0] for x in git(mirror,'rev-list','--objects','--all').decode().splitlines()}
objects = set(git(mirror,'cat-file','--batch-all-objects','--batch-check=%(objectname)').decode().splitlines())
assert reachable == objects and len(objects) == 26
allowed = {'.gitignore','.python-version','AGENTS.md','README.md','docs/RESEARCH_PLAN.md','pyproject.toml','uv.lock','scripts/check.sh', 'src/loto_rl/__init__.py','src/loto_rl/__main__.py','src/loto_rl/catalog.py','src/loto_rl/classify.py','src/loto_rl/forecast.py','src/loto_rl/refresh.py','tests/test_catalog.py','tests/test_cli.py','tests/test_expanded.py','tests/test_forecast.py','tests/test_refresh.py'}
generated = {'AGENTS.md','README.md','scripts/check.sh'}
private_emails = {x.casefold() for x in git(source,'log','--all','--format=%ae%n%ce').decode().splitlines() if x and not x.endswith('@users.noreply.github.com') and x != 'noreply@github.com'}
manifest = {}
for row in git(mirror,'ls-tree','-rz',sha).split(b'\0'):
    if not row: continue
    info, path = row.decode().split('\t',1)
    mode, kind, blob = info.split()
    assert path in allowed and path not in manifest and mode == '100644' and kind == 'blob'
    data = git(mirror,'cat-file','blob',blob)
    assert b'\0' not in data and len(data) < 8*1024*1024
    text = data.decode('utf-8')
    assert not any(x in text.casefold() for x in private_emails)
    assert not re.search(r'/mnt/[a-z]/|/home/|loto_handoff_audit_batch|arumajirou/loto_rl_forecast_platform(?!_public)', text)
    assert all(m.group().lower().endswith('.invalid') for m in re.finditer(r'[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}',text))
    if path not in generated: assert data == git(source,'show',base+':'+path)
    target = out/'review/source'/path
    target.parent.mkdir(parents=True,exist_ok=True)
    target.write_bytes(data)
    manifest[path] = hashlib.sha256(data).hexdigest()
assert set(manifest) == allowed
(out/'review/manifest.json').write_text(json.dumps(manifest,indent=2))
(out/'review/commit-object.txt').write_bytes(git(mirror,'cat-file','commit',sha))
(out/'review/inventory.json').write_text(json.dumps({'root':sha,'tree':tree,'commits':1,'parents':0,'objects':len(objects),'files':len(manifest),'source_matches':16,'generated_files':sorted(generated),'old_commit_intersection':0,'all_objects_reachable':True,'noreply_both':True,'regular_utf8_allowlist':True,'private_email_and_path_checks':True,'project_license':'NONE_SELECTED','publication_rights':'OWNER_CONFIRMATION_AND_INDEPENDENT_REVIEW_REQUIRED'},indent=2))
print('EXACT_REMOTE_SCOPE=PASS')
PY
STEP=scan
SCANNER="$(cat "$STATE/scanner-path.txt")"
[[ -x "$SCANNER" && "$(realpath "$SCANNER")" == "$STATE/"* && "$("$SCANNER" --version)" == 1.5.0 ]]
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; timeout 2m "$SCANNER" --cores 1 scan --all-files positive.txt > "$OUT/positive.json"; timeout 2m "$SCANNER" --cores 1 scan --all-files negative.txt > "$OUT/negative.json")
(cd "$OUT/review/source"; timeout 5m "$SCANNER" --cores 1 scan --all-files --disable-filter detect_secrets.filters.allowlist.is_line_allowlisted > "$OUT/review/scan.json")
(cd "$OUT/review"; timeout 2m "$SCANNER" --cores 1 scan --all-files commit-object.txt > "$OUT/review/commit-scan.json")
python3 - "$OUT" <<'PY'
import json,sys
from pathlib import Path
out=Path(sys.argv[1])
def count(p): return sum(len(v) for v in json.loads((out/p).read_text())['results'].values())
counts={k:count(p) for k,p in [('positive','positive.json'),('negative','negative.json'),('candidate','review/scan.json'),('commit','review/commit-scan.json')]}
assert counts['positive']>=1 and not any(counts[k] for k in ('negative','candidate','commit'))
(out/'review/scanner-summary.json').write_text(json.dumps(counts,indent=2))
print('SECRET_FINDINGS=0')
PY
STEP=quality
cp -a "$OUT/review/source/." "$OUT/check/"
(cd "$OUT/check"; timeout --kill-after=10s 40m bash scripts/check.sh; timeout --kill-after=10s 10m uv run --locked --no-sync pytest -q --junitxml="$OUT/pytest.xml") > "$OUT/quality.log" 2>&1
python3 - "$OUT" <<'PY'
import json,sys,xml.etree.ElementTree as ET
from pathlib import Path
out=Path(sys.argv[1]); root=ET.parse(out/'pytest.xml').getroot()
suites=[root] if root.tag=='testsuite' else list(root.findall('testsuite'))
counts={k:sum(int(s.get(k,'0')) for s in suites) for k in ('tests','failures','errors','skipped')}
assert counts=={'tests':68,'failures':0,'errors':0,'skipped':0}
(out/'review/quality.json').write_text(json.dumps({'command_exit':0,'locked_quality_checks':'PASS',**counts,'cases':[{'class':x.get('classname'),'name':x.get('name')} for x in root.iter('testcase')]},indent=2))
print('PYTEST=68/68 PASS')
PY
cp "$STATE/public-snapshot-20261216T095046Z-3154441/dependency-licenses.json" "$OUT/review/dependency-licenses.json"
STEP=readback
gate
[[ "$(field "repos/$SOURCE/branches/main" .commit.sha)" == "$MAIN" && "$(git rev-parse HEAD)" == "$EXPECTED" && -z "$(git status --porcelain --untracked-files=all)" ]]
cat > "$OUT/review/SCOPE.md" <<'EOF'
Independent source-only publication review: inspect source/, mirror.git and the JSON files here. The mirror contains only the staged root; source/ is the exact exported tree. The old private research logs, original repository, raw data, weights, and virtual environment are NOT publication payload and must not be accessed or cited as candidate contents. Quality was freshly run on a separate copy of this tree. Review the exact 19 files for privacy, secret and third-party code/data provenance; verify manifest and Git objects yourself. Dependency metadata is not permission to redistribute packages; none are bundled. No project OSS license is selected, which is the owner's policy for source-visible publication. Do not infer ownership or rights from noncommercial use. If rights are not supported, mark RIGHTS BLOCKED and state what owner confirmation is needed. Report actual evidence, no invented PASS. Do not change files or repository settings. Do not expose private information. Final verdict PASS or BLOCKED, with reasons.
EOF
printf 'STATUS=SCOPED_EVIDENCE_READY\nREVIEW_DIR=%s\n' "$OUT/review"
STEP=judge
# Separate model, read-only. Do not automatically publish or turn its text into an approval.
(cd "$OUT/review"; timeout --kill-after=10s 25m codex exec --skip-git-repo-check --sandbox read-only 'Read SCOPE.md and perform the independent Judge review exactly within this directory. Do not inspect its parent or any original/private research repository. Return the review report in Japanese.') | tee "$OUT/judge.log"
STEP=review_required
exit 2
