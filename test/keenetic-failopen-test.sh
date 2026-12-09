#!/usr/bin/env bash
# genkan:summary=Prove ticket 06 against the Keenetic mock: kill the router mid-meter and the parent is notified once, nothing wedges, retries back off, and a restarted router is caught up in both directions.
#
# The ticket-06 fail-open contract, proven end to end:
#   * killing the mock while the meter runs charges nobody, changes no
#     desired state, and raises ONE warn alert through the existing notify
#     contour (the alerts table, delivered for real by genkan-notify to a
#     local webhook sink this suite starts and stops itself)
#   * the reconcile fails open: non-zero on the first failed attempt, then
#     skips attempts while its backoff has not run out, and never flips a
#     policy it could not read
#   * a block or unblock asked for while the router is down is NOT lost:
#     when the mock comes back the reconcile applies the database's word in
#     both directions, raises one "router is back" alert, and the meter
#     resumes charging from its last honest baseline
#
# IT NEVER TOUCHES THE HOUSEHOLD: scratch ports, a throwaway database created
# and dropped inside the run, mock data only, and GENKAN_ENFORCER=keenetic
# throughout so no nft path is near it. sudo not required. Needs docker,
# python3, curl and a running postgres container (PG_CONTAINER).
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
PG="${PG_CONTAINER:-postgres}"
DB="genkan_keenetic_failopen_test_$$"
PORT=$(( 29000 + $$ % 9000 ))
SINKPORT=$(( PORT + 1 ))
URL="http://127.0.0.1:$PORT"
for _t in docker python3 curl; do command -v "$_t" >/dev/null || { echo "MISSING REQUIRED TOOL: $_t"; exit 1; }; done
case "$DB" in kids_network) echo "REFUSING: this suite must never run against the household database"; exit 1;; esac
pass=0; fail=0
ok(){  pass=$((pass+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad(){ fail=$((fail+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; }
check(){ # check <what> <expected> <actual>
  if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1: wanted [$2] in [$3]"; fi; }
iseq(){ # iseq <what> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: wanted [$2], got [$3]"; fi; }
WORK=$(mktemp -d); mkdir -p "$WORK/state"
MOCKPID=""; SINKPID=""
cleanup(){ [ -n "$MOCKPID" ] && { kill "$MOCKPID" 2>/dev/null; wait "$MOCKPID" 2>/dev/null; }
           [ -n "$SINKPID" ] && { kill "$SINKPID" 2>/dev/null; wait "$SINKPID" 2>/dev/null; }
           docker exec -i "$PG" psql -U postgres -qc "DROP DATABASE IF EXISTS $DB;" >/dev/null 2>&1 </dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
psql(){ docker exec -i "$PG" psql -U postgres -d "$DB" -tAc "$1" 2>&1 </dev/null; }

echo "== a database of its own, the RCI mock on :$PORT, a notify sink on :$SINKPORT =="
docker exec -i "$PG" psql -U postgres -qc "CREATE DATABASE $DB;" >/dev/null 2>&1 </dev/null || { echo "could not create $DB"; exit 1; }
psql "ALTER DATABASE $DB SET timezone = 'Pacific/Auckland';" >/dev/null
out=$(bash "$R/config/db/load.sh" "$DB" "$PG" 2>&1) || { echo "$out" | tail -5; echo "schema load failed"; exit 1; }
ROLE=postgres
docker exec -i "$PG" psql -U postgres -d "$DB" -q -v ON_ERROR_STOP=1 < "$R/config/db/grants.sql" >/dev/null 2>&1 && ROLE=kids_agent
ok "schema loaded; everything below runs as $ROLE"

# A stand-in for the parent's phone route: one local HTTP listener that
# records every POST genkan-notify makes, the same shape notify-test.sh uses.
cat > "$WORK/sink.py" <<'PY'
import sys, json
from http.server import BaseHTTPRequestHandler, HTTPServer
LOG = sys.argv[2]
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n).decode("utf-8", "replace")
        with open(LOG, "a") as f:
            f.write(json.dumps({"title": self.headers.get("Title"), "body": body}) + "\n")
        self.send_response(200); self.send_header("content-length", "2"); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$WORK/sink.py" "$SINKPORT" "$WORK/sink.log" >/dev/null 2>&1 & SINKPID=$!
for _ in $(seq 1 30); do curl -sf -o /dev/null "http://127.0.0.1:$SINKPORT/" 2>/dev/null && break; sleep 0.2; done
kill -0 "$SINKPID" 2>/dev/null || { echo "notify sink did not come up"; exit 1; }

cat > "$WORK/devices.json" <<'JSON'
[{"name":"laptop","mac":"02:42:ac:11:00:01","ip":"192.0.2.11","internet":"allow"},
 {"name":"console","mac":"02:42:ac:11:00:03","ip":"192.0.2.13","internet":"allow"},
 {"name":"tablet","mac":"02:42:ac:11:00:09","ip":"192.0.2.19","internet":"deny"}]
JSON
mockup(){ KEENETIC_MOCK_PORT="$PORT" KEENETIC_MOCK_BIND=127.0.0.1 \
           KEENETIC_MOCK_DEVICES="$WORK/devices.json" \
           python3 "$R/tools/keenetic-rci-mock/mock.py" & MOCKPID=$!
  for _ in $(seq 1 30); do curl -sf "$URL/healthz" >/dev/null 2>&1 && return 0; sleep 0.2; done
  echo "mock did not come up"; exit 1; }
mockdown(){ [ -n "$MOCKPID" ] && { kill "$MOCKPID" 2>/dev/null; wait "$MOCKPID" 2>/dev/null; }; MOCKPID=""; }
mockup

# Short backoff so the suite can watch retries happen: first wait 5s, cap 8s.
export PG_CONTAINER="$PG" GENKAN_DB="$DB" GENKAN_DB_ROLE="$ROLE" \
       GW_CONTAINER=genkan-test-no-such-container ADGUARD_PASS= \
       GENKAN_ENFORCER=keenetic KEENETIC_URL="$URL" \
       KEENETIC_USER=admin KEENETIC_PASSWORD=admin \
       GENKAN_STATE_DIR="$WORK/state" GENERAL_ACTIVE_BYTES=1000 \
       KEENETIC_BACKOFF_BASE=5 KEENETIC_BACKOFF_MAX=8
export PATH="$R/bin:$PATH"

G(){ bash "$R/bin/genkan" "$@" 2>&1; }
pol(){ ( . "$R/bin/genkan-keenetic-lib.sh"; keenetic_policy_get "$1" ); }
reconcile(){ bash "$R/bin/genkan-keenetic-reconcile" 2>&1; }
notify(){ GENKAN_DB="$DB" GENKAN_DB_ROLE="$ROLE" PG_CONTAINER="$PG" bash "$R/bin/genkan-notify" "$@" 2>&1; }
alerts(){ psql "SELECT severity||'/'||category FROM alerts WHERE category LIKE 'router-%' ORDER BY id"; }

echo "== 1. a working house: import, bind, meter to zero, block on the router =="
out=$(bash "$R/bin/genkan-keenetic-import" 2>&1); check "import reports 3 devices" "total=3" "$out"
psql "INSERT INTO children(name,age,kind,policy_tier,active) VALUES ('Ana',10,'child','standard',true),('Bea',8,'child','standard',true);" >/dev/null
A=$(psql "SELECT id FROM children WHERE name='Ana'"); B=$(psql "SELECT id FROM children WHERE name='Bea'")
psql "UPDATE devices SET child_id=$A WHERE mac='02:42:ac:11:00:01';" >/dev/null
psql "UPDATE devices SET child_id=$B WHERE mac='02:42:ac:11:00:03';" >/dev/null
psql "DELETE FROM devices WHERE mac='02:42:ac:11:00:09';" >/dev/null   # the tablet stays hand-managed
psql "INSERT INTO time_ledger(child_id,day,budget_min) VALUES ($A,CURRENT_DATE,2),($B,CURRENT_DATE,90);" >/dev/null
bash "$R/bin/genkan-meter" >/dev/null 2>&1   # baseline tick
bash "$R/bin/genkan-meter" >/dev/null 2>&1   # laptop moves bytes: one minute
bash "$R/bin/genkan-meter" >/dev/null 2>&1   # second minute: Ana is out of time
iseq "Ana is blocked out-of-time" "true/out-of-time" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"
# Ticket 10 made internet() enforce through the seam the moment the meter
# cuts: the laptop was denied on the router when the out-of-time block
# landed, not on the next reconcile pass. So the reconcile's job here is
# to find nothing left to do and say so.
iseq "the meter's cut already reached the router" "deny" "$(pol 02:42:ac:11:00:01)"
out=$(reconcile); check "the reconcile sees the cut already in place" "0 flipped, 2 already right" "$out"
iseq "laptop policy is still deny" "deny" "$(pol 02:42:ac:11:00:01)"
iseq "no outage alerts while the router is healthy" "" "$(alerts)"

echo "== 2. kill the mock while the meter runs: fail open, one alert, nothing wedges =="
mockdown
# Make any stale activity stamp too old to charge, so a charge now could only
# come from the dead router.
psql "UPDATE devices SET active_at = now() - interval '10 minutes';" >/dev/null
used_before=$(psql "SELECT coalesce(sum(used_min),0) FROM time_ledger WHERE day=CURRENT_DATE")
if bash "$R/bin/genkan-meter" >/dev/null 2>&1; then ok "the meter exits cleanly with the router dead"; else bad "the meter wedged with the router dead"; fi
bash "$R/bin/genkan-meter" >/dev/null 2>&1
iseq "the meter charged nobody" "$used_before" "$(psql "SELECT coalesce(sum(used_min),0) FROM time_ledger WHERE day=CURRENT_DATE")"
iseq "Ana's desired state is untouched" "true/out-of-time" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"
iseq "one warn alert for the outage, not one per tick" "warn/router-down" "$(alerts)"
if reconcile >/dev/null 2>&1; then bad "reconcile succeeded with no router"; else ok "reconcile fails loudly on the first dead attempt"; fi
iseq "the alert is still one row after the reconcile failure" "warn/router-down" "$(alerts)"
[ -e "$WORK/state/keenetic-backoff" ] && ok "a backoff was recorded" || bad "no backoff was recorded"

echo "== 3. retries back off instead of hammering a dead router =="
out=$(reconcile); rc=$?
check "a run inside the backoff skips the attempt" "retry backoff" "$out"
iseq "and exits 0, because the outage is already reported" "0" "$rc"
sleep 6
if reconcile >/dev/null 2>&1; then bad "the backed-off retry succeeded with no router"; else ok "after the wait the reconcile tries again and fails loudly"; fi
iseq "the failure count grew" "2" "$(awk '{print $1}' "$WORK/state/keenetic-backoff")"

echo "== 4. while the router is down a parent can still change their mind =="
G on Ana >/dev/null
iseq "the unblock is recorded in the database" "false/agent" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"
G off Bea >/dev/null
iseq "the block is recorded in the database" "true/agent" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$B AND category='internet';")"

echo "== 5. the parent hears about it through the existing notify contour =="
notify add webhook hookroute --target "http://127.0.0.1:$SINKPORT/hook" >/dev/null 2>&1
notify run >/dev/null
body=$(cat "$WORK/sink.log" 2>/dev/null)
check "the sink got a POST" "router" "$body"
check "worded from notify_wording, not invented here" "the kids router is not answering" "$body"
notify run >/dev/null
iseq "a second run sends nothing twice" "1" "$(wc -l < "$WORK/sink.log" | tr -d ' ')"

echo "== 6. restart the mock: clean recovery, both directions, no stuck block =="
# A real router keeps its policies across a reboot, so the mock comes back
# with the laptop still deny: exactly the state the outage froze.
cat > "$WORK/devices.json" <<'JSON'
[{"name":"laptop","mac":"02:42:ac:11:00:01","ip":"192.0.2.11","internet":"deny"},
 {"name":"console","mac":"02:42:ac:11:00:03","ip":"192.0.2.13","internet":"allow"},
 {"name":"tablet","mac":"02:42:ac:11:00:09","ip":"192.0.2.19","internet":"deny"}]
JSON
mockup
sleep 9   # let the backoff from the second failure run out (capped at 8s)
out=$(reconcile); check "the reconcile runs again and flips both waiting changes" "2 flipped" "$out"
iseq "the laptop is unblocked on the router (the parent's on was not lost)" "allow" "$(pol 02:42:ac:11:00:01)"
iseq "the console is blocked on the router (the parent's off was not lost)" "deny" "$(pol 02:42:ac:11:00:03)"
iseq "the hand-managed tablet is still left alone" "deny" "$(pol 02:42:ac:11:00:09)"
[ -e "$WORK/state/keenetic-backoff" ] && bad "the backoff file survived recovery" || ok "the backoff is cleared"
[ -e "$WORK/state/keenetic-router-down" ] && bad "the outage flag survived recovery" || ok "the outage flag is cleared"
iseq "one recovery alert was raised" "warn/router-down
warn/router-up" "$(alerts)"
out=$(reconcile); check "the next run is the ordinary steady state" "0 flipped" "$out"

echo "== 7. the meter resumes from its last honest baseline =="
G earn Ana 30 >/dev/null   # headroom, so a fresh charge is visible as used minutes
before=$(psql "SELECT used_min FROM time_ledger WHERE child_id=$A AND day=CURRENT_DATE")
bash "$R/bin/genkan-meter" >/dev/null 2>&1   # counters moved while down: one honest diff
bash "$R/bin/genkan-meter" >/dev/null 2>&1
after=$(psql "SELECT used_min FROM time_ledger WHERE child_id=$A AND day=CURRENT_DATE")
if [ "$after" -gt "$before" ]; then ok "Ana is being metered again ($before -> $after)"; else bad "the meter did not resume ($before -> $after)"; fi
notify run >/dev/null
# The route's 45s minimum gap between ordinary messages (min_gap_sec, the
# contour's own anti-buzz rule) is holding the recovery message after the
# outage message above; backdate the log so the gap has passed, as it will
# have by the time a real outage ends.
psql "UPDATE notify_log SET ts = now() - interval '5 minutes';" >/dev/null
notify run >/dev/null
check "the parent also hears the router is back" "the kids router is back" "$(tail -1 "$WORK/sink.log")"

echo
echo "keenetic-failopen-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
