#!/usr/bin/env bash
# genkan:summary=Container end-to-end of the MVP path: mock router, postgres and the enforcer agent each in their own throwaway container; import a device, meter it to time-out, watch the block land as a router policy deny, complete the earn-back, watch the policy set back to allow, and assert the actual RCI call sequence from the mock's request log.
#
# The ticket-08 harness. Where keenetic-flow-test proves the flow with the
# mock and the database as host processes, this suite runs the whole MVP
# stack the way a Keenetic household would meet it: in containers.
#
#   * genkan-e2e-db-$$     postgres:16, no published port, its own database
#   * genkan-e2e-mock-$$   the Keenetic RCI mock (tools/keenetic-rci-mock/),
#                          with KEENETIC_MOCK_REQUEST_LOG on so every /auth
#                          and /rci/ call is recorded
#   * genkan-e2e-agent-$$  the dev-agent image (tools/dev-agent/): the genkan
#                          CLI on PATH, GENKAN_ENFORCER=keenetic, the docker
#                          socket so the CLI reaches the database with docker
#                          exec exactly as on a host
#
# The scenario, matching tickets/08-e2e-test.md:
#   1. import the router's devices, a parent binds them to children
#   2. the meter charges from router traffic counters to time-out
#   3. the out-of-time block lands on the router as a policy deny
#   4. time earned back (the same set_by='earned-back' transition the
#      portal's quiz pass writes in credit(); the portal side is proven by
#      portal-test) sets the policy back to allow
#   5. the mock's request log is asserted as a SEQUENCE, not just a final
#      state: auth comes first, every rci call sits behind a successful
#      login, and the policy writes are exactly deny then allow
#
# IT NEVER TOUCHES THE HOUSEHOLD: per-run container names, a per-run docker
# network, a per-run database, mock data only. sudo not required. Needs
# docker and python3.
set -u
R="$(cd "$(dirname "$0")/.." && pwd)"
for _t in docker python3; do command -v "$_t" >/dev/null || { echo "MISSING REQUIRED TOOL: $_t"; exit 1; }; done
DB="genkan_e2e_$$"
DBC="genkan-e2e-db-$$"; MOCK="genkan-e2e-mock-$$"; AGENT="genkan-e2e-agent-$$"
NET="genkan-e2e-net-$$"
PORT=$(( 29000 + $$ % 9000 ))
URL="http://127.0.0.1:$PORT"
case "$DB" in kids_network) echo "REFUSING: this suite must never run against the household database"; exit 1;; esac
pass=0; fail=0
ok(){  pass=$((pass+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad(){ fail=$((fail+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; }
check(){ # check <what> <expected> <actual>
  if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1: wanted [$2] in [$3]"; fi; }
iseq(){ # iseq <what> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: wanted [$2], got [$3]"; fi; }
WORK=$(mktemp -d)
cleanup(){
  docker rm -f "$AGENT" "$MOCK" "$DBC" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
psql(){ docker exec -i "$DBC" psql -U postgres -d "$DB" -tAc "$1" 2>&1 </dev/null; }

echo "== the stack: postgres, the mock router and the agent, one container each =="
docker image inspect genkan-keenetic-rci-mock:latest >/dev/null 2>&1 \
  || docker build -q -t genkan-keenetic-rci-mock:latest "$R/tools/keenetic-rci-mock" >/dev/null \
  || { echo "could not build the mock image"; exit 1; }
docker image inspect genkan-dev-agent:latest >/dev/null 2>&1 \
  || docker build -q -t genkan-dev-agent:latest "$R/tools/dev-agent" >/dev/null \
  || { echo "could not build the dev-agent image"; exit 1; }
docker network create "$NET" >/dev/null || { echo "could not create $NET"; exit 1; }

docker run -d --name "$DBC" --network "$NET" -e POSTGRES_PASSWORD=e2e postgres:16 >/dev/null \
  || { echo "could not start $DBC"; exit 1; }
ready=""
for _ in $(seq 1 60); do
  docker exec "$DBC" pg_isready -U postgres >/dev/null 2>&1 && { ready=1; break; }; sleep 1
done
[ -n "$ready" ] && ok "postgres container answers" || { bad "postgres container never came up"; exit 1; }

# Two fictional devices. The mock bumps the traffic counters of every device
# EXCEPT one named console, so the console is the built-in idle fixture.
cat > "$WORK/devices.json" <<'JSON'
[{"name":"laptop","mac":"02:42:ac:11:00:01","ip":"192.0.2.11","internet":"allow"},
 {"name":"console","mac":"02:42:ac:11:00:03","ip":"192.0.2.13","internet":"allow"}]
JSON
docker run -d --name "$MOCK" --network "$NET" -p "127.0.0.1:$PORT:8080" \
  -v "$WORK:/e2e" -e KEENETIC_MOCK_DEVICES=/e2e/devices.json \
  -e KEENETIC_MOCK_REQUEST_LOG=/e2e/requests.jsonl \
  genkan-keenetic-rci-mock:latest >/dev/null || { echo "could not start $MOCK"; exit 1; }
up=""
for _ in $(seq 1 30); do curl -sf "$URL/healthz" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
[ -n "$up" ] && ok "mock router container answers on :$PORT" || { bad "mock never came up"; exit 1; }

docker run -d --name "$AGENT" --network "$NET" \
  -v "$R:/repo:ro" -v /var/run/docker.sock:/var/run/docker.sock \
  -e PATH=/repo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  -e PG_CONTAINER="$DBC" -e GENKAN_DB="$DB" -e GENKAN_DB_ROLE=kids_agent \
  -e GW_CONTAINER=genkan-test-no-such-container -e ADGUARD_PASS= \
  -e GENKAN_ENFORCER=keenetic -e KEENETIC_URL="http://$MOCK:8080" \
  -e KEENETIC_USER=admin -e KEENETIC_PASSWORD=admin \
  -e GENKAN_STATE_DIR=/tmp/e2e-state -e GENERAL_ACTIVE_BYTES=1000 \
  genkan-dev-agent:latest >/dev/null || { echo "could not start $AGENT"; exit 1; }
iseq "agent container runs the genkan CLI" "genkan" \
     "$(docker exec "$AGENT" bash -c 'command -v genkan' 2>/dev/null | xargs basename 2>/dev/null)"

# The schema loads from the host through load.sh (docker exec into the db
# container, exactly as every other suite loads it), then the least-privilege
# role, so everything below runs as kids_agent like the real units do.
docker exec -i "$DBC" psql -U postgres -qc "CREATE DATABASE $DB;" >/dev/null 2>&1 </dev/null \
  || { echo "could not create $DB"; exit 1; }
psql "ALTER DATABASE $DB SET timezone = 'Pacific/Auckland';" >/dev/null
out=$(bash "$R/config/db/load.sh" "$DB" "$DBC" 2>&1) || { echo "$out" | tail -5; echo "schema load failed"; exit 1; }
ROLE=postgres
docker exec -i "$DBC" psql -U postgres -d "$DB" -q -v ON_ERROR_STOP=1 < "$R/config/db/grants.sql" >/dev/null 2>&1 && ROLE=kids_agent
docker exec "$AGENT" bash -c "mkdir -p /tmp/e2e-state" 
ok "schema loaded; everything below runs as $ROLE (agent env says $ROLE)"
[ "$ROLE" = kids_agent ] || { bad "grants.sql did not give kids_agent"; }

G(){ docker exec "$AGENT" genkan "$@" 2>&1; }
pol(){ docker exec "$AGENT" bash -c '. /repo/bin/genkan-keenetic-lib.sh; keenetic_policy_get "$1"' _ "$1" 2>&1; }
reconcile(){ docker exec "$AGENT" genkan-keenetic-reconcile 2>&1; }
meter(){ docker exec "$AGENT" genkan-meter >/dev/null 2>&1; }

echo "== 1. import, then a parent binds devices to children =="
out=$(docker exec "$AGENT" genkan-keenetic-import 2>&1); check "import reports 2 devices" "total=2" "$out"
psql "INSERT INTO children(name,age,kind,policy_tier,active) VALUES ('Ana',10,'child','standard',true),('Bea',8,'child','standard',true);" >/dev/null
A=$(psql "SELECT id FROM children WHERE name='Ana'"); B=$(psql "SELECT id FROM children WHERE name='Bea'")
psql "UPDATE devices SET child_id=$A WHERE mac='02:42:ac:11:00:01';" >/dev/null
psql "UPDATE devices SET child_id=$B WHERE mac='02:42:ac:11:00:03';" >/dev/null
iseq "laptop bound to Ana" "1" "$(psql "SELECT count(*) FROM devices WHERE mac='02:42:ac:11:00:01' AND child_id=$A;")"
iseq "console bound to Bea" "1" "$(psql "SELECT count(*) FROM devices WHERE mac='02:42:ac:11:00:03' AND child_id=$B;")"

echo "== 2. the meter charges from router traffic counters to time-out =="
psql "INSERT INTO time_ledger(child_id,day,budget_min) VALUES ($A,CURRENT_DATE,2),($B,CURRENT_DATE,90);" >/dev/null
used(){ psql "SELECT used_min FROM time_ledger WHERE child_id=$1 AND day=CURRENT_DATE"; }
meter
iseq "first tick is a baseline: Ana charged nothing" "0" "$(used "$A")"
iseq "first tick is a baseline: Bea charged nothing" "0" "$(used "$B")"
meter
iseq "laptop moved real bytes: Ana charged a minute" "1" "$(used "$A")"
iseq "console sat idle: Bea charged nothing" "0" "$(used "$B")"
meter
iseq "Ana spent her last minute" "2" "$(used "$A")"
iseq "and is blocked, marked out-of-time" "true/out-of-time" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"

echo "== 3. the block lands on the router as a policy deny =="
# Ticket 10: internet() enforces through the seam at the moment the meter
# cuts, so the deny is already on the router before any reconcile runs;
# the reconcile's job is to confirm there is nothing left to flip.
iseq "the meter's cut already reached the router" "deny" "$(pol 02:42:ac:11:00:01)"
out=$(reconcile); check "the reconcile sees the block already in place" "0 flipped" "$out"
iseq "laptop policy is now deny on the router" "deny" "$(pol 02:42:ac:11:00:01)"
iseq "console untouched" "allow" "$(pol 02:42:ac:11:00:03)"

echo "== 4. task completion sets the policy back to allow =="
# `genkan earn` writes the same set_by='earned-back' lift the portal's quiz
# pass writes in credit(); the portal suite proves the portal side.
out=$(G earn Ana 30); check "earn credits 30 minutes" "+30 min" "$out"
iseq "the out-of-time block lifted, marked earned-back" "false/earned-back" \
     "$(psql "SELECT blocked::text||'/'||set_by FROM category_state WHERE child_id=$A AND category='internet';")"
iseq "the lift already reached the router too (reopen enforces)" "allow" "$(pol 02:42:ac:11:00:01)"
out=$(reconcile); check "the reconcile sees the lift already in place" "0 flipped" "$out"
iseq "laptop policy is internet-on again" "allow" "$(pol 02:42:ac:11:00:01)"

echo "== 5. the RCI call sequence, from the mock's own request log =="
# The state reads above went through the same auth-then-read client path as
# everything else, so they sit in the log too; the assertions below are about
# order and sessions, not exact line counts, so the log is used as it stands.
cp "$WORK/requests.jsonl" "$WORK/requests.snapshot.jsonl" 2>/dev/null || : > "$WORK/requests.snapshot.jsonl"
eval "$(python3 - "$WORK/requests.snapshot.jsonl" "02:42:ac:11:00:01" <<'PY'
import json, sys
path, mac = sys.argv[1], sys.argv[2]
ev = [json.loads(l) for l in open(path) if l.strip()]
kinds = [e["kind"] for e in ev]
def emit(k, v): print(f"{k}={1 if v else 0}")
emit("NONEMPTY", bool(ev))
emit("FIRST_IS_AUTH", bool(ev) and kinds[0] == "auth-challenge")
emit("NO_AUTH_FAIL", "auth-fail" not in kinds)
emit("NO_RCI_UNAUTH", "rci-unauth" not in kinds)
# Every rci call sits behind a successful login: once a login succeeds the
# session stays good, and no rci call may appear before the first auth-ok.
authed = False; behind = True
for e in ev:
    if e["kind"] == "auth-ok":
        authed = True
    elif e["kind"] == "rci" and not authed:
        behind = False
emit("RCI_BEHIND_AUTH", behind)
sets = [e for e in ev if e["kind"] == "rci" and e.get("op") == "set"]
emit("EXACTLY_TWO_SETS", len(sets) == 2)
emit("FIRST_SET_IS_DENY", len(sets) > 0 and sets[0].get("policies", {}).get(mac) == "deny")
emit("SECOND_SET_IS_ALLOW", len(sets) > 1 and sets[1].get("policies", {}).get(mac) == "allow")
# The policy set back is its own authenticated session: a fresh login sits
# between the deny write and the allow write.
between = False
if len(sets) == 2:
    i0 = ev.index(sets[0]); i1 = ev.index(sets[1])
    between = any(e["kind"] == "auth-ok" for e in ev[i0 + 1:i1])
emit("REAUTH_BETWEEN_SETS", between)
PY
)"
iseq "the mock logged requests at all" "1" "$NONEMPTY"
iseq "the first call of the run is the auth challenge" "1" "$FIRST_IS_AUTH"
iseq "no login ever failed" "1" "$NO_AUTH_FAIL"
iseq "no rci call was ever refused for want of a session" "1" "$NO_RCI_UNAUTH"
iseq "every rci call sits behind a successful login" "1" "$RCI_BEHIND_AUTH"
iseq "the router was written to exactly twice" "1" "$EXACTLY_TWO_SETS"
iseq "the first write is the time-out block (policy deny)" "1" "$FIRST_SET_IS_DENY"
iseq "the second write is the earn-back (policy allow)" "1" "$SECOND_SET_IS_ALLOW"
iseq "the policy set back is a fresh authenticated session" "1" "$REAUTH_BETWEEN_SETS"

echo
echo "keenetic-e2e-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
