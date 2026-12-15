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
SNAPSHOT="${2:-rl-expanded-v1}"
[[ "$EXPECTED" =~ ^[a-f0-9]{40}$ && "$SNAPSHOT" =~ ^[A-Za-z0-9_.-]{1,80}$ ]]
mkdir -p "$STATE/catalog"
RID="catalog-$(date -u +%Y%m%dT%H%M%SZ)-$$"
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
flock -n -x 9 || { echo 'BLOCKED: existing writer'; exit 75; }
cd "$ROOT"
[[ "$(git rev-parse --show-toplevel)" == "$ROOT" ]]
[[ "$(git branch --show-current)" == "$BRANCH" ]]
[[ "$(git remote get-url origin)" == "git@github.com:$REPO.git" || "$(git remote get-url origin)" == "https://github.com/$REPO.git" ]]
[[ "$(git rev-parse HEAD)" == "$EXPECTED" && -z "$(git status --porcelain --untracked-files=all)" ]]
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
STEP=environment
git worktree add --detach "$OUT/worktree" "$EXPECTED"
cd "$OUT/worktree"
timeout 8m uv lock --check
timeout 12m uv sync --locked
STEP=collect
# No authentication headers, weights, or remote code. SQLite remains outside Git.
timeout --kill-after=30s 70m uv run --locked --no-sync python - "$STATE/catalog/catalog.sqlite" "$SNAPSHOT" "$OUT" <<'PY'
import csv
import hashlib
import json
import sys
import time
from collections import Counter
from contextlib import closing
from pathlib import Path

from loto_rl.catalog import EXPANDED_FIRST, FIRST, CatalogError, Deferred, collect, connect, fetch, records, summary
from loto_rl.classify import classify


def run(db_path, snapshot, out, transport=fetch, clock=time.monotonic, sleep=time.sleep):
    last = None
    expanded = snapshot.startswith("rl-expanded-")
    initial_url = EXPANDED_FIRST if expanded else FIRST

    def paced(url, timeout):
        nonlocal last
        if last is not None:
            sleep(max(0.0, 1.0 - (clock() - last)))
        last = clock()
        return transport(url, timeout)

    state = "CATALOG_PARTIAL"
    reason = None
    with closing(connect(db_path)) as db:
        if expanded and not summary(db, "rl-public-v1")["complete"]:
            raise RuntimeError("Original catalog is incomplete")
        for _ in range(12):
            try:
                result = collect(db, snapshot, initial_url=initial_url, max_pages=100, budget=300, transport=paced)
            except Deferred as exc:
                reason = str(exc)
                break
            except CatalogError as exc:
                reason = str(exc)
                state = "CATALOG_FAILED"
                break
            print(json.dumps(result, sort_keys=True), flush=True)
            if result["complete"]:
                state = "CATALOG_COMPLETE"
                break
        result = summary(db, snapshot)
        if db.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise RuntimeError("SQLite integrity check failed")
        rows = records(db, snapshot)
        if len(rows) != result["records"]:
            raise RuntimeError("Record count mismatch")
        comparison = {}
        if expanded:
            original = {row[0] for row in db.execute("SELECT DISTINCT model_id FROM models WHERE snapshot=?", ("rl-public-v1",))}
            observed = {row["model_id"] for row in rows}
            pinned = {row["model_id"] for row in rows if row["revision"]}
            comparison = {"original_models": len(original), "overlap": len(original & observed), "newly_observed": len(observed - original), "original_not_observed": len(original - observed), "original_with_revision": len(original & pinned), "pinned_models": len(pinned), "comparison_complete": bool(result["complete"])}
        categories = Counter()
        hints = Counter()
        with (out / "metadata.jsonl").open("x", encoding="utf-8") as meta, (out / "screening.jsonl").open("x", encoding="utf-8") as screen:
            for row in rows:
                item = classify(row)
                if item["runtime_verified"]:
                    raise RuntimeError("Unexpected certification")
                categories[item["category"]] += 1
                hints.update(item["hints"])
                meta.write(json.dumps(row, sort_keys=True, ensure_ascii=False) + "\n")
                screen.write(json.dumps(item, sort_keys=True, ensure_ascii=False) + "\n")
        fields = ("model_id", "revision", "pipeline_tag", "library_name", "license", "downloads", "likes", "created_at", "last_modified", "gated", "metadata_hash", "retrieved_at", "snapshot_id")
        with (out / "metadata.csv").open("x", encoding="utf-8", newline="") as file:
            writer = csv.DictWriter(file, fieldnames=fields, extrasaction="ignore")
            writer.writeheader()
            # Spreadsheet formula protection; JSONL retains exact values.
            def csv_cell(value):
                if isinstance(value, str) and value.lstrip().startswith(("=", "+", "-", "@")):
                    return "'" + value
                return value
            writer.writerows({k: csv_cell(row.get(k)) for k in fields} for row in rows)
    report = {"reason": reason, "request_mode": "expanded" if expanded else "basic", "comparison": comparison, "missing_license": sum(not row["license"] for row in rows), "state": state, "snapshot": snapshot, "pages": result["pages"], "models": result["models"], "records": result["records"], "missing_revision": result["missing_revision"], "complete": bool(result["complete"]), "not_before": result["not_before"], "categories": dict(categories), "hints": dict(hints)}
    for name in ("metadata", "screening"):
        with (out / f"{name}.jsonl").open("rb") as file:
            report[name + "_sha256"] = hashlib.file_digest(file, "sha256").hexdigest()
    with (out / "metadata.csv").open("rb") as file:
        report["csv_sha256"] = hashlib.file_digest(file, "sha256").hexdigest()
    (out / "summary.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(report, sort_keys=True), flush=True)
    return report


if __name__ == "__main__":
    run(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
PY
STEP=evidence
mkdir -p docs/evidence
EVIDENCE="docs/evidence/$RID.md"
python3 - "$OUT/summary.json" "$EVIDENCE" "$EXPECTED" <<'PY'
import json
import sys
from pathlib import Path
r = json.loads(Path(sys.argv[1]).read_text())
lines = ["# Public RL catalog observation", "", f"Input commit: {sys.argv[3]} <!-- pragma: allowlist secret -->", "", "Metadata-only observation, not a runtime certification."]
for k in ("request_mode", "comparison", "missing_license", "reason", "state", "snapshot", "pages", "models", "records", "missing_revision", "complete", "not_before", "categories", "hints"):
    lines.append(f"- {k}: {r[k]}")
for k in ("metadata_sha256", "screening_sha256", "csv_sha256"):
    lines.append(f"- {k}: {r[k]} <!-- pragma: allowlist secret -->")
lines += ["", "Raw SQLite, JSONL and logs remain local. Independent review: PENDING."]
Path(sys.argv[2]).write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
git add -- "$EVIDENCE"
[[ "$(git diff --cached --name-only)" == "$EVIDENCE" ]]
[[ -z "$(git status --porcelain --untracked-files=all | grep -v '^A ' || true)" ]]
TREE="$(git write-tree)"
STEP=scan
mkdir "$OUT/controls" "$OUT/scan-tree"
printf '%s\n' '-----BEGIN '"PRIVATE KEY-----" > "$OUT/controls/positive.txt"
printf '%s\n' 'ordinary example text' > "$OUT/controls/negative.txt"
(cd "$OUT/controls"; "$SCANNER" scan --all-files positive.txt > "$OUT/positive.json"; "$SCANNER" scan --all-files negative.txt > "$OUT/negative.json")
git archive "$TREE" | tar -xf - -C "$OUT/scan-tree"
(cd "$OUT/scan-tree"; timeout 5m "$SCANNER" scan --all-files > "$OUT/scan.json")
python3 - "$OUT" <<'PY'
import json
import sys
from pathlib import Path
p = Path(sys.argv[1])
def count(name):
    return sum(len(v) for v in json.loads((p / name).read_text())["results"].values())
if count("positive.json") < 1 or count("negative.json") or count("scan.json"):
    raise SystemExit("BLOCKED: scanner gate")
print("SECRET_FINDINGS=0")
PY
STEP=delivery
gate
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
[[ -z "$(git diff --name-only)" ]]
git commit -m "research: record local RL catalog observation"
NEW="$(git rev-parse HEAD)"
[[ "$(git rev-parse HEAD^{tree})" == "$TREE" ]]
timeout 2m git push origin "HEAD:refs/heads/$BRANCH"
[[ "$(api "repos/$REPO/branches/$BRANCH" .commit.sha)" == "$NEW" ]]
[[ "$(api "repos/$REPO/branches/main" .commit.sha)" == "$MAIN" ]]
STEP=complete
STATUS="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$OUT/summary.json")"
printf 'STATUS=%s\nREMOTE_SHA=%s\nEVIDENCE=%s\n' "$STATUS" "$NEW" "$EVIDENCE"
case "$STATUS" in CATALOG_COMPLETE) exit 0;; CATALOG_PARTIAL) exit 75;; *) exit 1;; esac
