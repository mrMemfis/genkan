# AGENTS.md — harness for agent-driven development on this fork

`CLAUDE.md` is the project's source of truth for design rules, iron rules and
the test-suite map. **Read it first.** This file only adds the environment
harness: what this machine needs so an agent can actually run the
verification loop (change -> run the mapped suite -> iterate until green ->
commit).

## The loop

1. Read `CLAUDE.md`, then `DECISIONS.md` for anything you are about to touch.
2. Work on a branch off `main` (e.g. `harness/setup`, `fix/...`).
3. Make the change.
4. From `CLAUDE.md`'s "Iron rules" table, pick the suite(s) your change maps
   to and run them **one at a time** (several build a throwaway database or
   namespace with a fixed name; parallel runs collide and lie).
5. Iterate on real failures until the suite is 100% green. A suite that
   cannot run (missing root, missing tool) is NOT a pass — say so.
6. Commit per unit of work. Remotes: `upstream` is read-only
   (0800tim/genkan), `fork` (mrMemfis/genkan) is where branches get pushed.
   Push only to `fork`, only when asked.

## Environment prerequisites (this box: wubuntu)

- Docker, usable without sudo. A throwaway Postgres container named
  `postgres` must be running; most suites `docker exec` into it
  (override with `PG_CONTAINER=<name>`).
- Node.js 22+ (dashboard/portal suites are .mjs).
- Python 3.10+.
- Some suites need root (`test/firewall-test.sh`, `test/container-test.sh`,
  `test/release-test.sh`); the rest run as the plain user.

Before a session, run:

```bash
tools/dev-env-check.sh
```

It verifies the tools, (re)starts the throwaway Postgres container if
needed, and prints what is missing. Exit code 0 means the harness is ready.

## House rules carried over from CLAUDE.md (the short list)

- Never weaken segment isolation, DNS forcing, the fail-closed guard, or the
  safety net.
- No real household values (MACs, IPs, secrets) in tracked files. This repo
  is public upstream.
- Style: NZ English, plain language, no em/en dashes as punctuation.
- Never claim a half-built feature is built.
