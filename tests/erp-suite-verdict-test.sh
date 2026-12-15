#!/usr/bin/env bash
# Proves the erp-suite verdict cannot lie, that the certificate carries the four fields it is
# worthless without, and that the credential guard catches the opposite-direction break.
#
# The disease this guards against is real and happened twice:
#   2026-12-15  a9ea574 stripped DB_* from phpunit's env to fix mysql's empty password and
#               broke mariadb instead: 8/8 shards exited 2 in 9.2s, wrote no tables, and the
#               report still printed a verdict ("3468 tests, 3136 errors").
# Needs only bash + python3. Run from anywhere:  bash tests/erp-suite-verdict-test.sh
set -u
cd "$(dirname "$0")/.." || exit 1
WF=.github/workflows/erp-suite.yml
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
FAILED=0

say() { printf '%s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*"; FAILED=$((FAILED+1)); }

[ -f "$WF" ] || { say "FAIL: $WF not found"; exit 1; }

# ---- extract the report step's python (no yaml dependency) -------------------------------------
python3 - "$WF" > "$TMP/report.py" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read().splitlines()
step = [n for n, l in enumerate(src) if l.strip() == "- name: Report the numbers"]
if not step:
    sys.exit("report step not found")
start = next((n for n in range(step[0], len(src)) if src[n].strip() == "python3 - <<'PY'"), None)
if start is None:
    sys.exit("python heredoc not found in the report step")
end = next((n for n in range(start + 1, len(src)) if src[n].strip() == "PY"), None)
if end is None:
    sys.exit("python heredoc not terminated")
body = [l for l in src[start + 1:end]]
indent = min((len(l) - len(l.lstrip()) for l in body if l.strip()), default=0)
print("\n".join(l[indent:] for l in body))
PY
[ -s "$TMP/report.py" ] || { say "FAIL: could not extract the report step"; exit 1; }

# ---- extract the credential guard from the shard step -----------------------------------------
python3 - "$WF" > "$TMP/guard.sh" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read().splitlines()
start = next((n for n, l in enumerate(src) if "Guard the credential expression itself" in l), None)
if start is None:
    sys.exit("credential guard not found")
end = next((n for n in range(start, len(src)) if "new PDO(" in src[n]), None)
if end is None:
    sys.exit("guard end not found")
body = [l for l in src[start:end] if l.strip()]
indent = min(len(l) - len(l.lstrip()) for l in body)
print("\n".join(l[indent:] for l in body))
PY
bash -n "$TMP/guard.sh" || bad "the credential guard does not parse as shell"

# ---- extract the publish step's guard (everything before it touches git) ----------------------
python3 - "$WF" > "$TMP/publish.sh" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read().splitlines()
step = [n for n, l in enumerate(src) if l.strip() == "- name: Publish the certificate"]
if not step:
    sys.exit("publish step not found")
start = next((n for n in range(step[0], len(src)) if src[n].strip() == "run: |"), None)
if start is None:
    sys.exit("run block not found in the publish step")
body = []
for n in range(start + 1, len(src)):
    if src[n].strip().startswith("rm -rf /tmp/certs"):
        break
    body.append(src[n])
indent = min(len(l) - len(l.lstrip()) for l in body if l.strip())
print("\n".join(l[indent:] for l in body if l.strip()))
PY
bash -n "$TMP/publish.sh" || bad "the publish guard does not parse as shell"

# ---- junit stub: N shards, one optional <failure> ----------------------------------------------
mkjunit() { # $1 index  $2 1 to add a failure
  python3 - "$1" "$2" <<'PY'
import sys
i, fail = int(sys.argv[1]), sys.argv[2] == "1"
case = '<testcase name="a" class="A" time="1"/>'
if fail:
    case += '<testcase name="test_memo" class="PermissionSyncApplyTest" time="1"><failure type="X">boom</failure></testcase>'
open("/tmp/junit-%d.xml" % i, "w").write(
    '<?xml version="1.0"?><testsuites><testsuite name="s" tests="400" assertions="8000" '
    'failures="0" errors="0" time="100">%s</testsuite></testsuites>' % case)
PY
}

verdict_of() { # $1 shards  $2 failing shard index or -1  $3 unfinished  $4 db_tables_min
  local i
  rm -f /tmp/junit-*.xml
  for i in $(seq 0 $(($1 - 1))); do
    if [ "$i" = "$2" ]; then mkjunit "$i" 1; else mkjunit "$i" 0; fi
  done
  printf '%s\n' "$3" > /tmp/unfinished.count
  printf '%s\n' "$4" > /tmp/db_tables.min
  ( cd "$TMP" && mkdir -p state && COMMIT_SHA=6f32b525 HEAD_SHA=6f32b525 REF=fix/permission-catalog-memo \
      python3 "$TMP/report.py" 2>&1 | sed -n 's/^verdict: //p' | tail -1 )
}

expect() { # $1 want  $2 got  $3 label
  if [ "$1" = "$2" ]; then say "  ok   $3 -> $2"; else bad "$3: wanted $1, got $2"; fi
}

say "verdict states:"
expect PASS      "$(verdict_of 8 -1 0 162)" "8 shards, a schema, no failures"
expect FAIL      "$(verdict_of 8 2  0 162)" "one real failure"
expect "NO RESULT" "$(verdict_of 8 -1 8 162)" "all shards rc=2 (unfinished)"
expect "NO RESULT" "$(verdict_of 8 -1 0 0)"   "shards wrote no tables"
expect "NO RESULT" "$(verdict_of 7 -1 0 162)" "a shard never reported"

say "credential guard:"
run_guard() { # $1 engine  $2 password  $3 expected exit
  ( export DB_ENGINE="$1" DB_PASSWORD="$2"; bash "$TMP/guard.sh" >/dev/null 2>&1; exit $? )
  local rc=$?
  if [ "$rc" = "$3" ]; then say "  ok   engine=$1 password=${2:+set} -> exit $rc"
  else bad "engine=$1 password=${2:+set}: wanted exit $3, got $rc"; fi
}
run_guard mysql "" 0
run_guard mariadb "root" 0
run_guard mysql "root" 1
run_guard mariadb "" 1

say "certificate:"
CERT_SHA=6f32b5257879290545d55e35643c53eab0a6cd22
mkdir -p "$TMP/cert/state"
cert_case() { # $1 want exit  $2 line  $3 label
  printf '%s\n' "$2" > "$TMP/cert/state/certificate"
  ( cd "$TMP/cert" && bash "$TMP/publish.sh" >/dev/null 2>&1 )
  local rc=$?
  if [ "$rc" = "$1" ]; then say "  ok   $3 -> exit $rc"; else bad "$3: wanted exit $1, got $rc"; fi
}
cert_case 0 "result=PASS commit=$CERT_SHA engine=mariadb shards_done=8/8 db_tables=162 run_id=1" "all four fields"
cert_case 0 "result=FAIL commit=$CERT_SHA engine=mysql shards_done=8/8 db_tables=157 run_id=1"   "a real FAIL is certified too"
cert_case 1 "result=PASS commit=$CERT_SHA shards_done=8/8 db_tables=162"                         "no engine"
cert_case 1 "result=PASS commit=$CERT_SHA engine=mariadb shards_done=7/8 db_tables=162"         "a missing shard"
cert_case 1 "result=PASS commit=$CERT_SHA engine=mariadb shards_done=8/8 db_tables=0"           "an empty schema"
cert_case 1 "result=PASS commit=$CERT_SHA engine=mariadb shards_done=8/8"                       "no db_tables"
cert_case 1 "result=PASS commit=6f32b52 engine=mariadb shards_done=8/8 db_tables=162"           "a short sha"
rm -f "$TMP/cert/state/certificate"
( cd "$TMP/cert" && bash "$TMP/publish.sh" >/dev/null 2>&1 )
[ $? -eq 0 ] && say "  ok   nothing to publish when the verdict is not PASS or FAIL" \
  || bad "publish step failed when there is no certificate"

# The report step must put the four fields on ONE line, and only for PASS or FAIL.
rm -rf "$TMP/state"; mkdir -p "$TMP/state"
rm -f /tmp/junit-*.xml
for i in 0 1 2 3 4 5 6 7; do mkjunit "$i" 0; done
printf '0\n' > /tmp/unfinished.count
printf '162\n' > /tmp/db_tables.min
( cd "$TMP" && COMMIT_SHA=$CERT_SHA HEAD_SHA=$CERT_SHA REF=fix/permission-catalog-memo DB_ENGINE=mariadb \
    GITHUB_RUN_ID=1 GITHUB_REPOSITORY=elqady98/kestrel-bay-7314 python3 "$TMP/report.py" >/dev/null 2>&1 )
LINE=$(head -1 "$TMP/state/certificate" 2>/dev/null)
for want in "commit=$CERT_SHA" "engine=mariadb" "shards_done=8/8" "db_tables=162" "run_id=1"; do
  case "$LINE" in *"$want"*) say "  ok   certificate line has $want" ;; *) bad "certificate line is missing $want: $LINE" ;; esac
done
rm -f "$TMP/state/certificate"
printf '0\n' > /tmp/unfinished.count
printf '0\n' > /tmp/db_tables.min
( cd "$TMP" && COMMIT_SHA=$CERT_SHA HEAD_SHA=$CERT_SHA REF=fix/permission-catalog-memo DB_ENGINE=mariadb \
    GITHUB_RUN_ID=1 GITHUB_REPOSITORY=elqady98/kestrel-bay-7314 python3 "$TMP/report.py" >/dev/null 2>&1 )
[ -f "$TMP/state/certificate" ] && bad "a NO RESULT round wrote a certificate" \
  || say "  ok   NO RESULT writes no certificate"

say ""
if [ "$FAILED" -eq 0 ]; then say "ERP SUITE VERDICT: ALL CASES HOLD"; exit 0; fi
say "ERP SUITE VERDICT: $FAILED CASE(S) BROKEN"; exit 1
