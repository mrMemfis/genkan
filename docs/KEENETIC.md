# Running Genkan against a Keenetic router

Genkan's default enforcement point is its own gateway container: a network
namespace with the kids' NIC in it, an nftables table, and a reconciler that
rebuilds the firewall from Postgres every fifteen seconds. Some households
already have a Keenetic router doing the job of "which devices exist and what
may they reach", and would rather Genkan drove that router than built a
second network. That is what keenetic mode is: the same database, the same
CLI, the same portal, with the router as the enforcement point instead of
the gateway container.

**Status: the core flow works and is tested; it is not the shipped default
and nothing installs it for you.** Block and unblock, device import, time
metering from the router's own counters, and fail-open alerting when the
router stops answering all work and have test suites. The slow lane does
not (see below), shared-device cuts, the dinner pause and the whole-house
cut still only record state in the database, and no systemd timer is
installed for the reconcile: scheduling it is your step, described below.
Say it plainly: a keenetic household gets on/off control with time budgets,
not the whole feature set.

## How it fits together

Postgres stays the desired state; the router is a projection of it. The
portal, the meter and the CLI write `category_state` exactly as they always
have, and a worker, `bin/genkan-keenetic-reconcile`, plays the role the
gateway container's reconciler plays in nft mode: it reads who should be
blocked and flips the router's per-device internet policy to match, through
the enforcement seam (`bin/genkan-enforce`, chosen by `GENKAN_ENFORCER`).
One writer to the router means every control is wired at once, and a
hand-flipped router policy is pulled back to what the database says on the
next run, the same semantics as the nft set.

The device key is the MAC address, because it is the only key both backends
share.

## Before you start

- A Keenetic router (any Giga/Kn-series running NDMS with the RCI API
  reachable from the Genkan box). The box talks to it over HTTP on the LAN;
  that login is the keys to the kingdom, so the router should be on a
  network you trust and the password long.
- The router's admin login. NDMS has one login for the RCI API and it is
  the router's own, so there is no lesser account to hand Genkan. Treat
  the password accordingly.
- The Genkan stack deployed as usual (Postgres, schema, dashboard). The
  gateway container is not needed in this mode; what you must have running
  is the database and the dashboard.

## Step 1: tell the box about the router

Copy `secrets.env.example` to `secrets.env` if you have not already, and set:

    GENKAN_ENFORCER=keenetic
    KEENETIC_URL=http://192.168.1.1
    KEENETIC_USER=admin
    KEENETIC_PASSWORD=your-router-password

`KEENETIC_URL` is the router's base address with no path: the client
appends `/auth` and `/rci/` itself, and a trailing path breaks that. The
default for `GENKAN_ENFORCER` is `nft`, so without the first line nothing
changes anywhere.

The systemd units for the background workers read `secrets.env` as their
`EnvironmentFile`, so the meter and anything else you schedule picks these
values up without further plumbing. For one-off commands run them with the
variables in the environment, for example:

    set -a; . ./secrets.env; set +a
    genkan-keenetic-import

The login is challenge-response (NDMS issues a realm and a challenge, the
client answers a hash), handled entirely inside
`bin/genkan-keenetic-lib.sh`. You never compute it by hand.

Two NDMS dialects are supported and auto-detected (`KEENETIC_DIALECT` forces
one): classic Keenetic Giga/Kn-series, and hopper-family firmware (Netcraze
Hopper and similar NDMS forks), which differ in the login handshake
(GET vs POST for the challenge, authorized session cookie vs ndm_auth) and
in query shape (GET /rci/<path> vs POSTed JSON arrays). Commands are the
same JSON-object POST on both; device access reads and writes, import and
traffic counters work on either. Note that hopper-family routers report
offline registered devices with no IP at all; such devices import with a
NULL reserved_ip and sync their address when they next come online.

## Step 2: import the router's devices

The router is the household's own register of which devices exist: every
phone, laptop and console registered on it shows up in its hotspot list.
Pull that register into Genkan:

    genkan-keenetic-import

Each device lands as an unassigned row (no child attached). Re-running the
command is safe and is meant to be run again: it is keyed by MAC, so a new
device inserts a row and a renamed or re-addressed one updates in place,
and a device you deliberately forgot with `genkan forget` stays forgotten.
Only imported devices are ever managed: a router device Genkan has never
imported keeps whatever policy you set on the router by hand.

## Step 3: bind devices to children, by hand, in the dashboard

Binding a device to a child is a parent's act and stays manual, exactly as
it is for devices the network scanner finds. Open the dashboard's Devices
page and assign each imported device to a child (or mark it shared). This
is deliberate: the router knows what a device is called, not whose it is,
and an import that guessed ownership would hand a child's time budget to
the wrong row.

## Step 4: schedule the reconcile

`genkan-keenetic-reconcile` is the oneshot that projects the database onto
the router. Nothing installs a timer for it, because no deployed household
ran keenetic mode when this was written, so create one yourself. A cron
line every minute works:

    * * * * * root set -a; . /path/to/secrets.env; set +a; /path/to/genkan/bin/genkan-keenetic-reconcile

Run it by hand once first and watch it work: block a child from the
dashboard or with `genkan off <child>`, run the reconcile, and check the
router shows the device denied. Then unblock and check it comes back. Both
directions reconcile, so the check is worth doing once before you trust a
timer with it.

A run that cannot reach the router exits non-zero the first time and then
backs off (30 seconds doubling to 5 minutes), so a timer does not hammer a
dead router and does not go red every tick for an outage you already know
about.

## Metering: time is counted from the router's own counters

In keenetic mode there is no gateway seeing the traffic, so `genkan-meter`
reads the router's per-device traffic counters instead and charges a device
that moved a meaningful number of bytes since the last tick. The first tick
after you switch modes is a baseline and charges nobody: historic bytes are
not screen time. From then on the usual rules apply unchanged, because the
meter writes the same `category_state` the nft household writes.

## What a dead router does

Fail open, and say so. If the router stops answering, nothing changes: no
policy flip, no minute charged, no device cut because the box itself is
confused. The first failed read raises one `router-down` alert through the
normal notification routes, the first success after the outage raises one
`router-up`, and the reconcile then catches the router up in both
directions: a block you set while it was down lands, and so does an
unblock. The reasoning (why not fail closed, why one alert and not sixty)
is in [../DECISIONS.md](../DECISIONS.md), "A dead router fails open, and
says so".

## The slow lane is nft-only

The slow lane (drop a child to a trickle instead of cutting them off) is an
nftables concept end to end: the `slow_all` set, the throttle chain, and the
schema that feeds them. There is no NDMS call behind the enforcement seam
for per-client shaping, so in keenetic mode `genkan slow` and `genkan full`
log a warning and change nothing. Nobody's speed is touched.

Keenetic per-client rate limiting (the NDMS shaper) is a documented future
option: the router can shape per client, so a future ticket could wire the
slow lane to it. Until that exists, a keenetic household has on and off,
not slow.

## Checking your work

The keenetic flow is covered by suites you can run against the mock router
in this repo, no hardware needed:

    test/keenetic-client-test.sh     the RCI login and reads, against the mock
    test/keenetic-import-test.sh     the device import, idempotence included
    test/keenetic-flow-test.sh       import, metering, block and lift, end to end
    test/keenetic-failopen-test.sh   a dead router fails open and alerts once
    test/enforcer-test.sh            the seam itself, both backends

The dev compose profile (`docker compose --profile dev up -d`) brings up
the whole application with a mock router wired in, so you can walk the
steps above against the mock before pointing them at the real thing.
