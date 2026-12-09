#!/usr/bin/env bash
# genkan:summary=End to end against the Keenetic mock: import a device, meter it from router traffic stats, block it at zero minutes, lift the block when time is earned back, with every enforcement step landing on the router policy.
#
# The ticket-05 vertical slice, proven against:
#   * a Keenetic RCI mock on a scratch port (tools/keenetic-rci-mock/), and
#   * a throwaway database of its own, created and dropped inside the run.
#
# The flow, matching tickets/05-mvp-flow.md:
#   1. genkan-keenetic-import pulls the router's devices into the devices
#      table; a parent binds one to a child (that binding is a manual act,
#      exactly as on the dashboard)
#   2. genkan-meter in keenetic mode takes its activity input from the
#      router's per-client traffic counters: the first tick is a baseline
#      and charges nobody, a device that moved real bytes is charged, an
#      idle device is not
#   3. at zero minutes the child is blocked out-of-time, and
#      genkan-keenetic-reconcile flips the router policy to deny
#   4. earning time back (the same set_by='earned-back' transition the
#      portal's quiz pass writes in credit()) lifts the block, and the
#      reconcile flips the policy back to allow: internet on
#   5. the reconcile is honest and conservative: idempotent, it never
#      touches a router device genkan has not imported, and it fails
#      loudly when the router is unreachable
#
# IT NEVER TOUCHES THE HOUSEHOLD: scratch port, scratch database, mock data
# only, and GENKAN_ENFORCER=keenetic throughout so no nft path is near it.
# sudo not required. Needs docker, python3, curl and a running postgres
# container (PG_CONTAINER).
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
PG="${PG_CONTAINER:-postgres}"
DB="genkan_keenetic_flow_test_$$"
PORT=$(( 28000 + $$ % 9000 ))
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
MOCKPID=""
cleanup(){ [ -n "$MOCKPID" ] && { kill "$MOCKPID" 2>/dev/null; wait "$MOCKPID" 2>/dev/null; }
           docker exec -i "$PG" psql -U postgres -qc "DROP DATABASE IF EXISTS $DB;" >/dev/null 2>&1 </dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
psql(){ docker exec -i "$PG" psql -U postgres -d "$DB" -tAc "$1" 2>&1 </dev/null; }

echo "== a database of its own, the RCI mock on :$PORT =="
docker exec -i "$PG" psql -U postgres -qc "CREATE DATABASE $DB;" >/dev/null 2>&1 </dev/null || { echo "could not create $DB"; exit 1; }
psql "ALTER DATABASE $DB SET timezone = 'Pacific/Auckland';" >/dev/null
out=$(bash "$R/config/db/load.sh" "$DB" "$PG" 2>&1) || { echo "$out" | tail -5; echo "schema load failed"; exit 1; }
ROLE=postgres
docker exec -i "$PG" psql -U postgres -d "$DB" -q -v ON_ERROR_STOP=1 < "$R/config/db/grants.sql" >/dev/null 2>&1 && ROLE=kids_agent
ok "schema loaded; everything below runs as $ROLE"

# Three fictional devices. The mock bumps the traffic counters of every
# device EXCEPT one named console, so the console is the built-in idle
# fixture. The tablet starts deny on the router and is never imported, so
# it stands for a device a parent manages by hand on the router.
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

# Every genkan piece under test gets the same keenetic-mode environment:
# the mock router, the throwaway database as kids_agent, a gateway container
# name that does not exist (so any nft path would fail loudly, not silently
# pass), a scratch state dir for the meter's traffic baseline, and a low
# activity threshold so the mock's small counters count as real use.
export PG_CONTAINER="$PG" GENKAN_DB="$DB" GENKAN_DB_ROLE="$ROLE" \
       GW_CONTAINER=genkan-test-no-such-container ADGUARD_PASS= \
       GENKAN_ENFORCER=keenetic KEENETIC_URL="$URL" \
       KEENETIC_USER=admin KEENETIC_PASSWORD=admin \
       GENKAN_STATE_DIR="$WORK/state" GENERAL_ACTIVE_BYTES=1000
export PATH="$R/bin:$PATH"   # the meter finds the kidnet shim here

G(){ bash "$R/bin/genkan" "$@" 2>&1; }
pol(){ ( . "$R/bin/genkan-keenetic-lib.sh"; keenetic_policy_get "$1" ); }
reconcile(){ bash "$R/bin/genkan-keenetic-reconcile" 2>&1; }

echo "== 1. import, then a parent binds devices to children =="
out=$(bash "$R/bin/genkan-keenetic-import" 2>&1); check "import reports 3 devices" "total=3" "$out"
psql "INSERT INTO children(name,age,kind,policy_tier,active) VALUES ('Ana',10,'child','standard',true),('Bea',8,'child','standard',true);" >/dev/null
A=$(psql "SELECT id FROM children WHERE name='Ana'"); B=$(psql "SELECT id FROM children WHERE name='Bea'")
psql "UPDATE devices SET child_id=$A WHERE mac='02:42:ac:11:00:01';" >/dev/null
psql "UPDATE devices SET child_id=$B WHERE mac='02:42:ac:11:00:03';" >/dev/null
psql "DELETE FROM devices WHERE mac='02:42:ac:11:00:09';" >/dev/null   # the tablet was never imported
iseq "laptop bound to Ana" "1" "$(psql "SELECT count(*) FROM devices WHERE mac='02:42:ac:11:00:01' AND child_id=$A;")"
iseq "tablet not in the devices table" "0" "$(psql "SELECT count(*) FROM devices WHERE mac='02:42:ac:11:00:09';")"

echo "== 2. the meter reads activity from router traffic stats =="
psql "INSERT INTO time_ledger(child_id,day,budget_min) VALUES ($A,CURRENT_DATE,2),($B,CURRENT_DATE,90);" >/dev/null
used(){ psql "SELECT used_min FROM time_ledger WHERE child_id=$1 AND day=CURRENT_DATE"; }
bash "$R/bin/genkan-meter" >/dev/null 2>&1
iseq "first tick is a baseline: Ana charged nothing" "0" "$(used "$A")"
iseq "first tick is a baseline: Bea charged nothing" "0" "$(used "$B")"
bash "$R/bin/genkan-meter" >/dev/null 2>&1
iseq "laptop moved real bytes: Ana charged a minute" "1" "$(used "$A")"
iseq "console sat idle: Bea charged nothing" "0" "$(used "$B")"

echo "== 3. out of time: the block lands on the router policy =="
bash "$R/bin/genkan-meter" >/dev/null 2>&1
iseq "Ana spent her last minute" "2" "$(used "$A")"
iseq "and is blocked, marked out-of-time" "true/out-of-time" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"
iseq "Bea is not blocked" "0" "$(psql "SELECT count(*) FROM category_state WHERE child_id=$B AND category='internet' AND blocked;")"
# Ticket 10: the block lands on the router at verb time, through
# genkan-enforce; the reconcile is the safety net that keeps it there,
# not the only writer.
iseq "the out-of-time block is already on the router" "deny" "$(pol 02:42:ac:11:00:01)"
out=$(reconcile); check "reconcile finds it already right" "0 flipped" "$out"
iseq "laptop policy is now deny on the router" "deny" "$(pol 02:42:ac:11:00:01)"
iseq "console untouched" "allow" "$(pol 02:42:ac:11:00:03)"
iseq "the hand-managed tablet keeps its own policy" "deny" "$(pol 02:42:ac:11:00:09)"
out=$(reconcile); check "a second run changes nothing" "0 flipped" "$out"

echo "== 4. time earned back: the policy flips to internet-on =="
# `genkan earn` writes the same set_by='earned-back' lift the portal's quiz
# pass writes in credit(); the portal suite proves the portal side.
out=$(G earn Ana 30); check "earn credits 30 minutes" "+30 min" "$out"
iseq "the out-of-time block lifted, marked earned-back" "false/earned-back" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"
# reopen() lifts the out-of-time row; the router follows at verb time too.
iseq "the router already says allow again" "allow" "$(pol 02:42:ac:11:00:01)"
out=$(reconcile); check "reconcile finds it already right" "0 flipped" "$out"
iseq "laptop policy is internet-on again" "allow" "$(pol 02:42:ac:11:00:01)"
iseq "the tablet still keeps its own policy" "deny" "$(pol 02:42:ac:11:00:09)"

echo "== 5. any category_state block reconciles, not just out-of-time =="
G off Bea >/dev/null
iseq "a parent's off is recorded" "true/agent" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$B AND category='internet';")"
reconcile >/dev/null
iseq "and the console is denied on the router" "deny" "$(pol 02:42:ac:11:00:03)"
G on Bea >/dev/null
reconcile >/dev/null
iseq "a parent's on brings it back" "allow" "$(pol 02:42:ac:11:00:03)"

echo "== 6. the reconcile fails loudly when the router is gone =="
mockdown
if reconcile >/dev/null 2>&1; then bad "reconcile succeeded with no router"; else ok "reconcile exits non-zero with no router"; fi
mockup
iseq "and the policies it could not read are untouched" "allow" "$(pol 02:42:ac:11:00:01)"

echo
echo "keenetic-flow-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
