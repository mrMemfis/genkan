#!/usr/bin/env bash
# Round trip of the Keenetic RCI CLIENT (bin/genkan-keenetic-lib.sh and the
# genkan-keenetic CLI) against the mock (tools/keenetic-rci-mock/). This is
# the ticket-02 acceptance run: authenticate through the library, list
# devices, set a device policy, and read it back. Brings the mock up itself,
# like test/keenetic-mock-test.sh does, and points the client at it purely
# through the KEENETIC_* environment variables, exactly how the enforcer
# (tickets 03+) will be configured.
set -u
for _t in curl docker jq python3; do
  command -v "$_t" >/dev/null || { echo "MISSING REQUIRED TOOL: $_t"; exit 1; }
done
R="$(cd "$(dirname "$0")/.." && pwd)"
C="genkan-keenetic-mock"
pass=0; fail=0

# Fail closed: restart the mock so policy tests start from the canned
# profile every run, and point the client at the mock with env only.
docker rm -f "$C" >/dev/null 2>&1
docker compose -f "$R/tools/keenetic-rci-mock/compose.yaml" up -d --build >/dev/null \
  || { echo "could not start the keenetic mock"; exit 1; }
cleanup(){ docker rm -f "$C" >/dev/null 2>&1; }
trap cleanup EXIT
export KEENETIC_URL="http://127.0.0.1:8790"
export KEENETIC_USER="admin" KEENETIC_PASSWORD="admin"
for _ in $(seq 1 30); do
  curl -sf "$KEENETIC_URL/healthz" >/dev/null 2>&1 && break; sleep 1
done

check(){ # check <what> <expected-substring> <actual>
  if [[ "$3" == *"$2"* ]]; then pass=$((pass+1))
    printf '  \033[32mPASS\033[0m  %s\n' "$1"
  else fail=$((fail+1)); printf '  \033[31mFAIL\033[0m  %s: wanted %s in %s\n' "$1" "$2" "$3"; fi; }

# 1. Library login: challenge-response fills the session cookie.
#    Sourcing the library in a subshell proves it works as a library, not
#    only through the CLI.
login=$(bash -c ". \"$R/bin/genkan-keenetic-lib.sh\"; keenetic_auth && echo cookie:\${KEENETIC_COOKIE:0:8}")
check "lib challenge-response auth" "cookie:" "$login"

# 2. Wrong password fails loudly, not silently. A client that "logs in"
#    against a rejecting router and then no-ops every later call would be
#    worse than no client at all.
bad=$(env KEENETIC_PASSWORD=wrongpass bash -c \
  ". \"$R/bin/genkan-keenetic-lib.sh\"; keenetic_auth" 2>&1 || true)
check "wrong password rejected" "login rejected" "$bad"

# 3. CLI lists registered devices with policy joined in.
devices=$("$R/bin/genkan-keenetic" devices)
check "devices: laptop row"        $'laptop\t02:42:ac:11:00:01\t192.0.2.11\tallow' "$devices"
check "devices: phone starts deny" $'phone\t02:42:ac:11:00:02\t192.0.2.12\tdeny'  "$devices"

# 4. get-policy on the denied phone reads "deny" through the lib helper.
gp=$(env -u KEENETIC_COOKIE bash -c \
  ". \"$R/bin/genkan-keenetic-lib.sh\"; keenetic_policy_get 02:42:ac:11:00:02")
check "get-policy phone = deny" "deny" "$gp"

# 5. set-policy flips phone to allow and returns the full profile showing it.
sp=$("$R/bin/genkan-keenetic" set-policy 02:42:ac:11:00:02 allow)
check "set-policy applied" '"02:42:ac:11:00:02": "allow"' "$sp"

# 6. Read back: a fresh CLI call (fresh login, fresh cookie) sees the change.
#    This proves state actually stuck server-side, not just in the setter's
#    response.
rb=$("$R/bin/genkan-keenetic" get-policy 02:42:ac:11:00:02)
check "policy read back = allow" "allow" "$rb"

# 7. Guard rails: bad policy word and bad MAC are rejected client-side
#    before any bytes hit the router.
bp=$(bash -c ". \"$R/bin/genkan-keenetic-lib.sh\"; keenetic_policy_set 02:42:ac:11:00:02 maybe" 2>&1 || true)
check "bad policy rejected" "must be allow or deny" "$bp"
bm=$(bash -c ". \"$R/bin/genkan-keenetic-lib.sh\"; keenetic_policy_set not-a-mac deny" 2>&1 || true)
check "bad mac rejected" "not a MAC address" "$bm"

echo
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
