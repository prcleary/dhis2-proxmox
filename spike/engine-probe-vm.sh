#!/usr/bin/env bash
# DHIS2 on Proxmox VE: Phase 0.8 engine probe (PLAN.md §9).
#
# A minimal community-scripts style VM script, loaded the way vm/dhis2-vm.sh
# will be: from this repository, with the community-scripts engine pinned to a
# commit. It creates a small Ubuntu 24.04 VM without DHIS2 to check:
#   - the engine's wizard, including its vCPU, RAM and disk prompts
#   - unattended runs (VM_UNATTENDED=1 with VM_* overrides)
#   - static or DHCP addressing through CLOUDINIT_* (or var_dhis2_ip)
#   - a replacement for the engine's Proxmox VE version check
#   - a first-boot unit (vm_firstboot_unit), followed through the guest agent
#
#   bash engine-probe-vm.sh                                       # wizard
#   VM_UNATTENDED=1 VM_VMID=8195 var_dhis2_ip=dhcp bash engine-probe-vm.sh
#   DHIS2_PROBE_GATE_ONLY=1 DHIS2_FAKE_PVE_VERSION=9.9 bash engine-probe-vm.sh

ENGINE_REF="${ENGINE_REF:-1f3cda418c0db6e48905da7db0d7601e1f1f8d27}"
TESTED_PVE="${TESTED_PVE:-9.3}"
COMMUNITY_SCRIPTS_CORE_URL="${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/${ENGINE_REF}}"
export ENGINE_REF TESTED_PVE COMMUNITY_SCRIPTS_CORE_URL
# Naming this repository as the source makes the engine show its notice about
# unofficial sources, as the real script will.
if [[ -n "${DHIS2_PROXMOX_URL:-}" ]]; then
  export COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-$DHIS2_PROXMOX_URL}"
fi

# shellcheck disable=SC1090
source <(curl -fsSL --retry 3 "${COMMUNITY_SCRIPTS_CORE_URL}/pve/vm-core.func")
if ! declare -f load_functions >/dev/null 2>&1; then
  echo "Could not load the community-scripts engine from ${COMMUNITY_SCRIPTS_CORE_URL}" >&2
  exit 1
fi
load_functions

# The engine refuses Proxmox VE releases newer than it knows. Accept what it
# accepts plus newer 9.x releases (with a warning until they are tested), and
# refuse a new major release until it has been tested.
pve_check() {
  local ver major minor tested_major tested_minor
  ver="${DHIS2_FAKE_PVE_VERSION:-$(pveversion | awk -F'/' '{print $2}' | awk -F'-' '{print $1}')}"
  PVEVERSION="${PVEVERSION:-$ver}"
  if [[ ! "$ver" =~ ^([0-9]+)\.([0-9]+) ]]; then
    msg_error "Could not read the Proxmox VE version ('${ver}')"
    exit 105
  fi
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  tested_major="${TESTED_PVE%%.*}"
  tested_minor="${TESTED_PVE#*.}"
  if ((major == 8)) || { ((major == tested_major)) && ((minor <= tested_minor)); }; then
    return 0
  fi
  if ((major == tested_major)); then
    msg_warn "Proxmox VE ${ver} is newer than ${TESTED_PVE}, the newest release this script was tested on; continuing"
    return 0
  fi
  msg_error "Proxmox VE ${ver} is not supported yet: this script was tested up to ${TESTED_PVE}"
  exit 105
}

if [[ "${DHIS2_PROBE_GATE_ONLY:-0}" == "1" ]]; then
  pve_check
  msg_ok "Proxmox VE version check passed (${PVEVERSION})"
  exit 0
fi

# Read by the engine's functions
# shellcheck disable=SC2034
APP="DHIS2 Probe"
# shellcheck disable=SC2034
APP_TYPE="vm"
# shellcheck disable=SC2034
NSAPP="dhis2-probe"
GEN_MAC=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
METHOD=""
USE_CLOUD_INIT="yes"
# shellcheck disable=SC2034
CLOUDINIT_REQUIRED=1
THIN="discard=on,ssd=1,"
FOLLOWED="no"
CIUPGRADE_FROM_ENGINE=""

header_info
echo -e "\n Loading..."

set -Eeo pipefail
shopt -s inherit_errexit
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'exit 130' SIGINT
trap 'exit 143' SIGTERM

TEMP_DIR=$(mktemp -d)
pushd "$TEMP_DIR" >/dev/null

vm_preflight
vm_require_tools virt-customize jq

# First free ID in the plan's lab range (8100-8199), else the engine's choice
next_lab_vmid() {
  local id
  for ((id = 8100; id <= 8199; id++)); do
    if ! grep -q "\"${id}\":" /etc/pve/.vmlist 2>/dev/null && [[ ! -e "/etc/pve/qemu-server/${id}.conf" ]]; then
      echo "$id"
      return 0
    fi
  done
  get_valid_nextid
}

default_settings() {
  vm_apply_machine_type "q35"
  VMID="$(next_lab_vmid)"
  DISK_SIZE="10G"
  DISK_CACHE=""
  HN="dhis2-probe"
  CPU_TYPE=" -cpu host"
  CORE_COUNT="2"
  RAM_SIZE="2048"
  BRG="vmbr0"
  MAC="$GEN_MAC"
  VLAN=""
  MTU=""
  START_VM="yes"
  METHOD="default"
  vm_echo_default_settings
}

advanced_settings() {
  METHOD="advanced"
  vm_apply_machine_type "q35"
  CPU_TYPE=" -cpu host"
  DISK_CACHE=""
  MAC="$GEN_MAC"
  MTU=""
  vm_prompt_vmid "${VMID:-$(next_lab_vmid)}"
  vm_prompt_hostname "dhis2-probe"
  vm_prompt_cpu_cores "2"
  vm_prompt_ram "2048"
  vm_prompt_disk_size "10G"
  vm_prompt_bridge "vmbr0"
  vm_prompt_vlan
  vm_prompt_start_vm "yes"
  if vm_confirm_advanced_settings "Ready to create the DHIS2 probe VM?"; then
    echo -e "${CREATING}${BOLD}${DGN}Creating the DHIS2 probe VM with the settings above${CL}"
  else
    header_info
    echo -e "${ADVANCED}${BOLD}${RD}Using Advanced Settings${CL}"
    advanced_settings
  fi
}

# var_dhis2_ip=<address/prefix>|dhcp (with var_dhis2_gw) overrides the wizard,
# as the plan's unattended examples do.
apply_dhis2_ip() {
  case "${var_dhis2_ip:-}" in
  "") return 0 ;;
  dhcp) CLOUDINIT_NETWORK_MODE="dhcp" ;;
  *)
    CLOUDINIT_NETWORK_MODE="static"
    CLOUDINIT_IP="$var_dhis2_ip"
    CLOUDINIT_GW="${var_dhis2_gw:?var_dhis2_gw is needed with a static var_dhis2_ip}"
    ;;
  esac
  export CLOUDINIT_NETWORK_MODE CLOUDINIT_IP CLOUDINIT_GW
  echo -e "${NETWORK}${BOLD}${DGN}Network: ${BGN}${CLOUDINIT_NETWORK_MODE}${CLOUDINIT_IP:+ ${CLOUDINIT_IP} via ${CLOUDINIT_GW}}${CL}"
}

# Prints the first-boot unit's journal as it grows, read through the guest agent
follow_firstboot() {
  local unit="dhis2-probe-firstboot.service" out total seen=0 deadline=$((SECONDS + 900))
  [[ "${START_VM:-yes}" == "yes" ]] || return 0
  msg_info "Waiting for the guest agent"
  if ! vm_wait_guest_agent "$VMID" 300; then
    msg_warn "The guest agent did not answer within 5 minutes"
    FOLLOWED="no guest agent"
    return 0
  fi
  msg_ok "The guest agent answers"
  echo -e "${INFO}${BOLD}${DGN}First-boot progress, read through the guest agent:${CL}"
  while ((SECONDS < deadline)); do
    out="$(vm_guest_exec "$VMID" 20 -- journalctl -u "$unit" -o cat --no-pager 2>/dev/null)" || true
    total="$(printf '%s\n' "$out" | grep -c . || true)"
    if ((total > seen)); then
      printf '%s\n' "$out" | grep . | tail -n +"$((seen + 1))" | sed 's/^/      /' || true
      seen="$total"
    fi
    if vm_guest_exec "$VMID" 10 -- test -f "$FIRSTBOOT_MARKER" >/dev/null 2>&1; then
      FOLLOWED="yes (${seen} journal lines)"
      msg_ok "The first-boot unit finished"
      return 0
    fi
    sleep 5
  done
  FOLLOWED="timed out"
  msg_warn "The first-boot unit did not finish within 15 minutes"
}

vm_start_script "Use Default Settings?\n\nDefaults:\n• 2 vCPU, 2 GB RAM, 10 GB disk\n• Ubuntu 24.04 with Cloud-Init\n• Network: ${var_dhis2_ip:-DHCP}" 14 62
vm_prompt_cloud_init root
apply_dhis2_ip
if [[ "${USE_CLOUD_INIT:-no}" != "yes" ]]; then
  msg_error "This probe needs Cloud-Init: Ubuntu cloud images are configured through it"
  exit 1
fi

vm_select_storage "$HN"
vm_define_disk_references 2

URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
CACHE_FILE="$(vm_image_cache_path "$URL")"
vm_fetch_image "$URL" "$CACHE_FILE" --cache --min-bytes $((300 * 1024 * 1024)) || exit 115
WORK_FILE="$TEMP_DIR/dhis2-probe.qcow2"
cp "$CACHE_FILE" "$WORK_FILE"

export LIBGUESTFS_BACKEND_SETTINGS=dns=8.8.8.8,1.1.1.1
vm_prepare_cloud_image "$WORK_FILE" "$HN" || true

# Stands in for firstboot/dhis2-firstboot.sh: some progress lines, then facts.
FIRSTBOOT_TMP="$TEMP_DIR/dhis2-probe-firstboot.sh"
cat >"$FIRSTBOOT_TMP" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "dhis2-probe: first boot started"
for step in 1 2 3 4 5 6; do
  echo "dhis2-probe: working (${step}/6)"
  sleep 5
done
mkdir -p /var/lib/dhis2-probe
ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' || true)
printf '{"finished":"%s","uuid":"%s","machine_id":"%s","ip":"%s"}\n' \
  "$(date -Is)" "$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || echo unknown)" \
  "$(cat /etc/machine-id)" "${ip:-none}" >/var/lib/dhis2-probe/firstboot.json
echo "dhis2-probe: first boot finished"
EOF
vm_firstboot_unit "$WORK_FILE" dhis2-probe-firstboot "$FIRSTBOOT_TMP" \
  --description "DHIS2 probe: first boot" --cloud-init "$USE_CLOUD_INIT" || exit 1
FIRSTBOOT_MARKER="$VM_FIRSTBOOT_MARKER"

vm_claim_vmid
msg_info "Creating the DHIS2 probe VM"
# MACHINE and CPU_TYPE hold " -machine q35" and " -cpu host", split on purpose (as in the engine's own scripts)
# shellcheck disable=SC2086
qm create "$VMID" -agent 1${MACHINE} -tablet 0 -bios ovmf${CPU_TYPE} -cores "$CORE_COUNT" -memory "$RAM_SIZE" \
  -name "$HN" -tags "dhis2;dhis2-lab;dhis2-probe" -net0 "virtio,bridge=$BRG,macaddr=$MAC$VLAN$MTU" \
  -onboot 0 -ostype l26 -scsihw virtio-scsi-pci >/dev/null
vm_mark_created
msg_ok "Created the VM"

vm_alloc_efi_disk "$DISK0"
vm_import_disk "$VMID" "$WORK_FILE" "$STORAGE"
DISK_OPTIONS="${DISK_CACHE}${THIN}"
DISK_OPTIONS="${DISK_OPTIONS%,}"
ROOT_DISK="$VM_IMPORTED_DISK"
[[ -n "$DISK_OPTIONS" ]] && ROOT_DISK="${ROOT_DISK},${DISK_OPTIONS}"
msg_info "Attaching the EFI and root disks"
qm set "$VMID" --efidisk0 "${DISK0_REF}${FORMAT}" --scsi0 "$ROOT_DISK" --boot order=scsi0 --serial0 socket >/dev/null
msg_ok "Attached the EFI and root disks"
vm_resize_disk "scsi0" "$DISK_SIZE"
qm set "$VMID" --description "DHIS2 Phase 0 engine probe (dhis2-proxmox), engine ${ENGINE_REF:0:12}" >/dev/null
# Extra tags from the wizard (VM_TAGS); the engine applies them in set_description.
if declare -f _vm_apply_tags >/dev/null 2>&1; then
  _vm_apply_tags
fi

vm_provision "$VMID"
CIUPGRADE_FROM_ENGINE="$(qm config "$VMID" | sed -n 's/^ciupgrade: //p')"
qm set "$VMID" --ciupgrade 0 >/dev/null
msg_ok "Cloud-Init package upgrade off (the engine had set ${CIUPGRADE_FROM_ENGINE:-nothing}); DHIS2's playbook upgrades packages itself"

vm_start_vm "DHIS2 probe VM"
follow_firstboot
vm_wait_for_ip 180 || true

if [[ -n "${DHIS2_PROBE_RESULT:-}" ]]; then
  {
    echo "VMID=${VMID}"
    echo "HN=${HN}"
    echo "METHOD=${METHOD}"
    echo "IP=${VM_IP:-}"
    echo "NETWORK=${CLOUDINIT_NETWORK_MODE:-dhcp}"
    echo "CIUPGRADE_FROM_ENGINE=${CIUPGRADE_FROM_ENGINE:-unset}"
    echo "FOLLOWED=${FOLLOWED}"
  } >"$DHIS2_PROBE_RESULT"
fi

display_cloud_init_info "$VMID" "$HN"
vm_print_summary \
  "OS=Ubuntu 24.04 LTS" \
  "Network=${CLOUDINIT_NETWORK_MODE:-dhcp}${CLOUDINIT_IP:+ ${CLOUDINIT_IP}}" \
  "First boot=${FOLLOWED}" \
  "Engine=${ENGINE_REF:0:12}"
vm_next_steps \
  "This VM only probes the engine; DHIS2 is not installed in it." \
  "Remove it with: qm destroy ${VMID} --purge"
vm_finish "Probe finished."
