#!/usr/bin/env bash
# genkan:summary=The enforcer seam: one dispatcher, two backends. nft mode drives a stand-in gateway, keenetic mode flips policy on the RCI mock.
#
# Ticket-03 acceptance run for bin/genkan-enforce:
#
#   GENKAN_ENFORCER=nft      the existing nftables calls go through a
#                            stand-in docker/nft the suite controls; block,
#                            unblock, is_blocked and the slow lane all land on
#                            its state, and the default (no env) is nft.
#   GENKAN_ENFORCER=keenetic the dispatcher flips internet policy on the
#                            Keenetic RCI mock through the ticket-02 client
#                            library: block -> deny, unblock -> allow,
#                            is_blocked reads the state back, and slow/full
#                            are a logged no-op that changes nothing.
#
# No router, no household data, no root: the mock serves fictional TEST-NET
# devices, and the nft stand-in never touches a real namespace.
set -u
for _t in curl docker jq python3; do
  command -v "$_t" >/dev/null || { echo "MISSING REQUIRED TOOL: $_t"; exit 1; }
done
R="$(cd "$(dirname "$0")/.." && pwd)"
C="genkan-keenetic-mock"
URL="http://127.0.0.1:8790"
MAC_LAPTOP="02:42:ac:11:00:01"
MAC_PHONE="02:42:ac:11:00:02"
pass=0; fail=0
ok(){ pass=$((pass+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad(){ fail=$((fail+1)); printf '  \033[31mFAIL\033[0m  %s\n' "$1"; }
check(){ if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1: wanted $2 in $3"; fi; }
WORK=$(mktemp -d)
cleanup(){ docker rm -f "$C" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT

E(){ env "$@"; }   # E <env...> -- genkan-enforce <verb> <mac>
run(){ local mode="$1"; shift
  env GENKAN_ENFORCER="$mode" PATH="$WORK/bin:$PATH" PG_CONTAINER=enforce-test-pg \
      GW_CONTAINER=enforce-test-gw "$R/bin/genkan-enforce" "$@"; }

echo "== keenetic mode: the dispatcher flips policy on the mock =="
# Fail closed: restart the mock so the policy tests start from the canned
# profile (phone deny, laptop allow) every run.
docker rm -f "$C" >/dev/null 2>&1
docker compose -f "$R/tools/keenetic-rci-mock/compose.yaml" up -d --build >/dev/null \
  || { echo "could not start the keenetic mock"; exit 1; }
export KEENETIC_URL="$URL" KEENETIC_USER="admin" KEENETIC_PASSWORD="admin"
for _ in $(seq 1 30); do
  curl -sf "$KEENETIC_URL/healthz" >/dev/null 2>&1 && break; sleep 1
done

out=$(run keenetic block "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 0 ] && ok "block exits 0" || bad "block rc=$rc: $out"
pol=$("$R/bin/genkan-keenetic" get-policy "$MAC_LAPTOP")
check "block -> deny on the router" "deny" "$pol"
run keenetic is_blocked "$MAC_LAPTOP" && ok "is_blocked sees the block" || bad "is_blocked did not see the block"

out=$(run keenetic unblock "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 0 ] && ok "unblock exits 0" || bad "unblock rc=$rc: $out"
pol=$("$R/bin/genkan-keenetic" get-policy "$MAC_LAPTOP")
check "unblock -> allow on the router" "allow" "$pol"
run keenetic is_blocked "$MAC_LAPTOP" 2>/dev/null && bad "is_blocked still true after unblock" || ok "is_blocked false after unblock"

# is_blocked against the mock canned state without touching it: phone is deny.
run keenetic is_blocked "$MAC_PHONE" && ok "is_blocked reads canned deny on phone" || bad "is_blocked missed phone deny"

# Slow lane in keenetic mode: the mock speaks the classic dialect, which has
# no per-client traffic-shape call, so slow must FAIL LOUDLY (non-zero, a
# clear message) and change nothing. A quiet no-op here is the bug ticket 10
# is written against: the parent believes in a slow lane the router never
# applied.
out=$(run keenetic slow "$MAC_LAPTOP" 2>&1); rc=$?
check "slow says it cannot shape on this router" "classic dialect" "$out"
[ $rc != 0 ] && ok "slow exits non-zero (rc=$rc)" || bad "slow rc=0"
pol=$("$R/bin/genkan-keenetic" get-policy "$MAC_LAPTOP")
check "slow changed nothing" "allow" "$pol"
out=$(run keenetic full "$MAC_LAPTOP" 2>&1); rc=$?
check "full says it cannot shape on this router" "classic dialect" "$out"
[ $rc != 0 ] && ok "full exits non-zero (rc=$rc)" || bad "full rc=0"

echo "== nft mode: the same verbs drive the gateway nft calls =="
# Stand-ins the suite controls. The fake docker answers BOTH exec shapes the
# dispatcher uses: psql (MAC -> canned addresses) and nft (a file-backed
# kids_block / slow_all, so is_blocked reads real state, not a stubbed truth).
mkdir -p "$WORK/bin" "$WORK/nft"
STATE="$WORK/nft"
cat > "$WORK/bin/docker" <<EOF
#!/usr/bin/env bash
# stand-in for: docker exec [-i] <container> (psql ... | nft ...)
args="\$*"
case "\$args" in
  *psql*) # the only query the seam asks is the MAC -> addresses resolution
    if [[ "\$args" == *"02:42:ac:11:00:09"* ]]; then
      printf '198.51.100.9\n'
    elif [[ "\$args" == *"02:42:ac:11:00:01"* ]]; then
      printf '198.51.100.11\n198.51.100.12\n'
    fi
    exit 0;;
  *nft*)
    set -- \$args          # ... exec <gw> nft <verb> <obj> <family> <table> <set> [ "{ ip }" ]
    while [ "\$1" != nft ]; do shift; done; shift
    verb="\$1"; setname="\$5"
    shift 5; elem="\$*"
    ip=\$(printf '%s' "\$elem" | tr -d '{ }')
    f="$WORK/nft/\$setname"; touch "\$f"
    case "\$verb" in
      list) cat "\$f";;
      add)    grep -qx "\$ip" "\$f" 2>/dev/null || echo "\$ip" >> "\$f";;
      delete) grep -vx "\$ip" "\$f" > "\$f.tmp" 2>/dev/null || :
              mv "\$f.tmp" "\$f";;
    esac; exit 0;;
esac
exit 1
EOF
chmod +x "$WORK/bin/docker"

: > "$STATE/kids_block"
out=$(run nft block "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 0 ] && ok "nft block exits 0" || bad "nft block rc=$rc: $out"
check "nft block added both addresses" $'198.51.100.11\n198.51.100.12' "$(cat "$STATE/kids_block")"
run nft is_blocked "$MAC_LAPTOP" && ok "nft is_blocked true" || bad "nft is_blocked false after block"

out=$(run nft unblock "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 0 ] && ok "nft unblock exits 0" || bad "nft unblock rc=$rc: $out"
[ ! -s "$STATE/kids_block" ] && ok "nft unblock emptied the set" || bad "kids_block not empty: $(cat "$STATE/kids_block")"
run nft is_blocked "$MAC_LAPTOP" 2>/dev/null && bad "nft is_blocked true after unblock" || ok "nft is_blocked false after unblock"

# Slow lane: nft mode really lands in slow_all.
: > "$STATE/slow_all"
out=$(run nft slow "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 0 ] && ok "nft slow exits 0" || bad "nft slow rc=$rc: $out"
check "nft slow filled slow_all" $'198.51.100.11\n198.51.100.12' "$(cat "$STATE/slow_all")"
run nft full "$MAC_LAPTOP" && ok "nft full exits 0" || bad "nft full rc=$?"
[ ! -s "$STATE/slow_all" ] && ok "nft full emptied slow_all" || bad "slow_all not empty"

echo "== the seam itself =="
out=$(env -u GENKAN_ENFORCER PATH="$WORK/bin:$PATH" PG_CONTAINER=enforce-test-pw GW_CONTAINER=enforce-test-gw \
     "$R/bin/genkan-enforce" block "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 0 ] && ok "no GENKAN_ENFORCER defaults to nft" || bad "default mode rc=$rc: $out"

out=$(env GENKAN_ENFORCER=bogus "$R/bin/genkan-enforce" block "$MAC_LAPTOP" 2>&1); rc=$?
[ $rc = 2 ] && check "unknown enforcer rejected" "must be nft or keenetic" "$out" || bad "bogus enforcer rc=$rc"

out=$("$R/bin/genkan-enforce" block "not-a-mac" 2>&1); rc=$?
[ $rc = 2 ] && check "bad MAC rejected before any backend runs" "not a MAC address" "$out" || bad "bad MAC rc=$rc"

# A MAC the database has never seen: block says so instead of faking success.
out=$(run nft block "02:42:ac:11:00:ff" 2>&1); rc=$?
[ $rc = 1 ] && check "unknown MAC warns" "no addresses known" "$out" || bad "unknown MAC rc=$rc: $out"

echo
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
