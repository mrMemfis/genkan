#!/usr/bin/env bash
# dev-env-check.sh: verify (and partly repair) the agent dev harness on this box.
# Exit 0 = ready to run the test suites. Safe to re-run.
set -u

fail=0
say(){  printf '%s\n' "$1"; }
ok(){   printf '  \033[32mOK\033[0m    %s\n' "$1"; }
bad(){  printf '  \033[31mMISS\033[0m  %s\n' "$1"; fail=1; }

say "Tools"
for t in git docker node python3; do
  command -v "$t" >/dev/null && ok "$t ($("$t" --version 2>/dev/null | head -1))" \
    || bad "$t not found"
done

if command -v node >/dev/null; then
  major=$(node -e 'console.log(process.versions.node.split(".")[0])')
  [ "$major" -ge 22 ] && ok "node major >= 22" || bad "node $major too old, need 22+"
fi

say "Docker"
if docker ps >/dev/null 2>&1; then
  ok "docker usable without sudo"
else
  bad "docker needs sudo or is not running"
fi

say "Throwaway Postgres (PG_CONTAINER=${PG_CONTAINER:-postgres})"
PG="${PG_CONTAINER:-postgres}"
if docker ps --format '{{.Names}}' | grep -qx "$PG"; then
  ok "container '$PG' is running"
elif docker ps -a --format '{{.Names}}' | grep -qx "$PG"; then
  docker start "$PG" >/dev/null && ok "container '$PG' started" || bad "could not start '$PG'"
else
  say "  no container '$PG' — creating postgres:16-alpine"
  if docker run -d --name "$PG" -e POSTGRES_PASSWORD=postgres postgres:16-alpine >/dev/null 2>&1; then
    ok "container '$PG' created"
  else
    bad "could not create container '$PG' (pull postgres:16-alpine by hand?)"
  fi
fi

# Wait for readiness, then confirm psql works the way the suites use it.
if docker ps --format '{{.Names}}' | grep -qx "$PG"; then
  for _ in $(seq 1 15); do
    docker exec "$PG" pg_isready -U postgres >/dev/null 2>&1 && break
    sleep 1
  done
  if docker exec -i "$PG" psql -U postgres -tAc "SELECT 1" >/dev/null 2>&1; then
    ok "psql via docker exec works"
  else
    bad "container up but psql not answering"
  fi
fi

say "Suites needing root (informational)"
for s in test/firewall-test.sh test/container-test.sh test/release-test.sh; do
  [ -f "$s" ] && say "  $s"
done

echo
[ "$fail" = 0 ] && say "Harness READY" || { say "Harness INCOMPLETE"; exit 1; }
