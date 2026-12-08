# genkan:summary=Keenetic RCI client library: challenge-response auth plus rci_get/rci_post, device list and per-device internet policy. Sourced, never executed.
# Keenetic RCI client library (bash/curl).
#
# The router side of the kid-internet picture, factored so the enforcer
# (tickets 03+) and any operator poking at the router share ONE login path.
# Real NDMS routers answer /rci/ only behind a challenge-response login:
#
#   1. POST /auth with no body      -> 401 + X-NDM-Realm / X-NDM-Challenge
#   2. answer  sha256(challenge + md5(login:realm:password))
#   3. POST /auth with the answer   -> 200 + ndm_auth session cookie
#
# That scheme is what keencli uses and what the dev mock
# (tools/keenetic-rci-mock/) reproduces, so code proven here round-trips
# against a real Giga/Kn-series router unchanged.
#
# Sourced, never executed directly, like genkan-release-lib.sh. Uses only
# curl + jq + python3 (python3 for the hash: it is on every genkan host
# already and saves fighting openssl md5 flag differences across distros).
#
# Configuration is entirely environment:
#   KEENETIC_URL       e.g. http://192.168.1.1 (no trailing path; /rci/ and
#                      /auth are appended here)
#   KEENETIC_USER      router login
#   KEENETIC_PASSWORD  router password
#
# Usage:
#   . "$(dirname "$0")/genkan-keenetic-lib.sh"
#   keenetic_auth                      # fills KEENETIC_COOKIE
#   rci_get show ip hotspot list       # any NDMS query path
#   rci_post '{"ip":{"hotspot":{"profile":{...}}}}'
#   keenetic_devices                   # "name mac ip policy" lines
#   keenetic_policy_get  02:42:ac:11:00:02
#   keenetic_policy_set  02:42:ac:11:00:02 deny
set -euo pipefail

KEENETIC_COOKIE=""

# Fail fast and loudly with a line an operator (or the alert hook, ticket 06)
# can grep. Every entry point validates config first so a missing variable
# never turns into a confusing curl error halfway through a batch.
_keenetic_require_config(){
  : "${KEENETIC_URL:?set KEENETIC_URL to the router base, e.g. http://192.168.1.1}"
  : "${KEENETIC_USER:?set KEENETIC_USER to the router login}"
  : "${KEENETIC_PASSWORD:?set KEENETIC_PASSWORD to the router password}"
  command -v curl  >/dev/null || { echo "keenetic: curl missing"  >&2; return 1; }
  command -v jq    >/dev/null || { echo "keenetic: jq missing"    >&2; return 1; }
  command -v python3 >/dev/null || { echo "keenetic: python3 missing" >&2; return 1; }
}

# One NDMS-shaped HTTP round trip, used by everything below. The trailing
# slash on /rci/ is not decorative: NDMS routes the API there, and a bare
# /rci returns 404 on both real routers and the mock.
_keenetic_curl(){
  local method="$1" path="$2"; shift 2
  curl -sf --max-time 10 -X "$method" "${KEENETIC_URL}${path}" "$@"
}

# Challenge-response login. NDMS issues the realm and challenge ONLY as 401
# headers (never in a body), so -D - header capture is required, and the
# hash must be computed over the FRESH challenge from the LAST 401: a wrong
# password re-challenges with a new one, and answering the stale challenge
# fails the same way on routers and on the mock.
keenetic_auth(){
  _keenetic_require_config
  local headers realm chal answer cookie
  # Step 1: anonymous POST gets the 401 with the challenge headers. NDMS
  # treats an empty/no-body /auth as "start login"; do not send a body here
  # or the router tries to parse credentials that do not exist yet.
  headers=$(_keenetic_curl POST /auth -D - -o /dev/null) || true
  realm=$(printf '%s' "$headers" | tr -d '\r' | sed -n 's/^x-ndm-realm: //Ip')
  chal=$( printf '%s' "$headers" | tr -d '\r' | sed -n 's/^x-ndm-challenge: //Ip')
  [ -n "$realm" ] && [ -n "$chal" ] \
    || { echo "keenetic: no challenge headers from ${KEENETIC_URL}/auth" >&2; return 1; }
  # Step 2: keencli hash scheme. Kept in python3 so the md5-then-sha256
  # composition reads exactly like the reference implementation.
  answer=$(python3 - "$KEENETIC_USER" "$KEENETIC_PASSWORD" "$realm" "$chal" <<'PY'
import hashlib, sys
login, password, realm, chal = sys.argv[1:5]
inner = hashlib.md5(f"{login}:{realm}:{password}".encode()).hexdigest()
print(hashlib.sha256((chal + inner).encode()).hexdigest())
PY
)
  # Step 3: send the answer, keep ONLY the ndm_auth session cookie. NDMS
  # session cookies are what /rci/ checks on every later call; the whole
  # login exists to earn this one header.
  cookie=$(printf '%s' "$(_keenetic_curl POST /auth \
      -H 'Content-Type: application/json' \
      -d "$(jq -nc --arg l "$KEENETIC_USER" --arg p "$answer" \
            '{login:$l, password:$p}')" \
      -D - -o /dev/null)" \
    | tr -d '\r' | sed -n 's/^set-cookie: ndm_auth=\([^;]*\).*/\1/Ip')
  [ -n "$cookie" ] || { echo "keenetic: login rejected by ${KEENETIC_URL}" >&2; return 1; }
  KEENETIC_COOKIE="$cookie"
}

# rci_get <ndms path words...>: a QUERY, sent as a JSON array. e.g.
#   rci_get show ip hotspot list   ->  {"list":[{"name":..., ...}]}
# NDMS distinguishes query (array) from command (object) purely by JSON
# shape, which is why get and post are two functions and not one flag.
rci_get(){
  [ -n "$KEENETIC_COOKIE" ] || keenetic_auth
  local req; req=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  _keenetic_curl POST /rci/ -H 'Content-Type: application/json' \
    -b "ndm_auth=$KEENETIC_COOKIE" -d "$req"
}

# rci_post <json>: a COMMAND / batch, sent as a JSON object verbatim. NDMS
# applies the batch atomically enough for our purposes: a profile set either
# lands whole or errors whole, so a partial kid-block can never be left
# half-applied by a malformed request.
rci_post(){
  [ -n "$KEENETIC_COOKIE" ] || keenetic_auth
  echo "$1" | jq -e . >/dev/null || { echo "keenetic: not JSON: $1" >&2; return 1; }
  _keenetic_curl POST /rci/ -H 'Content-Type: application/json' \
    -b "ndm_auth=$KEENETIC_COOKIE" -d "$1"
}

# Registered hotspot devices as "name mac ip policy" lines, joined from the
# two NDMS views (identity+address in "hotspot list", internet policy in
# "hotspot profile") on MAC, which is the only key both share and the key
# the policy set takes. Machine-readable TSV shape so callers can while-read.
keenetic_devices(){
  local list prof
  list=$(rci_get show ip hotspot list)
  prof=$(rci_get show ip hotspot profile)
  jq -r --argjson p "$prof" '
    .list[] | [ .name, .mac, .ip, ($p.profile[.mac] // "none") ] | @tsv' <<<"$list"
}

# Current internet policy (allow/deny/none) for one MAC.
keenetic_policy_get(){
  local mac="${1:?usage: keenetic_policy_get <mac>}"
  rci_get show ip hotspot profile | jq -r --arg m "$mac" '.profile[$m] // "none"'
}

# Set one device's internet policy. NDMS wants the profile object keyed by
# MAC with the WHOLE batch in one body; per-keencli that is
#   {"ip":{"hotspot":{"profile":{"<mac>":"<allow|deny>"}}}}
# Validate the policy word client-side so a typo fails HERE with a clear
# message instead of as a router-side 400 that could be misread as an
# outage. Returns the full profile JSON afterwards, so "did it stick" is
# answerable from one call.
keenetic_policy_set(){
  local mac="${1:?usage: keenetic_policy_set <mac> <allow|deny>}" policy="${2:?usage: keenetic_policy_set <mac> <allow|deny>}"
  case "$policy" in allow|deny) ;; *)
    echo "keenetic: policy must be allow or deny, got '$policy'" >&2; return 1;; esac
  # MAC shape check for the same reason: a malformed MAC would silently set
  # nothing on a real router and still return 200 on some firmwares.
  [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] \
    || { echo "keenetic: not a MAC address: $mac" >&2; return 1; }
  rci_post "$(jq -nc --arg m "$mac" --arg p "$policy" \
    '{ip:{hotspot:{profile:{($m):$p}}}}')"
}

# Per-client traffic counters as "mac rxbytes txbytes" lines (NDMS
# monitor ip traffic). The counters are cumulative since the router booted,
# so a caller that wants "bytes this minute" diffs two reads; the mock bumps
# them on every read so a test can watch a device move without waiting.
keenetic_traffic(){
  rci_get monitor ip traffic | jq -r '.host[] | [.mac, .rxbytes, .txbytes] | @tsv'
}
