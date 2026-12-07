#!/usr/bin/env bash
# Round trip against the Keenetic RCI mock (tools/keenetic-rci-mock/): NDMS
# challenge-response login, device list, policy get/set, traffic stats.
# Brings the mock up itself via compose, like the other suites bring their
# own fixtures up. No router, no household data: the mock serves fictional
# TEST-NET devices, and the password is the mock's own documented default.
set -u
for _t in curl docker python3; do
  command -v "$_t" >/dev/null || { echo "MISSING REQUIRED TOOL: $_t"; exit 1; }
done
R="$(cd "$(dirname "$0")/.." && pwd)"
C="genkan-keenetic-mock"
URL="http://127.0.0.1:8790"
USER="admin"; PASS="admin"
pass=0; fail=0

# Fail closed: if the mock was already running with stale state, restart it so
# policy set tests below start from the canned profile every time.
docker rm -f "$C" >/dev/null 2>&1
docker compose -f "$R/tools/keenetic-rci-mock/compose.yaml" up -d --build >/dev/null \
  || { echo "could not start the keenetic mock"; exit 1; }
cleanup(){ docker rm -f "$C" >/dev/null 2>&1; }
trap cleanup EXIT
for _ in $(seq 1 30); do
  curl -sf "$URL/healthz" >/dev/null 2>&1 && break; sleep 1
done

check(){ # check <what> <expected-substring> <actual>
  if [[ "$3" == *"$2"* ]]; then pass=$((pass+1))
    printf '  \033[32mPASS\033[0m  %s\n' "$1"
  else fail=$((fail+1)); printf '  \033[31mFAIL\033[0m  %s: wanted %s in %s\n' "$1" "$2" "$3"; fi; }

# 1. Unauthenticated /auth answers 401 with the NDMS challenge headers.
resp=$(curl -s -D - -o /dev/null -X POST "$URL/auth")
realm=$(printf '%s' "$resp" | tr -d '\r' | sed -n 's/^x-ndm-realm: //Ip')
chal=$(printf '%s' "$resp"  | tr -d '\r' | sed -n 's/^x-ndm-challenge: //Ip')
check "auth challenge issued" "401" "$resp"
[ -n "$realm" ] && [ -n "$chal" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL  realm/challenge headers missing"; }

# 2. Wrong password re-challenges (401) with a FRESH challenge, exactly like
#    NDMS, so the login below must answer the new one, not the first.
bad=$(python3 -c 'import hashlib;print(hashlib.sha256(b"wrong").hexdigest())')
resp=$(curl -s -D - -X POST "$URL/auth" \
  -H 'Content-Type: application/json' -d "{\"login\":\"$USER\",\"password\":\"$bad\"}")
check "wrong password rejected" "401" "$resp"
chal=$(printf '%s' "$resp" | tr -d '\r' | sed -n 's/^x-ndm-challenge: //Ip')

# 3. Correct hash (keencli scheme: sha256(challenge + md5(login:realm:password)))
#    logs in and hands out a cookie.
h=$(python3 - "$USER" "$PASS" "$realm" "$chal" <<'PY'
import hashlib, sys
login, password, realm, chal = sys.argv[1:5]
inner = hashlib.md5(f"{login}:{realm}:{password}".encode()).hexdigest()
print(hashlib.sha256((chal + inner).encode()).hexdigest())
PY
)
cookie=$(curl -s -D - -o /dev/null -X POST "$URL/auth" \
  -H 'Content-Type: application/json' -d "{\"login\":\"$USER\",\"password\":\"$h\"}" \
  | tr -d '\r' | sed -n 's/^set-cookie: ndm_auth=\([^;]*\).*/\1/Ip')
[ -n "$cookie" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "  FAIL  no session cookie"; }

# 4. Device list round trip, with the cookie.
list=$(curl -s -b "ndm_auth=$cookie" -X POST "$URL/rci/" \
  -H 'Content-Type: application/json' -d '["show","ip","hotspot","list"]')
check "device list has laptop" '"name": "laptop"' "$list"
check "device list has console" '"name": "console"' "$list"

# 5. Policy get, then set phone to allow, then confirm it stuck (stateful mock).
prof=$(curl -s -b "ndm_auth=$cookie" -X POST "$URL/rci/" \
  -H 'Content-Type: application/json' -d '["show","ip","hotspot","profile"]')
check "initial profile denies phone" '"02:42:ac:11:00:02": "deny"' "$prof"
setp=$(curl -s -b "ndm_auth=$cookie" -X POST "$URL/rci/" \
  -H 'Content-Type: application/json' \
  -d '{"ip":{"hotspot":{"profile":{"02:42:ac:11:00:02":"allow"}}}}')
check "policy set sticks" '"02:42:ac:11:00:02": "allow"' "$setp"

# 6. Traffic stats per client, and an unknown request gets a 400 not a crash.
stats=$(curl -s -b "ndm_auth=$cookie" -X POST "$URL/rci/" \
  -H 'Content-Type: application/json' -d '["monitor","ip","traffic"]')
check "traffic stats per mac" '"rxbytes"' "$stats"
badreq=$(curl -s -o /dev/null -w '%{http_code}' -b "ndm_auth=$cookie" -X POST "$URL/rci/" \
  -H 'Content-Type: application/json' -d '["show","version"]')
check "unknown request is 400" "400" "$badreq"

echo
[ "$fail" = 0 ] && { echo "keenetic mock round trip: $pass PASS"; exit 0; } \
                || { echo "keenetic mock round trip: $fail FAIL"; exit 1; }
