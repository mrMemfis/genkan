#!/usr/bin/env bash
# genkan:summary=Prove genkan-keenetic-import syncs router devices idempotently: stable list on double run, rename and IP move update by MAC, manual bindings survive.
#
# Runs the real bin/genkan-keenetic-import against:
#   * a Keenetic RCI mock on a scratch port, whose device list is a JSON file
#     the suite rewrites between runs (that is how it plays "the parent
#     renamed a device on the router"), and
#   * a throwaway database of its own, created and dropped inside the run.
#
# What it proves, matching tickets/04-keenetic-import.md:
#   1. first import creates one unassigned row per registered device
#   2. running the command twice yields a stable list: same count, no
#      duplicates, nothing added on the second pass
#   3. a rename and an IP change on the router update the SAME row by MAC
#      (same id, new label, new reserved_ip) — no duplicate appears
#   4. a binding a parent made by hand (child_id set on the dashboard) is
#      not undone by a re-sync: the import never touches ownership
#   5. a forgotten device is not resurrected by the router's register
#
# IT NEVER TOUCHES THE HOUSEHOLD: scratch port, scratch database, mock data
# only. sudo not required. Needs docker, python3 and a running postgres
# container (PG_CONTAINER).
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
PG="${PG_CONTAINER:-postgres}"
DB="genkan_keenetic_import_test_$$"
PORT=$(( 27000 + $$ % 9000 ))
URL="http://127.0.0.1:$PORT"
USER="admin"; PASS="admin"
for _t in docker python3 curl; do command -v "$_t" >/dev/null || { echo "MISSING REQUIRED TOOL: $_t"; exit 1; }; done
case "$DB" in kids_network) echo "REFUSING: this suite must never run against the household database"; exit 1;; esac
pass=0; fail=0
ok(){  pass=$((pass+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad(){ fail=$((fail+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; }
check(){ # check <what> <expected> <actual>
  if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1: wanted [$2] in [$3]"; fi; }
WORK=$(mktemp -d)
MOCKPID=""
cleanup(){ [ -n "$MOCKPID" ] && { kill "$MOCKPID" 2>/dev/null; wait "$MOCKPID" 2>/dev/null; }
           docker exec -i "$PG" psql -U postgres -qc "DROP DATABASE IF EXISTS $DB;" >/dev/null 2>&1 </dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
psql(){ docker exec -i "$PG" psql -U postgres -d "$DB" -tAc "$1" 2>&1 </dev/null; }

echo "== a database of its own, the RCI mock on :$PORT =="
docker exec -i "$PG" psql -U postgres -qc "CREATE DATABASE $DB;" >/dev/null 2>&1 </dev/null || { echo "could not create $DB"; exit 1; }
out=$(bash "$R/config/db/load.sh" "$DB" "$PG" 2>&1) || { echo "$out" | tail -5; echo "schema load failed"; exit 1; }
ROLE=postgres
docker exec -i "$PG" psql -U postgres -d "$DB" -q -v ON_ERROR_STOP=1 < "$R/config/db/grants.sql" >/dev/null 2>&1 && ROLE=kids_agent
ok "schema loaded; the import runs as $ROLE"

# The mock's device list comes from a file (KEENETIC_MOCK_DEVICES), so the
# suite can rewrite it and restart the mock to play a router-side change.
cat > "$WORK/devices.json" <<'JSON'
[{"name":"laptop","mac":"02:42:ac:11:00:01","ip":"192.0.2.11","internet":"allow"},
 {"name":"phone","mac":"02:42:ac:11:00:02","ip":"192.0.2.12","internet":"deny"},
 {"name":"console","mac":"02:42:ac:11:00:03","ip":"192.0.2.13","internet":"allow"}]
JSON
mockup(){ KEENETIC_MOCK_PORT="$PORT" KEENETIC_MOCK_BIND=127.0.0.1 \
           KEENETIC_MOCK_DEVICES="$WORK/devices.json" \
           python3 "$R/tools/keenetic-rci-mock/mock.py" & MOCKPID=$!
  for _ in $(seq 1 30); do curl -sf "$URL/healthz" >/dev/null 2>&1 && return 0; sleep 0.2; done
  echo "mock did not come up"; exit 1; }
mockdown(){ [ -n "$MOCKPID" ] && { kill "$MOCKPID" 2>/dev/null; wait "$MOCKPID" 2>/dev/null; }; MOCKPID=""; }
mockup

import(){ PG_CONTAINER="$PG" GENKAN_DB="$DB" GENKAN_DB_ROLE="$ROLE" \
           KEENETIC_URL="$URL" KEENETIC_USER="$USER" KEENETIC_PASSWORD="$PASS" \
           bash "$R/bin/genkan-keenetic-import" 2>&1; }

echo "== 1. first import: one unassigned row per device =="
out=$(import); check "reports 3 imported" "total=3" "$out"
n=$(psql "SELECT count(*) FROM devices;"); check "3 rows in devices" "3" "$n"
n=$(psql "SELECT count(*) FROM devices WHERE child_id IS NULL;"); check "all unassigned" "3" "$n"
row=$(psql "SELECT label || ' ' || mac || ' ' || host(reserved_ip) FROM devices WHERE mac='02:42:ac:11:00:01';")
check "laptop row landed" "laptop 02:42:ac:11:00:01 192.0.2.11" "$row"

echo "== 2. second run: stable, no duplicates =="
out=$(import); check "reports 3 refreshed, 0 added" "total=3 added=0 refreshed=3" "$out"
n=$(psql "SELECT count(*) FROM devices;"); check "still 3 rows" "3" "$n"
n=$(psql "SELECT count(*) FROM (SELECT mac FROM devices GROUP BY mac HAVING count(*)>1) d;")
check "no duplicate MACs" "0" "$n"

echo "== 3. rename + IP move on the router update the SAME row by MAC =="
id_before=$(psql "SELECT id FROM devices WHERE mac='02:42:ac:11:00:01';")
mockdown
python3 - "$WORK/devices.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for dev in d:
    if dev["mac"] == "02:42:ac:11:00:01":
        dev["name"] = "laptop-moms"      # parent renamed it on the router
        dev["ip"] = "192.0.2.99"         # and it moved to a new reservation
json.dump(d, open(p, "w"))
PY
mockup
out=$(import); check "reports 0 added" "added=0" "$out"
row=$(psql "SELECT id || ' ' || label || ' ' || host(reserved_ip) FROM devices WHERE mac='02:42:ac:11:00:01';")
check "same id, new label and IP" "$id_before laptop-moms 192.0.2.99" "$row"
n=$(psql "SELECT count(*) FROM devices;"); check "still 3 rows, no dup" "3" "$n"

echo "== 4. a manual binding survives a re-sync =="
psql "INSERT INTO children(name) VALUES ('testkid');" >/dev/null
psql "UPDATE devices SET child_id=(SELECT id FROM children WHERE name='testkid') WHERE mac='02:42:ac:11:00:02';" >/dev/null
out=$(import); check "re-sync ran" "total=3" "$out"
n=$(psql "SELECT count(*) FROM devices WHERE child_id IS NOT NULL AND mac='02:42:ac:11:00:02';")
check "phone still bound to testkid" "1" "$n"

echo "== 5. a forgotten device stays forgotten =="
# Forget = what `genkan forget` does: delete the row AND write the tombstone.
psql "DELETE FROM devices WHERE mac='02:42:ac:11:00:03';" >/dev/null
psql "INSERT INTO forgotten_devices(mac) VALUES ('02:42:ac:11:00:03');" >/dev/null
mockdown
python3 - "$WORK/devices.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.append({"name":"newtab","mac":"02:42:ac:11:00:04","ip":"192.0.2.14","internet":"allow"})
json.dump(d, open(p, "w"))
PY
mockup
out=$(import); check "only the new device added" "added=1" "$out"
n=$(psql "SELECT count(*) FROM devices WHERE mac='02:42:ac:11:00:03';")
check "forgotten console not resurrected" "0" "$n"
n=$(psql "SELECT count(*) FROM devices WHERE mac='02:42:ac:11:00:04' AND child_id IS NULL;")
check "new device landed unassigned" "1" "$n"

echo
echo "keenetic-import-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
