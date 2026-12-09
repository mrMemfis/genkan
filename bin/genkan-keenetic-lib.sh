# genkan:summary=Keenetic RCI client library: challenge-response auth plus rci_get/rci_post, device list and per-device internet policy. Sourced, never executed.
# Keenetic RCI client library (bash/curl).
#
# The router side of the kid-internet picture, factored so the enforcer
# (tickets 03+) and any operator poking at the router share ONE login path.
# Two NDMS dialects exist in the wild, and this library speaks both:
#
#   classic  Keenetic Giga/Kn-series (and the dev mock): POST /auth with no
#            body earns the 401 challenge; the answer earns an ndm_auth
#            cookie; queries are POST /rci/ with a JSON ARRAY of words.
#   hopper   Netcraze Hopper and similar NDMS forks: POST /auth with no body
#            is a 400 ("no session"); the challenge comes from GET /auth and
#            carries a SESSION cookie whose name is given in the challenge
#            itself (session_cookie="..."); the answer authorizes THAT cookie
#            (no ndm_auth is issued); array queries to /rci/ are a 500, so
#            queries go as GET /rci/<path/words>, while COMMANDS stay
#            POST /rci/ with a JSON object on both dialects.
#
# The dialect is auto-detected on first use (keenetic_dialect) and can be
# forced with KEENETIC_DIALECT=classic|hopper. Data shapes differ too
# (hopper's hotspot hosts carry access/rxbytes/txbytes inline, there is no
# separate profile or monitor view), so every public function below branches
# on the dialect and presents ONE vocabulary to callers: policy allow/deny,
# traffic as "mac rxbytes txbytes".
#
# That scheme is what keencli uses and what the dev mock
# (tools/keenetic-rci-mock/) reproduces, so the classic path round-trips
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
#   KEENETIC_DIALECT   optional: classic|hopper (auto-detected when unset)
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
KEENETIC_COOKIE_NAME="ndm_auth"
KEENETIC_DIALECT="${KEENETIC_DIALECT:-}"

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

# Which router are we talking to? A single anonymous GET /auth settles it:
# hopper-family firmware answers with the 401 challenge headers AND a
# session_cookie attribute in WWW-Authenticate (the answer will authorize
# THAT cookie); classic NDMS treats GET /auth as unknown (the mock answers
# 404) and only an empty POST earns the challenge there. The probe is a
# plain GET on purpose: the old POST-first probe drew a 400 per run, and a
# router with brute-force protection (observed: Netcraze Hopper, 2026-12)
# counts those as failed logins and firewalls the caller off entirely.
keenetic_dialect(){
  [ -n "$KEENETIC_DIALECT" ] && return 0
  local headers
  headers=$(curl -s --max-time 10 "${KEENETIC_URL}/auth" -D - -o /dev/null) || true
  if printf '%s' "$headers" | tr -d '\r' | grep -qi '^x-ndm-challenge:' \
     && printf '%s' "$headers" | tr -d '\r' | grep -qi 'session_cookie='; then
    KEENETIC_DIALECT=hopper; return 0
  fi
  KEENETIC_DIALECT=classic; return 0
}

# Challenge-response login. NDMS issues the realm and challenge ONLY as 401
# headers (never in a body), so -D - header capture is required, and the
# hash must be computed over the FRESH challenge from the LAST 401: a wrong
# password re-challenges with a new one, and answering the stale challenge
# fails the same way on routers and on the mock.
keenetic_auth(){
  _keenetic_require_config
  local dialect headers realm chal answer cookie
  keenetic_dialect || return 1
  dialect=$KEENETIC_DIALECT
  # Step 1: get the 401 with the challenge headers. Classic treats an
  # empty/no-body POST /auth as "start login"; hopper wants a GET, and its
  # 401 carries the session cookie the rest of the login must ride on.
  if [ "$dialect" = hopper ]; then
    headers=$(curl -s --max-time 10 "${KEENETIC_URL}/auth" -D - -o /dev/null) || true
  else
    headers=$(_keenetic_curl POST /auth -D - -o /dev/null) || true
  fi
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
  # Step 3: send the answer. On classic NDMS this earns an ndm_auth session
  # cookie, which /rci/ checks on every later call. On hopper there is no
  # ndm_auth: the answer AUTHORIZES the session cookie the challenge came
  # with, so that cookie (its name is the challenge's session_cookie
  # attribute) must be replayed on the answer and kept for later calls.
  if [ "$dialect" = hopper ]; then
    local cname cval code
    cname=$(printf '%s' "$headers" | tr -d '\r' \
      | sed -n 's/^www-authenticate: .*session_cookie="\([^"]*\)".*/\1/Ip')
    [ -n "$cname" ] || cname=$(printf '%s' "$headers" | tr -d '\r' \
      | sed -n 's/^set-cookie: \([^=]*\)=.*/\1/Ip' | head -1)
    cval=$(printf '%s' "$headers" | tr -d '\r' \
      | sed -n "s/^set-cookie: $cname=\\([^;]*\\).*/\\1/Ip" | head -1)
    [ -n "$cname" ] && [ -n "$cval" ] \
      || { echo "keenetic: no session cookie in ${KEENETIC_URL}/auth challenge" >&2; return 1; }
    code=$(curl -s --max-time 10 -X POST "${KEENETIC_URL}/auth" \
      -H 'Content-Type: application/json' -b "$cname=$cval" \
      -d "$(jq -nc --arg l "$KEENETIC_USER" --arg p "$answer" \
            '{login:$l, password:$p}')" -o /dev/null -w '%{http_code}') || true
    [ "$code" = 200 ] \
      || { echo "keenetic: login rejected by ${KEENETIC_URL} (HTTP $code)" >&2; return 1; }
    # A 200 from a hopper-family /auth is not proof on its own; a query that
    # requires the session is. Version is the cheapest one there is.
    curl -sf --max-time 10 -b "$cname=$cval" "${KEENETIC_URL}/rci/show/version" -o /dev/null \
      || { echo "keenetic: login rejected by ${KEENETIC_URL} (session not authorized)" >&2; return 1; }
    KEENETIC_COOKIE_NAME="$cname"
    KEENETIC_COOKIE="$cval"
    return 0
  fi
  cookie=$(printf '%s' "$(_keenetic_curl POST /auth \
      -H 'Content-Type: application/json' \
      -d "$(jq -nc --arg l "$KEENETIC_USER" --arg p "$answer" \
            '{login:$l, password:$p}')" \
      -D - -o /dev/null)" \
    | tr -d '\r' | sed -n 's/^set-cookie: ndm_auth=\([^;]*\).*/\1/Ip')
  [ -n "$cookie" ] || { echo "keenetic: login rejected by ${KEENETIC_URL}" >&2; return 1; }
  KEENETIC_COOKIE_NAME="ndm_auth"
  KEENETIC_COOKIE="$cookie"
}

# rci_get <ndms path words...>: a QUERY. Classic NDMS takes it as a JSON
# array of words posted to /rci/; hopper-family firmware 500s on that shape
# and serves queries as GET /rci/<word/word/...> instead:
#   rci_get show ip hotspot list   ->  classic: {"list":[{...}]}
#                                    ->  hopper:  GET /rci/show/ip/hotspot/list
# A 401 mid-run (sessions expire; hopper's live five minutes) earns ONE
# re-auth and retry, not a failure the caller has to special-case.
rci_get(){
  if [ -z "$KEENETIC_COOKIE" ]; then keenetic_auth || return 1; fi
  local out
  if [ "$KEENETIC_DIALECT" = hopper ]; then
    local path; path=$(printf '%s/' "$@"); path=${path%/}
    if out=$(_keenetic_curl GET "/rci/$path" -b "$KEENETIC_COOKIE_NAME=$KEENETIC_COOKIE"); then
      printf '%s' "$out"; return 0
    fi
    KEENETIC_COOKIE=""; keenetic_auth || return 1
    _keenetic_curl GET "/rci/$path" -b "$KEENETIC_COOKIE_NAME=$KEENETIC_COOKIE"
    return
  fi
  local req; req=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
  if out=$(_keenetic_curl POST /rci/ -H 'Content-Type: application/json' \
    -b "$KEENETIC_COOKIE_NAME=$KEENETIC_COOKIE" -d "$req"); then
    printf '%s' "$out"; return 0
  fi
  KEENETIC_COOKIE=""; keenetic_auth || return 1
  _keenetic_curl POST /rci/ -H 'Content-Type: application/json' \
    -b "$KEENETIC_COOKIE_NAME=$KEENETIC_COOKIE" -d "$req"
}

# rci_post <json>: a COMMAND / batch, sent as a JSON object verbatim. NDMS
# applies the batch atomically enough for our purposes: a profile set either
# lands whole or errors whole, so a partial kid-block can never be left
# half-applied by a malformed request. This shape is the same on both
# dialects (verified against a Netcraze Hopper); only the cookie differs.
rci_post(){
  if [ -z "$KEENETIC_COOKIE" ]; then keenetic_auth || return 1; fi
  echo "$1" | jq -e . >/dev/null || { echo "keenetic: not JSON: $1" >&2; return 1; }
  local out
  if out=$(_keenetic_curl POST /rci/ -H 'Content-Type: application/json' \
    -b "$KEENETIC_COOKIE_NAME=$KEENETIC_COOKIE" -d "$1"); then
    printf '%s' "$out"; return 0
  fi
  KEENETIC_COOKIE=""; keenetic_auth || return 1
  _keenetic_curl POST /rci/ -H 'Content-Type: application/json' \
    -b "$KEENETIC_COOKIE_NAME=$KEENETIC_COOKIE" -d "$1"
}

# Registered hotspot devices as "name mac ip policy" lines. Classic joins
# two views (identity+address in "hotspot list", internet policy in "hotspot
# profile") on MAC, which is the only key both share and the key the policy
# set takes. Hopper serves one view, show ip hotspot, whose hosts carry the
# access inline as permit/deny; that word is normalized to allow/deny here
# so callers see one vocabulary on both dialects. The hopper name prefers
# the device-reported hostname: the router-side "name" there is a display
# string with the registration date glued on. Machine-readable TSV shape so
# callers can while-read.
keenetic_devices(){
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" = hopper ]; then
    rci_get show ip hotspot | jq -r '
      .host[] | select(.registered == true)
      | [ (if (.hostname // "") != "" then .hostname else (.name // .mac) end),
          .mac, (.ip // "0.0.0.0"),
          (if .access == "permit" then "allow" elif .access == "deny" then "deny" else "none" end) ]
      | @tsv'
    return
  fi
  local list prof
  list=$(rci_get show ip hotspot list)
  prof=$(rci_get show ip hotspot profile)
  jq -r --argjson p "$prof" '
    .list[] | [ .name, .mac, .ip, ($p.profile[.mac] // "none") ] | @tsv' <<<"$list"
}

# Current internet policy (allow/deny/none) for one MAC.
keenetic_policy_get(){
  local mac="${1:?usage: keenetic_policy_get <mac>}"
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" = hopper ]; then
    rci_get show ip hotspot | jq -r --arg m "$mac" '
      [ .host[] | select(.mac == $m) ][0]
      | if . == null then "none"
        elif .access == "permit" then "allow"
        elif .access == "deny" then "deny"
        else "none" end'
    return
  fi
  rci_get show ip hotspot profile | jq -r --arg m "$mac" '.profile[$m] // "none"'
}

# Set one device's internet policy. Classic NDMS wants the profile object
# keyed by MAC with the WHOLE batch in one body; per-keencli that is
#   {"ip":{"hotspot":{"profile":{"<mac>":"<allow|deny>"}}}}
# Hopper instead patches the host entry itself, and its policy word is
# permit where classic says allow:
#   {"ip":{"hotspot":{"host":[{"mac":"<mac>","access":"permit|deny"}]}}}
# Validate the policy word client-side so a typo fails HERE with a clear
# message instead of as a router-side 400 that could be misread as an
# outage.
keenetic_policy_set(){
  local mac="${1:?usage: keenetic_policy_set <mac> <allow|deny>}" policy="${2:?usage: keenetic_policy_set <mac> <allow|deny>}"
  case "$policy" in allow|deny) ;; *)
    echo "keenetic: policy must be allow or deny, got '$policy'" >&2; return 1;; esac
  # MAC shape check for the same reason: a malformed MAC would silently set
  # nothing on a real router and still return 200 on some firmwares.
  [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] \
    || { echo "keenetic: not a MAC address: $mac" >&2; return 1; }
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" = hopper ]; then
    local access=$policy
    if [ "$access" = allow ]; then access=permit; fi
    rci_post "$(jq -nc --arg m "$mac" --arg a "$access" \
      '{ip:{hotspot:{host:[{mac:$m, access:$a}]}}}')"
    return
  fi
  rci_post "$(jq -nc --arg m "$mac" --arg p "$policy" \
    '{ip:{hotspot:{profile:{($m):$p}}}}')"
}

# Per-client traffic counters as "mac rxbytes txbytes" lines. Classic NDMS
# has a dedicated view (monitor ip traffic); hopper carries the same two
# counters inline on each hotspot host. Either way they are cumulative since
# the router booted, so a caller that wants "bytes this minute" diffs two
# reads; the mock bumps them on every read so a test can watch a device move
# without waiting.
keenetic_traffic(){
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" = hopper ]; then
    rci_get show ip hotspot | jq -r '.host[] | [.mac, (.rxbytes // 0), (.txbytes // 0)] | @tsv'
    return
  fi
  rci_get monitor ip traffic | jq -r '.host[] | [.mac, .rxbytes, .txbytes] | @tsv'
}

# --- router down: fail open, tell the parent, back off (ticket 06) ---------
# When the router stops answering, enforcement must not wedge and must not go
# quiet. The rules, shared by every keenetic caller (the meter, the
# reconcile):
#
#   Fail open.   A failed read changes NOTHING: no policy flip, no charge,
#                no state write. Whatever access a device had, it keeps.
#   Say so.      The FIRST failure of an outage raises one warn alert through
#                the existing notify contour (the alerts table, which
#                genkan-notify reads), and the first success after it raises
#                one "answering again" alert. A flag file in the state dir
#                dedupes the outage, so a minute-timer does not buzz a parent
#                every minute, and a SQL guard dedupes even a lost flag file.
#   Back off.    A caller that retries on a timer asks keenetic_backoff_due
#                first and skips the attempt while the wait has not run out.
#                The wait doubles from KEENETIC_BACKOFF_BASE (default 30s) to
#                KEENETIC_BACKOFF_MAX (default 300s), so a dead router is
#                probed less and less instead of every tick forever.
#
# All of it is best-effort: a box whose state dir or database is briefly
# unreadable must still fail open, so nothing here ever fails its caller.

_keenetic_state_dir(){ printf '%s' "${GENKAN_STATE_DIR:-/var/lib/genkan}"; }

# One row in the alerts table, the contour genkan-notify reads. The category
# is validated to an alphabet and the detail single-quote escaped before it
# goes near SQL, the same two gates genkan-notify itself uses. The NOT EXISTS
# keeps a wiped state dir from re-alerting an outage the parent already heard
# about in the last hour. Never fails the caller: a router outage must not
# become a database outage too.
_keenetic_alert(){
  local sev="$1" cat="$2" detail="$3"
  case "$sev" in info|warn|urgent) ;; *) return 0;; esac
  [[ "$cat" =~ ^[a-z0-9-]{1,32}$ ]] || return 0
  local pg="${PG_CONTAINER:-postgres}" db="${GENKAN_DB:-kids_network}" role="${GENKAN_DB_ROLE:-kids_agent}"
  docker exec -i "$pg" psql -U "$role" -d "$db" -tAc \
    "INSERT INTO alerts(severity, category, detail)
     SELECT '$sev', '$cat', '$(printf '%s' "$detail" | sed "s/'/''/g")'
     WHERE NOT EXISTS (SELECT 1 FROM alerts
                        WHERE category='$cat' AND ts > now() - interval '1 hour')" \
    </dev/null >/dev/null 2>&1 || true
}

# Call on a failed router read. The first call of an outage drops the flag
# and raises the alert; later calls in the same outage do nothing.
keenetic_note_down(){
  local dir flag
  dir=$(_keenetic_state_dir); flag="$dir/keenetic-router-down"
  if [ -e "$flag" ]; then return 0; fi
  mkdir -p "$dir" 2>/dev/null || true
  : > "$flag" 2>/dev/null || true
  _keenetic_alert warn router-down \
    "The kids' router is not answering Genkan. Each device keeps whatever access it had, and any block or unblock that was waiting is applied when the router answers. The detail is on the dashboard at home."
}

# Call on a successful router read. Only the first success after an outage
# does anything: it clears the flag and tells the parent the router is back.
keenetic_note_up(){
  local dir flag
  dir=$(_keenetic_state_dir); flag="$dir/keenetic-router-down"
  if [ ! -e "$flag" ]; then return 0; fi
  rm -f "$flag" 2>/dev/null || true
  _keenetic_alert warn router-up \
    "The kids' router is answering again, and Genkan has caught it up with any blocks or unblocks that were waiting while it was away."
}

# Retry backoff for callers that run on a timer. keenetic_backoff_due returns
# 0 when a fresh attempt is allowed; keenetic_backoff_note_failure records a
# failed attempt and doubles the wait (base, 2x, 4x ... capped); clear resets
# on success. The wait from the last note_failure is left in
# KEENETIC_BACKOFF_WAIT so a caller can say when it will try again.
keenetic_backoff_due(){
  local f fails next
  f="$(_keenetic_state_dir)/keenetic-backoff"
  if [ ! -r "$f" ]; then return 0; fi
  fails=""; next=""
  read -r fails next < "$f" || true
  if [[ ! "$fails" =~ ^[0-9]+$ || ! "$next" =~ ^[0-9]+$ ]]; then return 0; fi
  [ "$(date +%s)" -ge "$next" ]
}

keenetic_backoff_note_failure(){
  local dir f fails base max shift_n wait
  dir=$(_keenetic_state_dir); f="$dir/keenetic-backoff"
  mkdir -p "$dir" 2>/dev/null || return 0
  fails=0
  if [ -r "$f" ]; then read -r fails _ < "$f" || fails=0; fi
  if [[ ! "$fails" =~ ^[0-9]+$ ]]; then fails=0; fi
  fails=$((fails+1))
  base="${KEENETIC_BACKOFF_BASE:-30}"; max="${KEENETIC_BACKOFF_MAX:-300}"
  if [[ ! "$base" =~ ^[0-9]+$ ]] || [ "$base" -lt 1 ]; then base=30; fi
  if [[ ! "$max"  =~ ^[0-9]+$ ]] || [ "$max"  -lt 1 ]; then max=300; fi
  shift_n=$((fails-1)); if [ "$shift_n" -gt 4 ]; then shift_n=4; fi
  wait=$((base << shift_n)); if [ "$wait" -gt "$max" ]; then wait=$max; fi
  KEENETIC_BACKOFF_WAIT=$wait
  printf '%s %s\n' "$fails" "$(( $(date +%s) + wait ))" > "$f" 2>/dev/null || true
}

keenetic_backoff_clear(){
  rm -f "$(_keenetic_state_dir)/keenetic-backoff" 2>/dev/null || true
}

# --- per-client traffic shape and host registration (ticket 10) -------------
# The hopper-family RCI exposes, inline on every hotspot host, a
# "traffic-shape" object ({rx, tx, mode, schedule}) and a "registered" flag.
# Both are read here; writes go through the host-entry patch, the same shape
# keenetic_policy_set uses. Classic NDMS has neither concept behind this API
# (its hotspot list is registration by definition), so every function below
# fails loudly on a classic router rather than pretending.
#
# A write is never trusted on its return code alone: hopper-family firmware
# is observed (Netcraze Hopper 5.01.C.10, 2026-12) to ACCEPT a traffic-shape
# or registered patch with HTTP 200 and silently keep the old value. Every
# setter below re-reads and compares, and fails with a clear message when the
# router did not actually move. That read-back is what turns "the UI said
# slow" into an honest answer.

# Current traffic shape as "rx tx" (router units, 0 0 = full speed), "absent"
# when the router has no host with this MAC, loud failure on classic dialect.
keenetic_shape_get(){
  local mac="${1:?usage: keenetic_shape_get <mac>}"
  [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] \
    || { echo "keenetic: not a MAC address: $mac" >&2; return 1; }
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" != hopper ]; then
    echo "keenetic: per-client traffic shaping is a hopper-family RCI feature; this router speaks the classic dialect" >&2
    return 1
  fi
  rci_get show ip hotspot | jq -r --arg m "$mac" '
    [ .host[] | select(.mac == $m) ][0]
    | if . == null then "absent"
      else ((.["traffic-shape"].rx // 0) | tostring) + " " + ((.["traffic-shape"].tx // 0) | tostring)
      end'
}

# Every managed device's shape as "mac rx tx" lines, one router read total,
# so a per-minute reconciler does not pay one HTTP round trip per device.
keenetic_shapes(){
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" != hopper ]; then
    echo "keenetic: per-client traffic shaping is a hopper-family RCI feature; this router speaks the classic dialect" >&2
    return 1
  fi
  rci_get show ip hotspot | jq -r '
    .host[] | select(.registered == true)
    | [ .mac, (.["traffic-shape"].rx // 0), (.["traffic-shape"].tx // 0) ] | @tsv'
}

# Set one device's traffic shape. rx/tx are gated plain numbers; the value is
# read back and a router that accepted-but-ignored the patch fails HERE, with
# the value it actually reports, instead of leaving a fake "slow" on screen.
keenetic_shape_set(){
  local mac="${1:?usage: keenetic_shape_set <mac> <rx> <tx>}" rx="${2:?usage: keenetic_shape_set <mac> <rx> <tx>}" tx="${3:?usage: keenetic_shape_set <mac> <rx> <tx>}"
  [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] \
    || { echo "keenetic: not a MAC address: $mac" >&2; return 1; }
  [[ "$rx" =~ ^[0-9]{1,7}$ && "$tx" =~ ^[0-9]{1,7}$ ]] \
    || { echo "keenetic: traffic-shape rates must be plain numbers, got '$rx'/'$tx'" >&2; return 1; }
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" != hopper ]; then
    echo "keenetic: per-client traffic shaping (the slow lane) needs hopper-family firmware; this router speaks the classic dialect, so slow/full are not available" >&2
    return 1
  fi
  rci_post "$(jq -nc --arg m "$mac" --argjson r "$rx" --argjson t "$tx" \
    '{ip:{hotspot:{host:[{mac:$m,"traffic-shape":{rx:$r,tx:$t,mode:"mac"}}]}}}')" >/dev/null
  local got; got=$(keenetic_shape_get "$mac")
  [ "$got" = "$rx $tx" ] || {
    echo "keenetic: the router accepted the traffic-shape patch but still reports '$got'; per-client shaping is not effective on this firmware build, so the slow lane cannot be applied to $mac" >&2
    return 1; }
}

# Host registration state as "mac registered" lines ("true"/"false"), or
# "absent" handling in keenetic_host_register. Hopper only: classic routers
# list registered devices by definition.
keenetic_registrations(){
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" != hopper ]; then
    echo "keenetic: host registration is managed by the router itself on classic NDMS; nothing to do" >&2
    return 1
  fi
  rci_get show ip hotspot | jq -r '.host[] | [ .mac, (.registered // false) ] | @tsv'
}

# Register one device on the router. A device the router has never seen
# cannot be registered out of thin air; that is a loud error with the remedy,
# not a silent skip, because an unregistered device is invisible to the
# reconcile (it is skipped on purpose, exactly like an unmanaged one).
keenetic_host_register(){
  local mac="${1:?usage: keenetic_host_register <mac>}"
  [[ "$mac" =~ ^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$ ]] \
    || { echo "keenetic: not a MAC address: $mac" >&2; return 1; }
  if [ -z "$KEENETIC_COOKIE" ] && ! keenetic_auth; then return 1; fi
  if [ "$KEENETIC_DIALECT" != hopper ]; then
    echo "keenetic: host registration is managed by the router itself on classic NDMS; nothing to do" >&2
    return 1
  fi
  local now; now=$(rci_get show ip hotspot | jq -r --arg m "$mac" '
    [ .host[] | select(.mac == $m) ][0] | if . == null then "absent" else (.registered // false | tostring) end')
  case "$now" in
    absent)
      echo "keenetic: $mac is unknown to the router; a device can only be registered once the router has seen it on the network. Connect it, let it join, then try again." >&2
      return 1;;
    true) return 0;;
  esac
  rci_post "$(jq -nc --arg m "$mac" '{ip:{hotspot:{host:[{mac:$m,registered:true}]}}}')" >/dev/null
  now=$(rci_get show ip hotspot | jq -r --arg m "$mac" '
    [ .host[] | select(.mac == $m) ][0] | if . == null then "absent" else (.registered // false | tostring) end')
  [ "$now" = true ] || {
    echo "keenetic: the router accepted the registration patch but $mac still reports registered=$now; this firmware build does not allow registering a host over RCI" >&2
    return 1; }
}
