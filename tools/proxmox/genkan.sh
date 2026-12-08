#!/usr/bin/env bash
# genkan:summary=Create a Proxmox VE LXC container and install Genkan inside it, in the community-scripts style.
# Copyright (c) 2026 mrMemfis
# License: MIT
# Source: https://github.com/mrMemfis/genkan
#
# Genkan LXC installer for Proxmox VE, written in the style of the
# community-scripts/ProxmoxVE helper scripts. Run it ON the Proxmox host:
#
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/mrMemfis/genkan/main/tools/proxmox/genkan.sh)"
#
# What it does:
#   1. creates a Debian 12 LXC (nesting on, so Docker runs inside)
#   2. installs Docker and the compose plugin in the container
#   3. clones the genkan repo and brings up the compose dev stack
#      (database, dashboard, portal, agent seat, mock router)
#
# What it does NOT do, and what YOU must configure after install (also
# marked CONFIGURE below where relevant):
#   * The production island gateway needs a physical kids NIC passed
#     through to the container and the host-side warden; that is a real
#     household install (deploy.sh, docs/OPERATIONS.md), not this script.
#   * The dev stack runs with GENKAN_DEMO=1: every control is a no-op and
#     the household is fictional. Point it at real state only after reading
#     README.md and docs/OPERATIONS.md.
#   * Keenetic enforcement needs your router's address and login in the
#     agent's environment (KEENETIC_URL/KEENETIC_USER/KEENETIC_PASSWORD);
#     the stack ships pointed at the mock router.
set -euo pipefail

# --- community-scripts style boilerplate -----------------------------------
APP="Genkan"
var_tags="parental-controls;self-hosted"
var_cpu="${VAR_CPU:-2}"
var_ram="${VAR_RAM:-2048}"
var_disk="${VAR_DISK:-8}"
var_os="${VAR_OS:-debian}"
var_version="${VAR_VERSION:-12}"
var_container="genkan"

YW="\033[33m"; GN="\033[1;92m"; RD="\033[01;31m"; BL="\033[36m"; CL="\033[m"
msg_info(){ echo -e " ${YW}⏳${CL} $1"; }
msg_ok(){   echo -e " ${GN}✓${CL} $1"; }
msg_warn(){ echo -e " ${YW}!${CL} $1"; }
msg_error(){ echo -e " ${RD}✗${CL} $1"; exit 1; }
header_info(){
  clear
  cat <<'HDR'
   ____             _                    _
  / ___| ___ _ __   | | ____ _ _ __   ___| |_
 | |  _ / _ \ '_ \  | |/ / _` | '_ \ / __| __|
 | |_| |  __/ | | |_|   < (_| | | | | (_| | |_
  \____|\___|_| |_(_)_|\_\__,_|_| |_|\___|\__|

  Self-hosted parental controls + learn-to-earn
HDR
}
catch_errors(){ msg_error "something went wrong; see the last lines above"; }
trap catch_errors ERR

# --- settings ---------------------------------------------------------------
# Defaults match the community-scripts pattern: sensible values, overridable
# from the environment, no interactive whiptail so the script also runs
# unattended (VAR_CPU=4 VAR_RAM=4096 bash -c ...).
header_info
command -v pct >/dev/null || msg_error "this script must run on a Proxmox VE host (pct not found)"

CT_ID="${CT_ID:-$(pvesh get /cluster/nextid)}"
CT_NAME="${CT_NAME:-$var_container}"
STORAGE="${STORAGE:-local-lvm}"
TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-local}"
echo -e " ${BL}Container:${CL} $CT_NAME (ID $CT_ID), ${var_cpu} cores, ${var_ram} MiB RAM, ${var_disk} GiB disk"

# --- build the container ----------------------------------------------------
msg_info "downloading the Debian $var_version template"
pveam update >/dev/null 2>&1 || true
TEMPLATE=$(pveam available --section system | awk '/debian-12-standard/ {print $2; exit}')
[ -n "$TEMPLATE" ] || msg_error "no debian-12 standard template found in pveam"
pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null
msg_ok "template ready"

msg_info "creating LXC $CT_ID ($CT_NAME)"
pct create "$CT_ID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$CT_NAME" --cores "$var_cpu" --memory "$var_ram" \
  --rootfs "${STORAGE}:${var_disk}" --net0 name=eth0,bridge=vmbr0,ip=dhcp \
  --features "nesting=1,keyctl=1" --unprivileged 1 --onboot 1 \
  --tags "$var_tags" >/dev/null
msg_ok "container created"

msg_info "starting $CT_ID"
pct start "$CT_ID"
sleep 5
msg_ok "container running"

# --- install inside the container -------------------------------------------
msg_info "installing Docker in the container"
pct exec "$CT_ID" -- bash -c '
  set -e
  apt-get update -qq
  apt-get install -y -qq curl git ca-certificates >/dev/null
  curl -fsSL https://get.docker.com | sh >/dev/null 2>&1
' >/dev/null
msg_ok "Docker installed"

# CONFIGURE: the repo and branch to install. Point REPO at your own fork if
# you keep one; everything after this line happens inside the container.
REPO="${GENKAN_REPO:-https://github.com/mrMemfis/genkan.git}"
BRANCH="${GENKAN_BRANCH:-main}"

msg_info "cloning genkan and bringing up the compose dev stack"
# DEV_BIND=0.0.0.0: inside a container 127.0.0.1 would be unreachable from
# the LAN. On a laptop the default loopback bind is the right one.
pct exec "$CT_ID" -- bash -c "
  set -e
  git clone --depth 1 --branch '$BRANCH' '$REPO' /opt/genkan >/dev/null 2>&1
  cd /opt/genkan
  DEV_BIND=0.0.0.0 docker compose --profile dev up -d --build >/dev/null
" >/dev/null
msg_ok "genkan dev stack is up"

CT_IP=$(pct exec "$CT_ID" -- hostname -I | awk '{print $1}')
echo
echo -e " ${GN}Done.${CL} Genkan is running in container $CT_ID ($CT_IP):"
echo -e "   dashboard:  ${BL}http://$CT_IP:8899${CL}  (demo mode: nothing is enforced)"
echo -e "   portal:     ${BL}http://$CT_IP:8890${CL}"
echo -e "   agent seat: ${BL}pct exec $CT_ID -- docker compose -f /opt/genkan/compose.yaml --profile dev exec dev-agent bash${CL}"
echo
echo -e " ${YW}Before real use (see the comments at the top of this script):${CL}"
echo "   - the dashboard runs with GENKAN_DEMO=1 against a fictional household"
echo "   - keenetic enforcement points at the mock router; set KEENETIC_URL,"
echo "     KEENETIC_USER and KEENETIC_PASSWORD in compose.yaml for a real router"
echo "   - the production island gateway (deploy.sh) needs a kids NIC passed"
echo "     through to this container; that step is not automated here"
