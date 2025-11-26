#!/usr/bin/env bash
set -euo pipefail

# ---------- Utility ----------
err() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "=> $*"; }

# ---------- Template detection ----------
info "Looking for an Ubuntu 24.04 template in local:vztmpl..."
TEMPLATE=$(pvesm list local | grep 'vztmpl/ubuntu-24.04' | awk '{print $1}' | head -n1 || true)
if [ -z "$TEMPLATE" ]; then
  err "No Ubuntu 24.04 template found in storage 'local'. Place one in local:vztmpl and re-run."
fi
info "Using template: $TEMPLATE"

# ---------- Params ----------
read -p "Container ID (ex: 69) : " VMID
read -p "Container Name (ex: gitlab) : " HOSTNAME
read -p "Number of CPU (ex: 4) : " CPU
read -p "Number of RAM, in MB (ex: 8192) : " RAM
read -p "Boot disk size, in GB (ex: 20) : " BOOTDISK
read -p "Data disk size (opt) in GB (ex: 250) : " OPT_SIZE
read -p "Log disk size in GB (ex: 10) : " LOG_SIZE
read -p "Config disk size in GB (ex: 1) : " ETC_SIZE
read -p "Container IP (ex: 192.168.3.69/24) : " CT_IP
read -p "Gateway (ex: 192.168.3.1) : " GATEWAY
read -p "DNS server (ex: 192.168.3.2) : " DNS
read -p "Your Gitlab URL (ex: https://gitlab.mylab.lan) : " GITLAB_URL
read -p "Enter your LVM (non thin) storage VG name (ex: LVM-NVME) : " STORAGE

# ---------- Basic validations ----------
if ! vgs "$STORAGE" >/dev/null 2>&1; then
  err "VG '${STORAGE}' not found (check 'vgs')."
fi

# Check that VMID is not already used
if pct status "$VMID" >/dev/null 2>&1; then
  err "Container ID $VMID already exists. Pick another VMID."
fi

# ---------- Create container (rootfs on local-lvm thin) ----------
info "Creating LXC $VMID with rootfs on local-lvm (${BOOTDISK}G)..."
pct create "$VMID" "$TEMPLATE" \
  --hostname "$HOSTNAME" \
  --cores "$CPU" \
  --memory "$RAM" \
  --rootfs local-lvm:${BOOTDISK} \
  --net0 name=eth0,bridge=vmbr0,ip="$CT_IP",gw="$GATEWAY",type=veth \
  --nameserver "$DNS" \
  --unprivileged 0 \
  --features nesting=1,keyctl=1

# ---------- LV helper ----------
mk_lv_if_missing() {
  local lv_path="/dev/${STORAGE}/$1"
  local size_g="$2"

  if lvdisplay "$lv_path" >/dev/null 2>&1; then
    info "LV $lv_path already exists. Skipping creation."
  else
    info "Creating LV $lv_path (${size_g}G)..."
    lvcreate -L "${size_g}G" -n "$1" "$STORAGE" || err "lvcreate failed for $lv_path"
  fi

  # If not formatted, format as ext4
  if blkid -o value -s TYPE "$lv_path" >/dev/null 2>&1; then
    info "$lv_path already has filesystem: $(blkid -o value -s TYPE "$lv_path")"
  else
    info "Formatting $lv_path as ext4..."
    wipefs -a "$lv_path"
    mkfs.ext4 -F "$lv_path" >/dev/null || err "mkfs failed on $lv_path"
  fi
}

# ---------- Create LVs: etc, log, opt ----------
LV_ETC="vm-${VMID}-gitlab-etc"
LV_LOG="vm-${VMID}-gitlab-log"
LV_OPT="vm-${VMID}-gitlab-opt"

mk_lv_if_missing "$LV_ETC" "$ETC_SIZE"
mk_lv_if_missing "$LV_LOG" "$LOG_SIZE"
mk_lv_if_missing "$LV_OPT" "$OPT_SIZE"

# ---------- Attach LVs directly to container (no host mount, no fstab) ----------
info "Attaching LVs directly into container $VMID..."
pct set "$VMID" \
  -mp0 "/dev/${STORAGE}/${LV_ETC},mp=/etc/gitlab" \
  -mp1 "/dev/${STORAGE}/${LV_LOG},mp=/var/log/gitlab" \
  -mp2 "/dev/${STORAGE}/${LV_OPT},mp=/var/opt/gitlab"

# ---------- Start container ----------
info "Starting container $VMID..."
pct start "$VMID"

# ---------- Install deps inside container (idempotent) ----------
info "Installing prerequisites inside container..."
pct exec "$VMID" -- bash -lc "DEBIAN_FRONTEND=noninteractive apt update && DEBIAN_FRONTEND=noninteractive apt install -y curl ca-certificates tzdata openssh-server gnupg locales"

# ---------- Ensure locales inside container ----------
info "Generating locales inside container..."
pct exec "$VMID" -- bash -lc "sed -n 's/^# //p' /etc/locale.gen | grep -q '^en_US.UTF-8' || echo 'en_US.UTF-8 UTF-8' >> /etc/locale.gen || true"
pct exec "$VMID" -- bash -lc "locale-gen en_US.UTF-8 && update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8"

# ---------- Install GitLab CE ----------
info "Installing GitLab CE (this may take a while)..."
pct exec "$VMID" -- bash -lc "curl -m 30 -sS https://packages.gitlab.com/install/repositories/gitlab/gitlab-ce/script.deb.sh | bash"
pct exec "$VMID" -- bash -lc "EXTERNAL_URL='${GITLAB_URL}' DEBIAN_FRONTEND=noninteractive apt install -y gitlab-ce" || true

# Reconfigure / restart (ignore non-fatal failures from sysctl in LXC)
info "Reconfiguring GitLab (may show sysctl warnings — expected in LXC)..."
pct exec "$VMID" -- gitlab-ctl reconfigure || true
pct exec "$VMID" -- gitlab-ctl restart || true

# ---------- Firewall inside container (non-interactive) ----------
info "Configuring ufw inside container..."
pct exec "$VMID" -- bash -lc "ufw allow 22/tcp && ufw allow 80/tcp && ufw allow 443/tcp && ufw --force enable" || true

# ---------- Final info ----------
echo
echo "========================================================="
echo " GitLab CE LXC #$VMID created."
echo " Template        : $TEMPLATE"
echo " Hostname        : $HOSTNAME"
echo " GitLab URL      : $GITLAB_URL"
echo " LVs created/used:"
echo "  - /dev/${STORAGE}/${LV_ETC}  -> /etc/gitlab  (size ${ETC_SIZE}G)"
echo "  - /dev/${STORAGE}/${LV_LOG}  -> /var/log/gitlab  (size ${LOG_SIZE}G)"
echo "  - /dev/${STORAGE}/${LV_OPT}  -> /var/opt/gitlab  (size ${OPT_SIZE}G)"
echo
echo "To get initial root password (if created):"
echo "  pct exec $VMID -- cat /etc/gitlab/initial_root_password || true"
echo
echo "To reconfigure or restart GitLab:"
echo "  pct exec $VMID -- gitlab-ctl reconfigure"
echo "  pct exec $VMID -- gitlab-ctl restart"
echo "========================================================="
