#!/usr/bin/env bash
# DHIS2 on Proxmox VE: prototype of firstboot/dhis2-reidentify.sh (PLAN.md §5.2).
#
# Runs at every boot from dhis2-reidentify.service. It:
#   - detects a copy of a VM by its new SMBIOS UUID, and gives it its own
#     machine ID and SSH host keys if the copy still has the source's
#   - turns off a Cloudflare tunnel copied from the source (one tunnel per VM)
#   - keeps upstream's LXD port forward on the VM's current IPv4 address
# What it did goes to /var/lib/dhis2-stack/reidentify.json.
#
# Best effort by design: a failed step is noted and the rest still run.
set -Euo pipefail
export PATH="$PATH:/snap/bin"

STATE=/var/lib/dhis2-stack
ID_FILE=$STATE/identity.env
OUT=$STATE/reidentify.json
BRIDGE=${DHIS2_LXD_BRIDGE:-lxdbr1}
actions=()

note() {
  actions+=("$1")
  echo "dhis2-reidentify: $1"
}

route_field() {
  ip -4 route get 1.1.1.1 2>/dev/null |
    awk -v k="$1" '{for (i = 1; i < NF; i++) if ($i == k) {print $(i + 1); exit}}'
}

hostkey_fp() {
  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | awk '{print $2}'
}

wait_for_address() {
  local i ip
  for ((i = 0; i < 60; i++)); do
    ip=$(route_field src)
    if [[ -n $ip ]]; then
      printf '%s\n' "$ip"
      return 0
    fi
    sleep 2
  done
  return 1
}

mkdir -p "$STATE"
uuid=$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || echo unknown)
UUID="" HOSTKEY_FP=""
if [[ -f $ID_FILE ]]; then
  # shellcheck disable=SC1090
  source "$ID_FILE"
fi
prev_uuid=$UUID
clone=no
sealed=no

if [[ -f $STATE/sealed ]]; then
  sealed=yes
  clone=yes
  rm -f "$STATE/sealed"
  note "first boot after sealing: SSH host keys and machine ID were made new at boot"
elif [[ -n $prev_uuid && $prev_uuid != "$uuid" ]]; then
  clone=yes
  note "SMBIOS UUID changed from ${prev_uuid}: this VM is a copy"
  rm -f /etc/machine-id
  if systemd-machine-id-setup >/dev/null 2>&1; then
    systemctl restart systemd-journald.service >/dev/null 2>&1 || true
    note "new machine ID $(cat /etc/machine-id)"
  else
    note "could not create a new machine ID"
  fi
  if [[ -n $HOSTKEY_FP && $(hostkey_fp) == "$HOSTKEY_FP" ]]; then
    rm -f /etc/ssh/ssh_host_*key*
    ssh-keygen -A >/dev/null
    systemctl restart ssh.service >/dev/null 2>&1 || true
    note "new SSH host keys (the copy still had the source's)"
  else
    note "SSH host keys already differ from the source (cloud-init made new ones)"
  fi
  # A DHCP lease requested with the old machine ID would be the source's lease.
  if grep -qs 'dhcp4: true' /etc/netplan/*.yaml; then
    iface=$(route_field dev)
    if [[ -n $iface ]] && networkctl renew "$iface" >/dev/null 2>&1; then
      sleep 5
      note "renewed the DHCP lease on ${iface} with the new machine ID"
    fi
  fi
fi

if [[ $clone == yes ]] && systemctl is-enabled --quiet cloudflared.service 2>/dev/null; then
  systemctl disable --now cloudflared.service >/dev/null 2>&1 || true
  note "Cloudflare tunnel turned off: each VM needs its own tunnel"
fi

ip_now=$(wait_for_address || true)
if [[ -z $ip_now ]]; then
  note "no IPv4 address; the LXD forward was not checked"
elif ! command -v lxd >/dev/null 2>&1; then
  note "LXD is not installed yet"
elif ! lxd waitready --timeout=300 >/dev/null 2>&1; then
  note "LXD did not become ready; the forward was not checked"
else
  forwards=$(lxc network forward list "$BRIDGE" -f json 2>/dev/null || echo '[]')
  mapfile -t rows < <(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1]) or []
except Exception:
    data = []
for f in data:
    ports = f.get("ports") or []
    if not ports:
        print("%s\t-\t-\t-\t-" % f.get("listen_address"))
    for p in ports:
        print("%s\t%s\t%s\t%s\t%s" % (f.get("listen_address"), p.get("protocol"), p.get("listen_port"),
                                      p.get("target_address"), p.get("target_port") or p.get("listen_port")))
' "$forwards")
  listens=$(printf '%s\n' "${rows[@]}" | cut -f1 | grep -v '^$' | sort -u || true)
  if [[ -z $listens ]]; then
    note "no LXD forward yet (DHIS2 is not deployed)"
  elif grep -qxF "$ip_now" <<<"$listens"; then
    note "the LXD forward already listens on ${ip_now}"
  else
    if lxc network forward create "$BRIDGE" "$ip_now" >/dev/null 2>&1; then
      moved=()
      for row in "${rows[@]}"; do
        IFS=$'\t' read -r _ proto lport taddr tport <<<"$row"
        [[ $proto == - ]] && continue
        if lxc network forward port add "$BRIDGE" "$ip_now" "$proto" "$lport" "$taddr" "$tport" >/dev/null 2>&1; then
          moved+=("${proto}/${lport}")
        fi
      done
      note "LXD forward re-created on ${ip_now} (ports: ${moved[*]:-none})"
      addrs=$(ip -4 -o addr show)
      while IFS= read -r old; do
        [[ -n $old ]] || continue
        if ! grep -qF " ${old}/" <<<"$addrs"; then
          lxc network forward delete "$BRIDGE" "$old" >/dev/null 2>&1 &&
            note "removed the forward on the old address ${old}"
        fi
      done <<<"$listens"
    else
      note "could not create an LXD forward on ${ip_now}"
    fi
  fi
fi

cat >"$ID_FILE" <<EOF
UUID='${uuid}'
HOSTKEY_FP='$(hostkey_fp)'
IP='${ip_now}'
EOF

ACTIONS=$(printf '%s\n' "${actions[@]}") CLONE=$clone SEALED=$sealed UUID_NOW=$uuid \
  UUID_PREV=$prev_uuid IP_NOW=$ip_now python3 -c '
import json, os, time
print(json.dumps({
    "time": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    "copy": os.environ["CLONE"] == "yes",
    "sealed_template": os.environ["SEALED"] == "yes",
    "uuid": os.environ["UUID_NOW"],
    "previous_uuid": os.environ["UUID_PREV"] or None,
    "ip": os.environ["IP_NOW"] or None,
    "actions": [a for a in os.environ["ACTIONS"].splitlines() if a],
}, indent=2))' >"$OUT"
exit 0
