# Genkan on Proxmox VE

A community-scripts style helper that creates a Debian 12 LXC on a Proxmox
VE host and installs Genkan inside it.

## Usage

Run on the Proxmox host (as root):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/mrMemfis/genkan/main/tools/proxmox/genkan.sh)"
```

Defaults: 2 cores, 2 GiB RAM, 8 GiB disk, DHCP on vmbr0, unprivileged
container with nesting (so Docker runs inside). Override from the
environment, community-scripts style:

```bash
CT_ID=200 CT_NAME=genkan VAR_CPU=4 VAR_RAM=4096 VAR_DISK=16 \
  bash -c "$(wget -qLO - https://raw.githubusercontent.com/mrMemfis/genkan/main/tools/proxmox/genkan.sh)"
```

`GENKAN_REPO` and `GENKAN_BRANCH` select what gets cloned (default: this
repo, `main`).

## What you get

A container at `/opt/genkan` running the compose **dev stack**: Postgres
with the real schema and the fictional demo household, the parent
dashboard on `http://<container-ip>:8899`, the kids portal on
`http://<container-ip>:8890`, an agent seat (`dev-agent`) with the genkan
CLI, and the mock Keenetic router.

## What you must configure yourself

The installer says this too, and the script marks the same spots with
CONFIGURE comments:

- **It is demo mode.** `GENKAN_DEMO=1` means every control is a no-op and
  the household is fictional. That is the honest starting point: nothing
  on your network is touched.
- **A real router** needs `KEENETIC_URL`, `KEENETIC_USER` and
  `KEENETIC_PASSWORD` set for the agent (see `compose.yaml`, the
  `dev-agent` service) instead of the mock.
- **The production island gateway** (`deploy.sh`, the gateway container,
  the kids NIC) is a real household install and needs a physical NIC
  passed through to the container. This script does not do that; read
  `README.md` and `docs/OPERATIONS.md` first.
