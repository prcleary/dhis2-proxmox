#!/usr/bin/env bash
# DHIS2 on Proxmox VE: Phase 0 spike kit (PLAN.md §9).
#
# Run as root on the Proxmox VE host. Each command is one Phase 0 task. They
# are safe to re-run, and long steps inside the VM survive a dropped session.
#
#   cp phase0.env.example phase0.env    # then edit it
#   ./phase0.sh help
set -Eeuo pipefail

KIT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$KIT_DIR/.." && pwd)
VM_LIB=/usr/local/lib/dhis2-spike
VM_HELPER=$VM_LIB/dhis2-spike-vm.sh
UBUNTU_BASE=https://cloud-images.ubuntu.com/noble/current
UBUNTU_IMAGE=noble-server-cloudimg-amd64.img
INSTANCE=dhis
DB_ROLE=integration
ADMIN_AUTH=admin:district
STEPS=(create deploy check redeploy db-access seed reset-test clone-test tunnel-test engine-probe add-instance)

ASSUME_YES=no
FORCE=no
STOP_MAIN=no
PURGE_CACHE=no
KEEP_TUNNEL=no
JOB_SECONDS=0
# no when run_job only replayed the log of a job that finished in an earlier session
JOB_FRESH=yes
WAIT_SECONDS=0
API_VERSION=""

if [[ -t 1 ]]; then
  BOLD=$'\e[1m' RED=$'\e[31m' GREEN=$'\e[32m' YELLOW=$'\e[33m' CYAN=$'\e[36m' RESET=$'\e[0m'
else
  BOLD="" RED="" GREEN="" YELLOW="" CYAN="" RESET=""
fi

say() { printf '\n%s==>%s %s%s%s\n' "$CYAN" "$RESET" "$BOLD" "$*" "$RESET"; }
info() { printf '    %s\n' "$*"; }
ok() { printf '    %s✔%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '    %s!%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
fail() { printf '    %s✖%s %s\n' "$RED" "$RESET" "$*" >&2; }

die() {
  fail "$*"
  exit 1
}

usage() {
  cat <<'EOF'
DHIS2 on Proxmox VE: Phase 0 spike kit (PLAN.md §9)

Usage: ./phase0.sh <command> [options]        (as root on the Proxmox VE host)

Run the commands in this order, or "all" to run them in sequence. Each one
records its results; "report" turns them into report.md.

  preflight             check the host, settings and addresses (changes nothing)
  create                0.1  create the VM from the Ubuntu 24.04 cloud image
  deploy                0.1  enable ufw, check out the toolkit, write the inventory, run deploy.sh
  check                 0.2  LAN checks: login page, API, Glowroot, Munin
  redeploy              0.2  run deploy.sh again (idempotence)
  db-access             0.3  open PostgreSQL to the LAN and test it with psql
  seed                  0.4  restore the Sierra Leone database and .filestore, then analytics
  reset-test            0.5  snapshot resets (with and without RAM) and a database baseline
  clone-test [part]     0.6  full copy, template, linked clone and full clones
                             parts: full-copy, template, linked, nosnap, from-snapshot
  tunnel-test           0.7  cloudflared quick tunnel, server_base_url, named tunnel
  engine-probe [mode]   0.8  engine probe: unattended (default) or interactive
  add-instance          0.2  add a 2.41 instance next to 2.43 (last: it needs more RAM)
  all                        everything above in order, carrying on where it stopped
  report                     write report.md
  bundle                     report, results and logs in one .tar.gz (no secrets)
  status                     what has been done, and the spike VMs
  ssh [main|clone|clone2]    open a shell in a spike VM
  cleanup                    destroy the spike VMs and time the teardown

Options
  --yes           answer yes to confirmations
  --force         run steps or jobs again even if they finished before
  --stop-main     shut the main VM down during clone-test to free RAM
  --keep-tunnel   leave the named Cloudflare tunnel running after tunnel-test
  --purge-cache   with cleanup: also delete the cached cloud image

Long runs: use the Proxmox web shell, tmux or screen. If the session drops,
jobs inside the VM keep going; run the same command again to re-attach.
EOF
}

# --- Settings ------------------------------------------------------------------------

host_timezone() {
  local tz
  tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [[ -n $tz ]] || tz=$(cat /etc/timezone 2>/dev/null || true)
  echo "${tz:-UTC}"
}

load_config() {
  local cfg=${PHASE0_ENV:-$KIT_DIR/phase0.env} compat=$REPO_DIR/compat/versions.env compat_engine=""
  if [[ -f $compat ]]; then
    # shellcheck disable=SC1090
    source "$compat"
    compat_engine=${ENGINE_REF:-}
  fi
  [[ -f $cfg ]] || die "No settings file at ${cfg}. Copy phase0.env.example to phase0.env and edit it."
  # shellcheck disable=SC1090
  source "$cfg"
  VMID=${VMID:-8190}
  VM_NAME=${VM_NAME:-dhis2-spike}
  STORAGE=${STORAGE:-local-lvm}
  BRIDGE=${BRIDGE:-vmbr0}
  VLAN=${VLAN:-}
  CORES=${CORES:-4}
  MEMORY_MB=${MEMORY_MB:-12288}
  DISK_GB=${DISK_GB:-80}
  IP_CIDR=${IP_CIDR:-}
  GATEWAY=${GATEWAY:-}
  DNS=${DNS:-}
  SEARCH_DOMAIN=${SEARCH_DOMAIN:-}
  LAN_CIDR=${LAN_CIDR:-}
  SSH_PUBKEYS_FILE=${SSH_PUBKEYS_FILE:-/root/.ssh/authorized_keys}
  TIMEZONE=${TIMEZONE:-$(host_timezone)}
  TOOLKIT_REF=${TOOLKIT_REF:-${TESTED_TOOLKIT_TAG:-v1.15.1}}
  DHIS2_VERSION=${DHIS2_VERSION:-2.43}
  SEED_VERSION=${SEED_VERSION:-2.43.3}
  RUN_ANALYTICS=${RUN_ANALYTICS:-yes}
  SECOND_INSTANCE_NAME=${SECOND_INSTANCE_NAME:-dhis41}
  SECOND_INSTANCE_VERSION=${SECOND_INSTANCE_VERSION:-2.41}
  SECOND_INSTANCE_IP=${SECOND_INSTANCE_IP:-172.19.2.12}
  TEMPLATE_VMID=${TEMPLATE_VMID:-8990}
  CLONE_VMID=${CLONE_VMID:-8191}
  CLONE_IP_CIDR=${CLONE_IP_CIDR:-}
  CLONE2_VMID=${CLONE2_VMID:-8192}
  CLONE2_IP_CIDR=${CLONE2_IP_CIDR:-}
  STORAGE_NOSNAP=${STORAGE_NOSNAP:-}
  KEEP_CLONES=${KEEP_CLONES:-no}
  CF_TUNNEL_TOKEN=${CF_TUNNEL_TOKEN:-}
  CF_PUBLIC_HOSTNAME=${CF_PUBLIC_HOSTNAME:-}
  PROBE_VMID=${PROBE_VMID:-8195}
  PROBE_IP_CIDR=${PROBE_IP_CIDR:-dhcp}
  ENGINE_REF=${ENGINE_REF:-$compat_engine}
  TESTED_PVE=${TESTED_PVE:-9.3}
  REPO_RAW_URL=${REPO_RAW_URL:-}
  REPO_RAW_URL=${REPO_RAW_URL%/}
  SPIKE_HOME=${SPIKE_HOME:-/root/dhis2-spike}
  if [[ -z $LAN_CIDR ]] && valid_cidr "$IP_CIDR"; then
    LAN_CIDR=$(cidr_network "$IP_CIDR")
  fi
  # Empty DNS means this host's resolvers, as Proxmox itself does for cloud-init
  VM_DNS=${DNS:-$(host_dns)}
  VM_DNS=${VM_DNS:-$GATEWAY}
  IP=${IP_CIDR%/*}
  CLONE_IP=${CLONE_IP_CIDR%/*}
  CLONE2_IP=${CLONE2_IP_CIDR%/*}
  STATE=$SPIKE_HOME/state
  LOGS=$SPIKE_HOME/logs
  CACHE=$SPIKE_HOME/cache
  SECRETS=$SPIKE_HOME/secrets
  VMLOGS=$SPIKE_HOME/vm-logs
  RESULTS=$SPIKE_HOME/results.tsv
  KEY=$SECRETS/id_ed25519
  SSHKEYS=$SECRETS/sshkeys.pub
}

# --- Small helpers ----------------------------------------------------------------------

valid_ip() {
  local IFS=. octet
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  # shellcheck disable=SC2086 # split on the dots
  for octet in $1; do
    ((octet <= 255)) || return 1
  done
}

valid_cidr() {
  [[ $1 == */* ]] && valid_ip "${1%/*}" && [[ ${1#*/} =~ ^([0-9]|[12][0-9]|3[0-2])$ ]]
}

ip_to_int() {
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  echo $(((a << 24) + (b << 16) + (c << 8) + d))
}

int_to_ip() {
  local n=$1
  echo "$(((n >> 24) & 255)).$(((n >> 16) & 255)).$(((n >> 8) & 255)).$((n & 255))"
}

cidr_network() {
  local len=${1#*/} n mask
  n=$(ip_to_int "${1%/*}")
  mask=$(((0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF))
  echo "$(int_to_ip $((n & mask)))/${len}"
}

# in_cidr <ip> <network/len>
in_cidr() {
  local len=${2#*/} mask a b
  mask=$(((0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF))
  a=$(ip_to_int "$1")
  b=$(ip_to_int "${2%/*}")
  (((a & mask) == (b & mask)))
}

# This host's IPv4 resolvers, leaving out loopback stubs a VM could not use
host_dns() {
  awk '$1 == "nameserver" && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\./ {print $2}' /etc/resolv.conf 2>/dev/null |
    paste -sd ' ' - || true
}

host_gateway() { ip -4 route show default 2>/dev/null | awk '{print $3; exit}' || true; }

# The address this host uses to reach another, which is what that VM sees
host_src_ip() {
  ip -4 route get "$1" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' || true
}

# Whether this host has an address on the given network (so it shares the VM's LAN)
host_in_network() {
  local a
  for a in $(ip -4 -o addr show 2>/dev/null | awk '{print $4}'); do
    if in_cidr "${a%/*}" "$1"; then
      return 0
    fi
  done
  return 1
}

neighbour_known() {
  local n
  n=$(ip neigh show "$1" 2>/dev/null || true)
  [[ $n == *lladdr* ]]
}

# dns_answers <server>: does it answer an A query from this host? (Perl ships with Proxmox VE)
dns_answers() {
  perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(PeerAddr => "$ARGV[0]:53", Proto => "udp") or exit 2;
    my $name = join("", map { chr(length($_)) . $_ } split(/\./, "archive.ubuntu.com")) . "\0";
    $s->send(pack("n6", 0x2B2B, 0x0100, 1, 0, 0, 0) . $name . pack("n2", 1, 1)) or exit 2;
    my $in = "";
    vec($in, fileno($s), 1) = 1;
    select(my $ready = $in, undef, undef, 3) or exit 1;
    my $reply = "";
    $s->recv($reply, 512);
    my (undef, $flags, undef, $answers) = unpack("n4", $reply);
    exit((length($reply) > 12 && ($flags & 0xF) == 0 && $answers > 0) ? 0 : 1);
  ' "$1" 2>/dev/null
}

now() { date +%s; }

dur() {
  local s=${1:-0}
  [[ $s =~ ^[0-9]+$ ]] || {
    echo "$s"
    return 0
  }
  if ((s >= 3600)); then
    printf '%dh%02dm%02ds' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
  elif ((s >= 60)); then
    printf '%dm%02ds' $((s / 60)) $((s % 60))
  else
    printf '%ds' "$s"
  fi
}

mib() { echo $((${1:-0} / 1048576)); }

# kv_get <key> <text>: the value of key=value lines printed by the VM helper
kv_get() { sed -n "s/^$1=//p" <<<"$2" | tail -n 1; }

# record <task> <check> <PASS|FAIL|WARN|INFO|SKIP> [value] [notes]
record() {
  local task=$1 check=$2 status=$3 value=${4:-} notes=${5:-}
  value=${value//$'\t'/ }
  value=${value//$'\n'/ }
  notes=${notes//$'\t'/ }
  notes=${notes//$'\n'/ }
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%F %T')" "$task" "$check" "$status" "$value" "$notes" >>"$RESULTS"
  case $status in
    PASS) ok "${check}: ${value}${notes:+ (${notes})}" ;;
    FAIL) fail "${check}: ${value}${notes:+ (${notes})}" ;;
    WARN) warn "${check}: ${value}${notes:+ (${notes})}" ;;
    SKIP) info "skipped ${check}${notes:+: ${notes}}" ;;
    *) info "${check}: ${value}${notes:+ (${notes})}" ;;
  esac
}

mark_done() { date '+%F %T' >"$STATE/$1.done"; }

is_done() { [[ -f $STATE/$1.done ]]; }

confirm() {
  local answer=""
  if [[ $ASSUME_YES == yes ]]; then
    return 0
  fi
  [[ -r /dev/tty ]] || return 1
  read -r -p "    $1 [y/N] " answer </dev/tty || return 1
  [[ ${answer,,} == y || ${answer,,} == yes ]]
}

ensure_tool() {
  command -v "$1" >/dev/null 2>&1 && return 0
  info "Installing $2 on this host (needed for $1)"
  apt-get update -qq >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$2" >/dev/null || die "Could not install $2."
  echo "$2" >>"$STATE/installed-packages"
}

start_log() {
  install -d -m 700 "$SPIKE_HOME" "$SECRETS"
  install -d "$STATE" "$LOGS" "$CACHE" "$VMLOGS"
  touch "$RESULTS"
  LOG_FILE=$LOGS/$(date +%Y%m%d-%H%M%S)-$1.log
  exec 3>&1 4>&2
  exec > >(tee -a "$LOG_FILE") 2>&1
}

on_interrupt() {
  echo
  warn "Interrupted. Jobs already started inside a VM keep running; run the same command again to re-attach."
  exit 130
}

# --- SSH and the VM helper -----------------------------------------------------------------

SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
  -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8)

ensure_key() {
  install -d -m 700 "$SECRETS"
  if [[ ! -f $KEY ]]; then
    ssh-keygen -q -t ed25519 -N '' -C "dhis2-spike@$(hostname)" -f "$KEY"
  fi
  {
    cat "$KEY.pub"
    if [[ -r $SSH_PUBKEYS_FILE ]]; then
      grep -E '^(ssh-|ecdsa-|sk-)' "$SSH_PUBKEYS_FILE" || true
    fi
  } | awk '!seen[$0]++' >"$SSHKEYS"
}

vssh() {
  local ip=$1
  shift
  ssh -i "$KEY" "${SSH_OPTS[@]}" "root@${ip}" "$@"
}

# vh <ip> <helper command> [args]: run the in-VM helper with safely quoted arguments
vh() {
  local ip=$1
  shift
  vssh "$ip" "$(printf '%q ' "$VM_HELPER" "$@")"
}

push_helpers() {
  tar -C "$KIT_DIR/vm" -cf - dhis2-spike-vm.sh dhis2-reidentify.sh |
    vssh "$1" "install -d -m 755 ${VM_LIB} && tar -C ${VM_LIB} -xf - --no-same-owner && chmod 755 ${VM_LIB}/*.sh"
}

wait_ssh() {
  local ip=$1 timeout=${2:-600} t0 next=120
  t0=$(now)
  while (($(now) - t0 < timeout)); do
    if vssh "$ip" true >/dev/null 2>&1; then
      return 0
    fi
    if (($(now) - t0 >= next)); then
      info "Still waiting for SSH on ${ip} ($(dur $(($(now) - t0))))"
      next=$((next + 120))
    fi
    sleep 5
  done
  return 1
}

# job_follow <ip> <job>: stream a VM job's log until it ends; returns its exit
# code and sets JOB_SECONDS. A dropped connection re-attaches.
job_follow() {
  local ip=$1 job=$2 rc tries=0 res
  while true; do
    rc=0
    vh "$ip" follow "$job" || rc=$?
    ((rc == 255)) || break
    tries=$((tries + 1))
    if ((tries > 30)); then
      warn "Lost the connection to the VM repeatedly; stopped following ${job}"
      return 255
    fi
    warn "Lost the connection to the VM; re-attaching in 10 seconds (the job keeps running there)"
    sleep 10
  done
  res=$(vh "$ip" result "$job" 2>/dev/null || true)
  JOB_SECONDS=$(kv_get seconds "$res")
  JOB_SECONDS=${JOB_SECONDS:-0}
  return "$rc"
}

# run_job <ip> <job> <helper command that starts it>...: start a job unless it
# is running or already finished (use --force to repeat it), then follow it.
run_job() {
  local ip=$1 job=$2 st
  shift 2
  JOB_FRESH=yes
  st=$(vh "$ip" status "$job" 2>/dev/null || echo missing)
  case $st in
    running) info "Job ${job} is still running in the VM; following it" ;;
    done:0)
      if [[ $FORCE == yes ]]; then
        vh "$ip" "$@"
      else
        JOB_FRESH=no
        info "Job ${job} finished earlier; showing the end of its log (use --force to run it again)"
      fi
      ;;
    *) vh "$ip" "$@" ;;
  esac
  job_follow "$ip" "$job"
}

# --- HTTP, DHIS2 API and PostgreSQL ----------------------------------------------------------

http_code() {
  local c
  c=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 30 "$@" 2>/dev/null) || true
  echo "${c:-000}"
}

api() { curl -sk --max-time 60 -u "$ADMIN_AUTH" "$@" 2>/dev/null || true; }

api_version() {
  api "https://$1/${2:-$INSTANCE}/api/system/info" | jq -r '.version // empty' 2>/dev/null || true
}

# wait_api <ip> [instance] [timeout]: sets WAIT_SECONDS and API_VERSION
wait_api() {
  local ip=$1 inst=${2:-$INSTANCE} timeout=${3:-1800} t0 v next=120
  t0=$(now)
  API_VERSION=""
  while (($(now) - t0 < timeout)); do
    v=$(api_version "$ip" "$inst")
    if [[ -n $v ]]; then
      WAIT_SECONDS=$(($(now) - t0))
      API_VERSION=$v
      return 0
    fi
    if (($(now) - t0 >= next)); then
      info "Still waiting for DHIS2 at https://${ip}/${inst} ($(dur $(($(now) - t0))))"
      next=$((next + 120))
    fi
    sleep 5
  done
  WAIT_SECONDS=$timeout
  return 1
}

tcp_open() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# psql_lan <ip> <sslmode> <psql args>: connect from this host as the LAN role
psql_lan() {
  local ip=$1 mode=$2
  shift 2
  PGPASSWORD=$(cat "$SECRETS/db-$DB_ROLE" 2>/dev/null) PGCONNECT_TIMEOUT=10 \
    psql -X -q -At -v ON_ERROR_STOP=1 "host=${ip} port=5432 dbname=${INSTANCE} user=${DB_ROLE} sslmode=${mode}" "$@"
}

ensure_psql() {
  command -v psql >/dev/null 2>&1 && return 0
  warn "psql is not installed on this host. The database tests need it (package postgresql-client)."
  confirm "Install postgresql-client on this Proxmox host now?" ||
    die "Install postgresql-client, then run this step again."
  ensure_tool psql postgresql-client
}

# A test change made through the API, to show that a reset removes it
marker_create() {
  local ip=$1 name resp
  name="spike-marker-$(date +%s)"
  resp=$(api -X POST -H 'Content-Type: application/json' \
    -d "{\"name\":\"${name}\",\"shortName\":\"${name}\",\"value\":1}" "https://${ip}/${INSTANCE}/api/constants")
  [[ $(jq -r '.status // empty' <<<"$resp" 2>/dev/null) == OK ]] || return 1
  [[ $(marker_count "$ip" "$name") == 1 ]] || return 1
  echo "$name"
}

marker_count() {
  api "https://$1/${INSTANCE}/api/constants?filter=name:eq:$2&fields=id&paging=false" |
    jq -r '.constants | length' 2>/dev/null || echo error
}

# Seconds the guest clock is ahead of this host (SSH latency included)
clock_offset() {
  local h g
  h=$(date +%s.%N)
  g=$(vssh "$1" 'date +%s.%N' 2>/dev/null || true)
  if [[ -z $g ]]; then
    echo unknown
    return 0
  fi
  awk -v g="$g" -v h="$h" 'BEGIN {printf "%.1f", g - h}'
}

# --- Storage and VMs -----------------------------------------------------------------------

storage_type() { pvesm status --storage "$1" 2>/dev/null | awk 'NR == 2 {print $2}' || true; }

# Free space on a storage in GiB (pvesm reports KiB)
storage_avail_gb() { pvesm status --storage "$1" 2>/dev/null | awk 'NR == 2 {print int($6 / 1048576)}' || true; }

# Whether a storage accepts VM disk images (a default "local" does not)
storage_has_images() {
  local out
  out=$(pvesm status --storage "$1" --content images 2>/dev/null || true)
  [[ -n $(awk 'NR == 2' <<<"$out") ]]
}

storage_option() {
  awk -v s="$1" -v o="$2" '/^[a-z]+: / {cur = $2; next} cur == s && $1 == o {print $2; exit}' /etc/pve/storage.cfg 2>/dev/null || true
}

# Disk format for new disks: qcow2 on file storage, so snapshots and linked clones work
disk_format() {
  case $(storage_type "$1") in
    dir | nfs | cifs | glusterfs) echo qcow2 ;;
    lvm)
      if [[ $(storage_option "$1" snapshot-as-volume-chain) == 1 ]]; then
        echo qcow2
      fi
      ;;
  esac
}

snapshot_support() {
  case $(storage_type "$1") in
    lvmthin | zfspool | rbd | btrfs | dir | nfs | cifs | glusterfs) echo yes ;;
    lvm)
      if [[ $(storage_option "$1" snapshot-as-volume-chain) == 1 ]]; then
        echo yes
      else
        echo no
      fi
      ;;
    "") echo missing ;;
    *) echo unknown ;;
  esac
}

vm_exists() { qm status "$1" >/dev/null 2>&1; }

vm_state() { qm status "$1" 2>/dev/null | awk '{print $2}' || true; }

vm_running() { [[ $(vm_state "$1") == running ]]; }

vm_config() { qm config "$1" 2>/dev/null || true; }

vm_is_template() { grep -q '^template: 1' <<<"$(vm_config "$1")"; }

# The SMBIOS UUID of the main VM, as recorded from inside it when the kit created it
recorded_main_uuid() {
  local f
  for f in "$STATE/facts-main-created.txt" "$STATE/facts-main.txt"; do
    if [[ -s $f ]]; then
      kv_get product_uuid "$(cat "$f")"
      return 0
    fi
  done
}

# A guest is the kit's if it carries the kit's tag. The main VM is also
# recognised by its SMBIOS UUID, in case its tags were edited in the web UI.
vm_is_ours() {
  local cfg uuid want
  cfg=$(vm_config "$1")
  if grep -qE '^tags:.*dhis2-(spike|probe)' <<<"$cfg"; then
    return 0
  fi
  [[ $1 == "$VMID" ]] || return 1
  want=$(recorded_main_uuid)
  uuid=$(sed -n 's/^smbios1:.*uuid=\([0-9a-fA-F-]*\).*/\1/p' <<<"$cfg")
  [[ -n $want && ${uuid,,} == "${want,,}" ]]
}

# Name, tags and lock of a guest, or why its config could not be read
vm_summary() {
  local cfg rc=0 name tags lock
  cfg=$(qm config "$1" 2>&1) || rc=$?
  if ((rc != 0)); then
    printf 'qm config failed: %s' "$(head -n 1 <<<"$cfg")"
    return 0
  fi
  name=$(sed -n 's/^name: //p' <<<"$cfg")
  tags=$(sed -n 's/^tags: //p' <<<"$cfg")
  lock=$(sed -n 's/^lock: //p' <<<"$cfg")
  printf 'name %s, tags %s%s' "${name:-none}" "${tags:-none}" "${lock:+, locked (${lock})}"
}

# Puts the kit's tags back on the main VM if they were removed or edited
ensure_main_tags() {
  local tags new
  tags=$(sed -n 's/^tags: //p' <<<"$(vm_config "$VMID")")
  if [[ ";${tags};" == *";dhis2-spike;"* ]]; then
    return 0
  fi
  new=$(printf '%s;dhis2;dhis2-lab;dhis2-spike' "$tags" | tr ';, ' '\n' | awk 'NF && !seen[$0]++' | paste -sd ';' -)
  if qm set "$VMID" --tags "$new" >/dev/null 2>&1; then
    warn "VM ${VMID} had lost its dhis2-spike tag (its tags were '${tags:-none}'); added it back"
  fi
  return 0
}

wait_vm_stopped() {
  local id=$1 timeout=${2:-300} t0
  t0=$(now)
  while (($(now) - t0 < timeout)); do
    if [[ $(vm_state "$id") == stopped ]]; then
      return 0
    fi
    sleep 3
  done
  return 1
}

wait_agent() {
  local id=$1 timeout=${2:-60} t0
  t0=$(now)
  while (($(now) - t0 < timeout)); do
    if qm guest cmd "$id" ping >/dev/null 2>&1; then
      return 0
    fi
    sleep 3
  done
  return 1
}

# The guest config that uses an address, if any (cluster-wide)
ip_owner() {
  grep -lsE "ip=${1//./\\.}(/|,|$)" /etc/pve/nodes/*/qemu-server/*.conf /etc/pve/nodes/*/lxc/*.conf 2>/dev/null |
    head -n 1 || true
}

ip_answers() { ping -c 1 -W 1 "$1" >/dev/null 2>&1; }

host_avail_mb() { awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo; }

host_swap_used_mb() { awk '/^SwapTotal:/ {t = $2} /^SwapFree:/ {f = $2} END {print int((t - f) / 1024)}' /proc/meminfo; }

check_ram() {
  local need=$1 what=$2 avail
  avail=$(host_avail_mb)
  if ((avail >= need + 1024)); then
    return 0
  fi
  warn "Only ${avail} MiB of RAM is free on this host and ${what} needs ${need} MiB (ZFS ARC does not count as free)."
  confirm "Start it anyway?" || die "Stopped. Free some RAM, or add --stop-main to shut the main VM down during clone-test."
}

# The VM's disk images left on any storage. Only names carrying the VMID count:
# pvesm also lists snippets and other files that no VM owns.
leftover_volumes() {
  local id=$1 s out=""
  for s in $(pvesm status --content images 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1}'); do
    out+=$(pvesm list "$s" --vmid "$id" --content images 2>/dev/null |
      awk -v id="$id" 'NR > 1 && ($1 ~ ("(vm|base)-" id "-") || $1 ~ ("/" id "/")) {printf "%s ", $1}' || true)
  done
  echo "${out% }"
}

# destroy_vm <vmid> [quiet]: stop and purge a VM; records the teardown unless quiet
destroy_vm() {
  local id=$1 quiet=${2:-} t0 left
  vm_exists "$id" || return 0
  t0=$(now)
  qm set "$id" --protection 0 >/dev/null 2>&1 || true
  if vm_running "$id"; then
    qm stop "$id" --skiplock 1 >/dev/null 2>&1 || true
  fi
  qm destroy "$id" --purge 1 --destroy-unreferenced-disks 1 >/dev/null
  left=$(leftover_volumes "$id")
  if [[ -n $quiet ]]; then
    return 0
  fi
  if [[ -z $left ]]; then
    record teardown "VM ${id} destroyed" PASS "$(dur $(($(now) - t0)))" "no volumes left"
  else
    record teardown "VM ${id} destroyed" FAIL "$(dur $(($(now) - t0)))" "left behind: ${left}"
  fi
}

require_main() {
  vm_exists "$VMID" || die "VM ${VMID} does not exist yet: run './phase0.sh create' first."
  vm_is_ours "$VMID" || die "VMID ${VMID} is not the spike VM ($(vm_summary "$VMID"))."
  ensure_main_tags
  if ! vm_running "$VMID"; then
    info "Starting VM ${VMID}"
    qm start "$VMID" >/dev/null
  fi
  if (($(host_avail_mb) < 1024)); then
    warn "Only $(host_avail_mb) MiB of RAM is free on this host ($(host_swap_used_mb) MiB in swap), so this step may crawl. Stop guests you don't need."
  fi
  wait_ssh "$IP" 600 || die "Cannot reach ${IP} over SSH."
  push_helpers "$IP"
}

# --- preflight ---------------------------------------------------------------------------------

cmd_preflight() {
  say "Preflight checks"
  local problems=0 pve t st entry id ip name owner dups src host_gw need free_gb probe_ip=""
  if [[ $PROBE_IP_CIDR != dhcp ]]; then
    probe_ip=${PROBE_IP_CIDR%/*}
  fi
  command -v pveversion >/dev/null 2>&1 || die "pveversion was not found: run this on a Proxmox VE host."
  pve=$(pveversion | awk -F/ '{print $2}' | cut -d- -f1)
  record env "Proxmox VE" INFO "$pve" "$(pveversion)"
  record env "Host" INFO "$(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -n 1) ($(nproc) threads)" \
    "RAM $(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo) MiB, $(host_avail_mb) MiB available; kernel $(uname -r)"
  record env "Kit" INFO "$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo 'not a git checkout')" \
    "toolkit ${TOOLKIT_REF}, engine ${ENGINE_REF:0:12}, tested PVE ${TESTED_PVE}"
  # Short of RAM, the host swaps and every step crawls. The main VM's RAM is
  # already in use if it runs; the engine probe adds 3 GiB for a few minutes.
  need=$((3072 + 1024))
  if ! vm_running "$VMID"; then
    need=$((need + MEMORY_MB))
  fi
  if (($(host_avail_mb) < need)); then
    warn "Only $(host_avail_mb) MiB of RAM is available, and the spike needs about ${need} MiB more (the ${MEMORY_MB} MiB VM, plus 3 GiB briefly for the engine probe). The host may swap and steps may crawl: stop guests you don't need, or lower MEMORY_MB."
  fi
  if (($(host_swap_used_mb) > 1024)); then
    warn "This host already has $(host_swap_used_mb) MiB in swap, so it is short of RAM"
  fi
  if [[ ! -c /dev/kvm ]]; then
    fail "/dev/kvm is missing: turn on VT-x or AMD-V"
    problems=$((problems + 1))
  fi
  for t in qm pvesm curl ssh ssh-keygen tar sha256sum ping timeout openssl; do
    if ! command -v "$t" >/dev/null 2>&1; then
      fail "missing command: ${t}"
      problems=$((problems + 1))
    fi
  done

  if ! valid_cidr "$IP_CIDR"; then
    fail "IP_CIDR must be a static address such as 192.168.1.190/24 (it is '${IP_CIDR}')"
    problems=$((problems + 1))
  fi
  if ! valid_ip "$GATEWAY"; then
    fail "GATEWAY is not an IPv4 address ('${GATEWAY}')"
    problems=$((problems + 1))
  fi
  if ! valid_cidr "$LAN_CIDR"; then
    fail "LAN_CIDR is not a network such as 192.168.1.0/24 ('${LAN_CIDR}')"
    problems=$((problems + 1))
  elif valid_ip "$IP"; then
    src=$(host_src_ip "$IP")
    if [[ -n $src ]] && ! in_cidr "$src" "$LAN_CIDR"; then
      fail "This host reaches ${IP} from ${src}, outside LAN_CIDR ${LAN_CIDR}, so the psql tests from here would be refused. Widen LAN_CIDR to include ${src}."
      problems=$((problems + 1))
    fi
  fi

  # The VMs get GATEWAY and these DNS servers through cloud-init, so check them from here first.
  if valid_ip "$GATEWAY" && valid_cidr "$IP_CIDR"; then
    host_gw=$(host_gateway)
    if ip_answers "$GATEWAY" || neighbour_known "$GATEWAY"; then
      if [[ -n $host_gw && $host_gw != "$GATEWAY" ]] && in_cidr "$host_gw" "$(cidr_network "$IP_CIDR")"; then
        warn "GATEWAY is ${GATEWAY}, but this host uses ${host_gw} as its gateway on that network"
      fi
    elif host_in_network "$(cidr_network "$IP_CIDR")"; then
      if [[ -n $host_gw ]]; then
        fail "GATEWAY ${GATEWAY} does not answer on the VMs' network (this host's default gateway is ${host_gw})"
      else
        fail "GATEWAY ${GATEWAY} does not answer on the VMs' network"
      fi
      problems=$((problems + 1))
    else
      warn "GATEWAY ${GATEWAY} does not answer from this host (this host has no address on the VMs' network, so it may just be unreachable from here)"
    fi
  fi
  for t in $VM_DNS; do
    if ! valid_ip "$t"; then
      fail "DNS entry '${t}' is not an IPv4 address"
      problems=$((problems + 1))
    elif dns_answers "$t"; then
      ok "DNS server ${t} answers"
    else
      fail "DNS server ${t} does not answer from this host. Change DNS in phase0.env, or leave it empty to use this host's DNS ($(host_dns))."
      problems=$((problems + 1))
    fi
  done
  if [[ -n $DNS ]]; then
    record env "VM network" INFO "gateway ${GATEWAY}, DNS ${VM_DNS}" "DNS from phase0.env"
  else
    record env "VM network" INFO "gateway ${GATEWAY}, DNS ${VM_DNS}" "DNS from this host"
  fi
  for entry in "CLONE_IP_CIDR=${CLONE_IP_CIDR}" "CLONE2_IP_CIDR=${CLONE2_IP_CIDR}"; do
    if ! valid_cidr "${entry#*=}"; then
      fail "${entry%%=*} must be a free static address with its prefix length ('${entry#*=}')"
      problems=$((problems + 1))
    fi
  done
  if [[ $PROBE_IP_CIDR != dhcp ]] && ! valid_cidr "$PROBE_IP_CIDR"; then
    fail "PROBE_IP_CIDR must be 'dhcp' or a static address ('${PROBE_IP_CIDR}')"
    problems=$((problems + 1))
  fi
  [[ -f /usr/share/zoneinfo/$TIMEZONE ]] || warn "TIMEZONE '${TIMEZONE}' is not a known time zone"
  if ! ip link show "$BRIDGE" >/dev/null 2>&1; then
    fail "bridge ${BRIDGE} not found on this host"
    problems=$((problems + 1))
  fi
  [[ -r $SSH_PUBKEYS_FILE ]] || warn "${SSH_PUBKEYS_FILE} is not readable: only the kit's own key will reach the VMs"

  st=$(storage_type "$STORAGE")
  if [[ -z $st ]]; then
    fail "storage ${STORAGE} not found"
    problems=$((problems + 1))
  elif ! storage_has_images "$STORAGE"; then
    fail "storage ${STORAGE} does not allow disk images (Datacenter > Storage > Edit > Content)"
    problems=$((problems + 1))
  else
    record env "VM storage" INFO "${STORAGE} (${st})" "snapshots: $(snapshot_support "$STORAGE"), $(storage_avail_gb "$STORAGE") GB free"
    free_gb=$(storage_avail_gb "$STORAGE")
    if [[ $free_gb =~ ^[0-9]+$ ]] && ((free_gb < 100)); then
      warn "${STORAGE} has ${free_gb} GB free. At its peak the spike uses about 100 GB there (the VM, a template copy, a full clone and a RAM snapshot), counting what its VMs already use. A thin pool that fills up makes VMs hang."
    fi
  fi
  if [[ -n $STORAGE_NOSNAP ]]; then
    st=$(storage_type "$STORAGE_NOSNAP")
    if [[ -z $st ]]; then
      fail "storage ${STORAGE_NOSNAP} (STORAGE_NOSNAP) not found"
      problems=$((problems + 1))
    elif ! storage_has_images "$STORAGE_NOSNAP"; then
      fail "storage ${STORAGE_NOSNAP} (STORAGE_NOSNAP) does not allow disk images (Datacenter > Storage > Edit > Content)"
      problems=$((problems + 1))
    else
      record env "Storage without snapshots" INFO "${STORAGE_NOSNAP} (${st})" "used for one full clone"
    fi
  fi

  dups=$(printf '%s\n' "$VMID" "$CLONE_VMID" "$CLONE2_VMID" "$TEMPLATE_VMID" "$PROBE_VMID" | sort | uniq -d)
  if [[ -n $dups ]]; then
    fail "VMIDs must differ: ${dups//$'\n'/ } is used twice"
    problems=$((problems + 1))
  fi
  dups=$(printf '%s\n' "$IP" "$CLONE_IP" "$CLONE2_IP" "${PROBE_IP_CIDR%/*}" | grep -v '^dhcp$' | sort | uniq -d || true)
  if [[ -n $dups ]]; then
    fail "addresses must differ: ${dups//$'\n'/ } is used twice"
    problems=$((problems + 1))
  fi
  for entry in "${VMID}|${IP}|main VM" "${CLONE_VMID}|${CLONE_IP}|linked clone" \
    "${CLONE2_VMID}|${CLONE2_IP}|full clones and template preparation" "${TEMPLATE_VMID}||template" \
    "${PROBE_VMID}|${probe_ip}|engine probe"; do
    IFS='|' read -r id ip name <<<"$entry"
    if vm_exists "$id"; then
      if vm_is_ours "$id"; then
        info "VMID ${id} (${name}) exists from an earlier run"
      else
        fail "VMID ${id} (${name}) is used by another guest ($(vm_summary "$id")). The kit only touches guests tagged dhis2-spike or dhis2-probe; if this is the spike VM, add that tag back in the web UI."
        problems=$((problems + 1))
      fi
      continue
    fi
    [[ -n $ip ]] || continue
    owner=$(ip_owner "$ip")
    if [[ -n $owner ]]; then
      fail "${ip} (${name}) is already configured on guest $(basename "$owner" .conf)"
      problems=$((problems + 1))
    elif ip_answers "$ip"; then
      fail "${ip} (${name}) answers ping: choose a free address"
      problems=$((problems + 1))
    fi
  done

  for t in "${UBUNTU_BASE}/SHA256SUMS" https://github.com/dhis2/dhis2-server-tools \
    https://databases.dhis2.org/static-list.json https://releases.dhis2.org/v1/versions/stable.json \
    "https://raw.githubusercontent.com/community-scripts/core/${ENGINE_REF}/pve/vm-core.func"; do
    if [[ $(http_code -I -L "$t") =~ ^[23] ]]; then
      ok "reachable: ${t}"
    else
      warn "cannot reach ${t}"
    fi
  done

  ((problems == 0)) || die "${problems} problem(s) found. Fix phase0.env or the host, then run preflight again."
  ok "Preflight passed"
  mark_done preflight
}

# --- 0.1 create ------------------------------------------------------------------------------

fetch_image() {
  local sums want got t0 serial
  IMG=$CACHE/$UBUNTU_IMAGE
  sums=$(curl -fsSL --retry 3 "${UBUNTU_BASE}/SHA256SUMS") || die "Cannot download ${UBUNTU_BASE}/SHA256SUMS."
  want=$(awk -v f="$UBUNTU_IMAGE" '$2 == f || $2 == "*" f {print $1}' <<<"$sums")
  [[ -n $want ]] || die "SHA256SUMS has no entry for ${UBUNTU_IMAGE}."
  if [[ -f $IMG ]] && [[ $(sha256sum "$IMG" | awk '{print $1}') == "$want" ]]; then
    ok "The cached cloud image is current"
  else
    info "Downloading ${UBUNTU_IMAGE}"
    t0=$(now)
    curl -fL --retry 3 --retry-delay 5 -o "$IMG.part" "${UBUNTU_BASE}/${UBUNTU_IMAGE}"
    got=$(sha256sum "$IMG.part" | awk '{print $1}')
    if [[ $got != "$want" ]]; then
      rm -f "$IMG.part"
      die "The downloaded image does not match its checksum."
    fi
    mv -f "$IMG.part" "$IMG"
    record 0.1 "cloud image downloaded" PASS "$(dur $(($(now) - t0)))" "$(du -h "$IMG" | cut -f1)"
  fi
  serial=$(curl -fsSL --max-time 20 "${UBUNTU_BASE}/unpacked/build-info.txt" 2>/dev/null | sed -n 's/^serial=//p' || true)
  record 0.1 "cloud image" INFO "Ubuntu 24.04 ${serial:-(build unknown)}" "sha256 ${want:0:16}"
}

# Applies the address, gateway and DNS in phase0.env to an existing VM and
# restarts it if they changed. A new cloud-init instance ID follows from the
# new settings, so cloud-init configures the network again at boot.
sync_vm_network() {
  local cfg want changed=no
  cfg=$(vm_config "$VMID")
  want="ip=${IP_CIDR},gw=${GATEWAY}"
  if [[ $(sed -n 's/^ipconfig0: //p' <<<"$cfg") != "$want" ]]; then
    qm set "$VMID" --ipconfig0 "$want" >/dev/null
    changed=yes
  fi
  if [[ $(sed -n 's/^nameserver: //p' <<<"$cfg") != "$VM_DNS" ]]; then
    qm set "$VMID" --nameserver "$VM_DNS" >/dev/null
    changed=yes
  fi
  [[ $changed == yes ]] || return 0
  info "Applying the network settings from phase0.env to VM ${VMID} and restarting it"
  qm cloudinit update "$VMID" >/dev/null 2>&1 || true
  if vm_running "$VMID"; then
    if ! qm reboot "$VMID" --timeout 120 >/dev/null 2>&1; then
      qm stop "$VMID" >/dev/null 2>&1 || true
      qm start "$VMID" >/dev/null
    fi
  fi
  record 0.1 "network settings re-applied" INFO "${want}, DNS ${VM_DNS}"
}

# check_vm_network: stop with advice if the VM cannot resolve names, naming
# whether the gateway, the internet or the DNS servers are the problem
check_vm_network() {
  local out gw servers ns advice
  local -a dead=()
  out=$(vh "$IP" netcheck)
  gw=$(kv_get gateway "$out")
  servers=$(kv_get dns_servers "$out")
  record 0.1 "VM network" INFO \
    "gateway ${gw} (ping $(kv_get gateway_ping "$out")), internet ping $(kv_get internet_ping "$out"), HTTPS $(kv_get internet_tcp "$out")" \
    "DNS ${servers}, names resolve: $(kv_get resolve "$out")"
  if [[ $(kv_get resolve "$out") == yes ]]; then
    return 0
  fi
  for ns in $servers; do
    if [[ $(kv_get "dns_${ns//./_}" "$out") != yes ]]; then
      dead+=("$ns")
    fi
  done
  if [[ $(kv_get internet_ping "$out") != yes && $(kv_get internet_tcp "$out") != yes ]]; then
    if [[ $(kv_get gateway_ping "$out") != yes ]]; then
      advice="The VM cannot reach its gateway ${gw}. Check GATEWAY in phase0.env (this host's default gateway is $(host_gateway))."
    else
      advice="The VM reaches its gateway ${gw} but not the internet. Check your router or firewall for ${IP}."
    fi
  else
    advice="The VM reaches the internet, but its DNS servers (${dead[*]:-$servers}) do not answer it. Set DNS in phase0.env to resolvers your LAN allows, such as your router, or leave DNS empty to use this host's ($(host_dns))."
  fi
  record 0.1 "VM resolves names" FAIL "no" "$advice"
  die "$advice Then run './phase0.sh all' again: it applies the new settings to VM ${VMID} and carries on."
}

cmd_create() {
  say "0.1 Create the VM from the Ubuntu 24.04 cloud image"
  ensure_key
  local fmt t0 t_boot facts fresh=no
  local -a args
  if vm_exists "$VMID"; then
    vm_is_ours "$VMID" || die "VMID ${VMID} is in use by another guest ($(vm_summary "$VMID"))."
    ensure_main_tags
    ok "VM ${VMID} exists from an earlier run"
    sync_vm_network
    if ! vm_running "$VMID"; then
      qm start "$VMID" >/dev/null
    fi
    t_boot=$(now)
  else
    fresh=yes
    fetch_image
    fmt=$(disk_format "$STORAGE")
    fmt=${fmt:+,format=${fmt}}
    args=(
      --name "$VM_NAME" --tags "dhis2;dhis2-lab;dhis2-spike" --onboot 0
      --description "DHIS2 Phase 0 spike VM (dhis2-proxmox), created $(date '+%F %T')"
      --machine q35 --bios ovmf --cpu host --cores "$CORES" --memory "$MEMORY_MB" --ostype l26
      --scsihw virtio-scsi-single --agent "enabled=1,fstrim_cloned_disks=1" --serial0 socket
      --net0 "virtio,bridge=${BRIDGE}${VLAN:+,tag=${VLAN}}"
      --efidisk0 "${STORAGE}:1,efitype=4m,pre-enrolled-keys=0${fmt}"
      --scsi0 "${STORAGE}:0,import-from=${IMG},discard=on,ssd=1,iothread=1${fmt}"
      --ide2 "${STORAGE}:cloudinit" --boot order=scsi0
      --ciuser root --sshkeys "$SSHKEYS" --ciupgrade 0
      --ipconfig0 "ip=${IP_CIDR},gw=${GATEWAY}" --nameserver "$VM_DNS"
    )
    if [[ -n $SEARCH_DOMAIN ]]; then
      args+=(--searchdomain "$SEARCH_DOMAIN")
    fi
    info "Creating VM ${VMID} on ${STORAGE}"
    t0=$(now)
    qm create "$VMID" "${args[@]}"
    qm resize "$VMID" scsi0 "${DISK_GB}G" >/dev/null
    record 0.1 "VM created" PASS "$(dur $(($(now) - t0)))" \
      "q35, OVMF, host CPU, ${CORES} vCPU, ${MEMORY_MB} MiB, ${DISK_GB} GB on ${STORAGE}"
    t_boot=$(now)
    qm start "$VMID" >/dev/null
  fi
  info "Waiting for SSH on ${IP}"
  if ! wait_ssh "$IP" 900; then
    record 0.1 "boot to SSH" FAIL "no SSH after 15 minutes"
    die "Cannot reach ${IP} over SSH. Check the console of VM ${VMID}."
  fi
  if [[ $fresh == yes ]]; then
    record 0.1 "boot to SSH" PASS "$(dur $(($(now) - t_boot)))"
  fi
  push_helpers "$IP"
  info "Waiting for cloud-init, then checking the VM's network"
  check_vm_network
  info "Installing the guest agent, and hwclock so that it can set the guest clock"
  # The guest agent refuses guest-set-time without /sbin/hwclock, which Ubuntu
  # 24.04 ships in util-linux-extra rather than in the cloud image. Without it,
  # Proxmox's sync-time-on-resume silently does nothing.
  if ! vssh "$IP" 'set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o DPkg::Lock::Timeout=600 -yq update >/dev/null
    apt-get -o DPkg::Lock::Timeout=600 -yq install qemu-guest-agent util-linux-extra >/dev/null
    systemctl start qemu-guest-agent'; then
    record 0.1 "guest agent installed" FAIL "apt-get or systemctl failed in the VM"
    die "Could not install qemu-guest-agent in the VM; see the output above."
  fi
  if [[ $fresh == yes ]]; then
    record 0.1 "cloud-init done and guest agent installed" PASS "$(dur $(($(now) - t_boot))) after start"
  fi
  if wait_agent "$VMID" 90; then
    record 0.1 "guest agent answers" PASS "qm guest cmd ping"
  else
    record 0.1 "guest agent answers" FAIL "no answer to qm guest cmd ping"
  fi
  facts=$(vh "$IP" facts)
  printf '%s\n' "$facts" >"$STATE/facts-main-created.txt"
  record 0.1 "guest OS" INFO "$(kv_get os "$facts"), kernel $(kv_get kernel "$facts")" "root disk $(kv_get disk_root "$facts")"
  mark_done create
}

# --- 0.1 deploy, 0.2 check and redeploy ---------------------------------------------------------

# deploy_job <job> <task> <label>: run upstream's deploy.sh in the main VM and record it
deploy_job() {
  local job=$1 task=$2 label=$3 rc=0 recap
  info "Pausing Ubuntu's apt timers in the VM while deploy.sh runs"
  vh "$IP" apt-hold on || true
  run_job "$IP" "$job" deploy-start "$job" || rc=$?
  vh "$IP" apt-hold off >/dev/null 2>&1 || true
  vh "$IP" timings "$job" >"$SPIKE_HOME/timings-${job}.txt" 2>&1 || true
  recap=$(vh "$IP" recap "$job" 2>/dev/null || true)
  if ((rc == 0)) && [[ $(kv_get recap_hosts "$recap") -gt 0 && $(kv_get recap_failed "$recap") == 0 &&
    $(kv_get recap_unreachable "$recap") == 0 ]]; then
    record "$task" "$label" PASS "$(dur "$JOB_SECONDS")" \
      "changed=$(kv_get recap_changed "$recap") ($(kv_get recap_changed_by_host "$recap"))"
    return 0
  fi
  record "$task" "$label" FAIL "exit ${rc} after $(dur "$JOB_SECONDS")" \
    "hosts=$(kv_get recap_hosts "$recap"), failed=$(kv_get recap_failed "$recap"), unreachable=$(kv_get recap_unreachable "$recap")"
  return 1
}

upstream_check() {
  local out
  out=$(vh "$IP" upstream-clean)
  if [[ $(kv_get modified "$out") == 0 ]]; then
    record "$1" "upstream files unmodified" PASS "no tracked file changed" "untracked: $(kv_get untracked "$out")"
  else
    record "$1" "upstream files unmodified" FAIL "$(kv_get modified "$out") tracked file(s) changed" "$(kv_get modified_files "$out")"
  fi
}

# wait_dhis2 <task> <label>: upstream restarts Tomcat without waiting for
# DHIS2, so wait until the API answers. The time is recorded only when the
# deploy.sh run happened in this session.
wait_dhis2() {
  local task=$1 label=$2
  info "Waiting for DHIS2 to answer"
  if ! wait_api "$IP" "$INSTANCE" 1800; then
    record "$task" "$label" FAIL "not answering after $(dur "$WAIT_SECONDS")"
    return 1
  fi
  if [[ $JOB_FRESH == yes ]]; then
    record "$task" "$label" PASS "$(dur "$WAIT_SECONDS") after deploy.sh ended" "DHIS2 ${API_VERSION}"
  fi
  return 0
}

cmd_deploy() {
  say "0.1 Deploy DHIS2 with dhis2-server-tools ${TOOLKIT_REF}, unmodified"
  require_main
  local out t0 t_build admin_ip ms
  admin_ip=$(host_src_ip "$IP")
  t_build=$(now)
  t0=$(now)
  out=$(vh "$IP" prepare "$TOOLKIT_REF" "$DHIS2_VERSION" "$TIMEZONE" "$admin_ip")
  record 0.1 "toolkit checked out and inventory written" PASS "$(dur $(($(now) - t0)))" \
    "${TOOLKIT_REF} ($(kv_get toolkit_commit "$out" | cut -c1-12)), DHIS2 ${DHIS2_VERSION}, ${TIMEZONE}"
  if [[ $(kv_get ssh_exempt "$out") -gt 0 ]]; then
    record 0.1 "SSH from this host exempt from ufw's rate limit" INFO "$admin_ip" \
      "'ufw limit 22/tcp' refuses a sixth new connection within 30 s, so host tools need this rule or fewer connections"
  else
    record 0.1 "SSH from this host exempt from ufw's rate limit" WARN "no rule" \
      "could not tell which address this host uses towards ${IP}; bursts of SSH connections may be refused"
  fi
  out=$(vh "$IP" mem "$MEMORY_MB" "$INSTANCE")
  record 0.1 "memory settings" INFO \
    "heap $(kv_get heap "$out"), shared_buffers $(kv_get shared_buffers "$out"), effective_cache_size $(kv_get effective_cache_size "$out")" \
    "maintenance_work_mem $(kv_get maintenance_work_mem "$out"), work_mem 16MB, max_connections $(kv_get max_connections "$out")"
  vh "$IP" inventory-show >"$STATE/inventory-deploy-1.txt" 2>&1 || true
  deploy_job deploy-1 0.1 "first deploy.sh run" ||
    die "deploy.sh failed. See the log above, or /var/log/dhis2-spike/deploy-1.log in the VM. Run './phase0.sh deploy --force' to try again."
  wait_dhis2 0.1 "DHIS2 ready after the first deploy.sh run" ||
    die "DHIS2 did not start. Run './phase0.sh ssh', then 'lxc exec ${INSTANCE} -- journalctl -u tomcat10' to see why."
  if [[ $JOB_FRESH == yes ]]; then
    record 0.1 "fresh build: toolkit checkout to DHIS2 ready" INFO "$(dur $(($(now) - t_build)))" \
      "plus the create step for the whole build"
  fi
  out=$(vh "$IP" startup "$INSTANCE" || true)
  ms=$(kv_get startup_ms "$out")
  if [[ $ms =~ ^[0-9]+$ ]]; then
    record 0.1 "DHIS2 start-up time (Tomcat log)" INFO "$(dur $((ms / 1000)))" "Server startup in ${ms} ms"
  else
    record 0.1 "DHIS2 start-up time (Tomcat log)" INFO "unknown" "no 'Server startup in' line found"
  fi
  out=$(vh "$IP" reidentify-install)
  record 0.1 "re-identification boot unit installed" INFO "$(kv_get reidentify "$out" | cut -c1-240)"
  upstream_check 0.1
  out=$(vh "$IP" facts)
  printf '%s\n' "$out" >"$STATE/facts-main.txt"
  record 0.1 "after the first run" INFO "RAM used $(kv_get mem_used_mb "$out") of $(kv_get mem_total_mb "$out") MiB, disk $(kv_get disk_root "$out")" \
    "containers: $(kv_get containers "$out")"
  mark_done deploy
}

# lan_checks <ip> <task>: what a person or test runner on the LAN sees
lan_checks() {
  local ip=$1 task=$2 res code v
  res=$(curl -sk -L -o /dev/null -w '%{http_code} %{url_effective}' --max-time 60 "https://${ip}/${INSTANCE}/" 2>/dev/null || true)
  if [[ ${res%% *} == 200 ]]; then
    record "$task" "login page" PASS "${res#* }"
  else
    record "$task" "login page" FAIL "${res:-no answer}"
  fi
  v=$(api_version "$ip")
  if [[ -n $v ]]; then
    record "$task" "API system/info as admin" PASS "DHIS2 ${v}"
  else
    record "$task" "API system/info as admin" FAIL "no version in the answer"
  fi
  code=$(http_code -L "https://${ip}/${INSTANCE}-glowroot/")
  if [[ $code == 200 ]]; then
    record "$task" "Glowroot" PASS "HTTP ${code}"
  else
    record "$task" "Glowroot" FAIL "HTTP ${code}"
  fi
  code=$(http_code "https://${ip}/munin/")
  if [[ $code == 401 ]]; then
    record "$task" "Munin without credentials" PASS "HTTP 401"
  else
    record "$task" "Munin without credentials" FAIL "HTTP ${code}"
  fi
  code=$(http_code -u "$ADMIN_AUTH" "https://${ip}/munin/")
  if [[ $code == 200 ]]; then
    record "$task" "Munin with admin/district" PASS "HTTP 200"
  else
    record "$task" "Munin with admin/district" WARN "HTTP ${code}"
  fi
  res=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 20 "http://${ip}/${INSTANCE}/" 2>/dev/null || true)
  record "$task" "HTTP redirects to HTTPS" INFO "${res:-no answer}"
}

cmd_check() {
  say "0.2 Check DHIS2 from the LAN"
  require_main
  local cert
  if ! wait_api "$IP" "$INSTANCE" 1800; then
    warn "DHIS2 is not answering on ${IP} after $(dur "$WAIT_SECONDS"); checking anyway"
  fi
  lan_checks "$IP" 0.2
  cert=$(echo | timeout 15 openssl s_client -connect "${IP}:443" 2>/dev/null |
    openssl x509 -noout -subject -enddate 2>/dev/null | paste -sd ' ' - || true)
  record 0.2 "TLS certificate" INFO "${cert:-unknown}"
  if ! is_done db-access; then
    if tcp_open "$IP" 5432; then
      record 0.2 "PostgreSQL closed to the LAN by default" FAIL "port 5432 is open"
    else
      record 0.2 "PostgreSQL closed to the LAN by default" PASS "port 5432 closed"
    fi
  fi
  mark_done check
}

cmd_redeploy() {
  say "0.2 Run deploy.sh again (idempotence)"
  require_main
  # Each run of this step is a new deploy.sh run; a job still running is re-attached.
  local recap FORCE=yes
  deploy_job deploy-2 0.2 "second deploy.sh run" || die "The second deploy.sh run failed."
  recap=$(vh "$IP" recap deploy-2)
  record 0.2 "changes reported by the second run" INFO "changed=$(kv_get recap_changed "$recap")" \
    "$(kv_get recap_changed_by_host "$recap")"
  wait_dhis2 0.2 "DHIS2 ready after the second deploy.sh run" || true
  lan_checks "$IP" 0.2
  mark_done redeploy
}

# --- 0.3 db-access ------------------------------------------------------------------------------

# db_checks <ip> <task> <full|quick>: psql from this host over the LAN
db_checks() {
  local ip=$1 task=$2 mode=$3 out t owner
  if ! tcp_open "$ip" 5432; then
    record "$task" "port 5432 reachable from the LAN" FAIL "${ip}:5432 closed"
    return 1
  fi
  if ! out=$(psql_lan "$ip" require -c "SELECT current_user || ',' || session_user" 2>&1); then
    record "$task" "connect as ${DB_ROLE} over SSL" FAIL "$out"
    return 1
  fi
  [[ $mode == full ]] || return 0
  record "$task" "port 5432 reachable from the LAN" PASS "${ip}:5432"
  record "$task" "connect as ${DB_ROLE} over SSL" PASS "current_user,session_user = ${out}"
  if [[ ${out%%,*} == "$INSTANCE" ]]; then
    record "$task" "sessions act as the owner role" PASS "current_user ${out%%,*}"
  else
    record "$task" "sessions act as the owner role" FAIL "current_user ${out%%,*}"
  fi
  # pg_stat_ssl hides SSL details from a session running as another role (SET
  # ROLE), which is how this role works, so ask the client about its connection.
  out=$(psql_lan "$ip" require -c '\conninfo' 2>&1 || true)
  if grep -qE 'SSL connection \(|SSL Connection *\| *(true|yes)' <<<"$out"; then
    record "$task" "SSL in use" PASS "$(grep -oE 'TLSv[0-9.]+' <<<"$out" | head -n 1 || true)" "psql \\conninfo"
  else
    record "$task" "SSL in use" FAIL "$(tr '\n' ' ' <<<"$out" | cut -c1-200)"
  fi
  t="spike_probe_$(date +%s)"
  owner=$(psql_lan "$ip" require -c "CREATE TABLE ${t} (id int)" \
    -c "SELECT tableowner FROM pg_tables WHERE tablename = '${t}'" -c "DROP TABLE ${t}" 2>&1 || true)
  if [[ $owner == "$INSTANCE" ]]; then
    record "$task" "table created by ${DB_ROLE} is owned by ${INSTANCE}" PASS "owner ${owner}"
  else
    record "$task" "table created by ${DB_ROLE} is owned by ${INSTANCE}" FAIL "$owner"
  fi
  out=$(psql_lan "$ip" disable -c 'SELECT 1' 2>&1 || true)
  if [[ $out == 1 ]]; then
    record "$task" "connections without SSL refused" FAIL "a connection without SSL worked"
  else
    record "$task" "connections without SSL refused" PASS "refused"
  fi
  out=$(psql_lan "$ip" require -c 'SELECT count(*) FROM organisationunit' 2>&1 || true)
  record "$task" "organisation units visible through psql" INFO "$out"
}

cmd_db_access() {
  say "0.3 Open PostgreSQL to the LAN for the '${DB_ROLE}' role"
  require_main
  ensure_psql
  # "Survives a deploy.sh run" needs a real run each time; a job still running is re-attached.
  local out t0 status fwd FORCE=yes
  t0=$(now)
  out=$(vh "$IP" dbaccess-on "$LAN_CIDR" "$DB_ROLE" nat "$INSTANCE")
  record 0.3 "database access set up (DNAT block in before.rules)" PASS "$(dur $(($(now) - t0)))" \
    "LAN ${LAN_CIDR}, interface $(kv_get iface "$out"), postgres container $(kv_get pg_ip "$out")"
  vssh "$IP" "cat /etc/dhis2-stack/secrets/db-${DB_ROLE}" >"$SECRETS/db-${DB_ROLE}"
  chmod 600 "$SECRETS/db-${DB_ROLE}"
  db_checks "$IP" 0.3 full || true

  out=$(vh "$IP" nat-reload-test)
  status=WARN
  if [[ $(kv_get nat_jumps "$out") == 1 ]]; then
    status=PASS
  fi
  record 0.3 "DNAT rules after ufw reload" "$status" "nat_jumps=$(kv_get nat_jumps "$out") nat_rules=$(kv_get nat_rules "$out")" \
    "before the reload: $(kv_get before_reload "$out"); extra jumps are harmless but grow with each reload"

  # The alternative: one more port on upstream's LXD forward, limited by ufw route rules
  vh "$IP" dbaccess-on "$LAN_CIDR" "$DB_ROLE" forward "$INSTANCE" >/dev/null
  if [[ $(psql_lan "$IP" require -c 'SELECT current_user' 2>/dev/null) == "$INSTANCE" ]]; then
    record 0.3 "alternative: LXD forward port plus ufw route rules" PASS "psql works" \
      "$(kv_get forwards "$(vh "$IP" dbaccess-status "$DB_ROLE" "$INSTANCE")")"
    # Upstream manages that forward, so check that its next run keeps the extra port
    deploy_job deploy-3-forward 0.3 "deploy.sh run with the LXD forward port" ||
      die "deploy.sh failed with the LXD forward port in place."
    fwd=$(kv_get forwards "$(vh "$IP" dbaccess-status "$DB_ROLE" "$INSTANCE")")
    if [[ $(psql_lan "$IP" require -c 'SELECT current_user' 2>/dev/null) == "$INSTANCE" ]]; then
      record 0.3 "LXD forward port survives a deploy.sh run" PASS "psql still works" "$fwd"
    else
      record 0.3 "LXD forward port survives a deploy.sh run" FAIL "psql no longer works" "$fwd"
    fi
  else
    record 0.3 "alternative: LXD forward port plus ufw route rules" FAIL "psql failed"
  fi
  vh "$IP" dbaccess-on "$LAN_CIDR" "$DB_ROLE" nat "$INSTANCE" >/dev/null
  if db_checks "$IP" 0.3 quick; then
    record 0.3 "back on the DNAT block" PASS "psql works"
  else
    record 0.3 "back on the DNAT block" FAIL "psql failed"
  fi

  deploy_job deploy-3 0.3 "deploy.sh run with database access on" || die "deploy.sh failed with database access on."
  if db_checks "$IP" 0.3 quick; then
    record 0.3 "database access survives a deploy.sh run" PASS "psql still works"
  else
    record 0.3 "database access survives a deploy.sh run" FAIL "psql no longer works"
  fi
  out=$(vh "$IP" dbaccess-status "$DB_ROLE" "$INSTANCE")
  printf '%s\n' "$out" >"$STATE/dbaccess-after-deploy.txt"
  record 0.3 "rules after the deploy.sh run" INFO \
    "nat_jumps=$(kv_get nat_jumps "$out") nat_rules=$(kv_get nat_rules "$out") hba_lines=$(kv_get hba_lines "$out") ct_ufw_rules=$(kv_get ct_ufw_rules "$out")" \
    "forward policy $(kv_get forward_policy "$out"), ssl $(kv_get ssl "$out")"
  upstream_check 0.3
  mark_done db-access
}

# --- 0.4 seed ----------------------------------------------------------------------------------

cmd_seed() {
  say "0.4 Load the Sierra Leone demo database (${SEED_VERSION})"
  require_main
  local out sql fs used before="" after rc stored present n
  out=$(vh "$IP" seed-fetch "$SEED_VERSION")
  used=$(kv_get seed_version "$out")
  sql=$(kv_get sql "$out")
  fs=$(kv_get filestore "$out")
  record 0.4 "demo database downloaded" PASS "$(dur "$(kv_get download_seconds "$out")")" \
    "sierra-leone/${used}: $(mib "$(kv_get sql_bytes "$out")") MiB .sql.gz, .filestore $(if [[ $fs == none ]]; then echo none; else echo "$(mib "$(kv_get filestore_bytes "$out")") MiB"; fi)"
  if [[ $fs != none ]]; then
    out=$(vh "$IP" filestore-inspect "$fs")
    record 0.4 ".filestore format" INFO "$(kv_get filestore_format "$out"): $(kv_get filestore_magic "$out")" \
      "entries $(kv_get filestore_entries "$out"); top: $(kv_get filestore_top "$out" | cut -c1-300)$(kv_get filestore_text "$out" | cut -c1-200)"
    vssh "$IP" "cat /var/tmp/dhis2-spike/filestore-listing.txt" >"$STATE/filestore-listing.txt" 2>/dev/null || true
  else
    record 0.4 ".filestore format" INFO "none published for ${used}"
  fi
  if is_done db-access; then
    before=$(kv_get "db_setting_${INSTANCE}" "$(vh "$IP" dbaccess-status "$DB_ROLE" "$INSTANCE")")
  fi

  rc=0
  run_job "$IP" seed-restore restore-start seed-restore "$INSTANCE" "$sql" || rc=$?
  out=$(vh "$IP" log-errors seed-restore)
  if ((rc != 0)); then
    record 0.4 "restored with dhis2-restoredb" FAIL "exit ${rc}" "$(kv_get first_errors "$out")"
    die "The restore failed."
  fi
  record 0.4 "restored with dhis2-restoredb" PASS "$(dur "$JOB_SECONDS")" "lines with ERROR in the psql output: $(kv_get error_lines "$out")"

  if is_done db-access; then
    after=$(kv_get "db_setting_${INSTANCE}" "$(vh "$IP" dbaccess-status "$DB_ROLE" "$INSTANCE")")
    record 0.4 "role setting after the restore" INFO "before: ${before}; after: ${after}" \
      "per-database role settings are dropped with the database"
    vh "$IP" dbaccess-role "$DB_ROLE" "$INSTANCE" >/dev/null
    after=$(kv_get "db_setting_${INSTANCE}" "$(vh "$IP" dbaccess-status "$DB_ROLE" "$INSTANCE")")
    if [[ $after == role=* ]]; then
      record 0.4 "role setting re-applied" PASS "$after"
    else
      record 0.4 "role setting re-applied" FAIL "$after"
    fi
  fi
  if [[ $fs != none ]]; then
    out=$(vh "$IP" filestore-install "$INSTANCE" "$fs")
    record 0.4 ".filestore installed" INFO "$(kv_get filestore_files "$out") files from $(kv_get filestore_root "$out")" \
      "folders: $(kv_get filestore_folders "$out")"
  fi

  info "Waiting for DHIS2 to start on the restored database (database migrations run first)"
  if wait_api "$IP" "$INSTANCE" 2700; then
    record 0.4 "DHIS2 ready after the restore" PASS "$(dur "$WAIT_SECONDS")" "DHIS2 ${API_VERSION}"
  else
    record 0.4 "DHIS2 ready after the restore" FAIL "not ready after $(dur "$WAIT_SECONDS")"
    die "DHIS2 did not come back after the restore."
  fi
  if [[ $fs != none ]]; then
    out=$(vh "$IP" filestore-verify "$INSTANCE")
    stored=$(kv_get fileresources_stored "$out")
    present=$(kv_get fileresources_present "$out")
    if [[ $stored == 0 ]]; then
      record 0.4 "file resources found in the file store" INFO "none stored in this database" \
        "nothing to compare; the .filestore rows above show what the archive holds"
    elif [[ $stored =~ ^[0-9]+$ && $present == "$stored" ]]; then
      record 0.4 "file resources found in the file store" PASS "${present} of ${stored}"
    else
      record 0.4 "file resources found in the file store" WARN "${present:-?} of ${stored:-?}"
    fi
    n=$(api "https://${IP}/${INSTANCE}/api/apps" | jq -r 'if type == "array" then length else empty end' 2>/dev/null || true)
    record 0.4 "apps listed by the API" INFO "${n:-unknown}" \
      "$(awk -F/ '{sub(/^\.\//, "")} $1 == "apps" && $2 != "" {print $2}' "$STATE/filestore-listing.txt" 2>/dev/null | sort -u | wc -l) app folders in the .filestore"
  fi
  n=$(api "https://${IP}/${INSTANCE}/api/organisationUnits?fields=id&pageSize=1" | jq -r '.pager.total // empty' 2>/dev/null || true)
  if [[ $n =~ ^[0-9]+$ ]] && ((n > 0)); then
    record 0.4 "organisation units via API" PASS "$n"
  else
    record 0.4 "organisation units via API" FAIL "${n:-none}"
  fi
  if is_done db-access; then
    n=$(psql_lan "$IP" require -c 'SELECT count(*) FROM organisationunit' 2>&1 || true)
    if [[ $n =~ ^[0-9]+$ ]] && ((n > 0)); then
      record 0.4 "organisation units via psql as ${DB_ROLE}" PASS "$n"
    else
      record 0.4 "organisation units via psql as ${DB_ROLE}" FAIL "$n"
    fi
  fi

  if [[ $RUN_ANALYTICS == yes ]]; then
    rc=0
    run_job "$IP" analytics-1 start analytics-1 "$VM_HELPER" analytics "$INSTANCE" 5400 || rc=$?
    out=$(vh "$IP" job-kv analytics-1 2>/dev/null || true)
    if ((rc == 0)); then
      record 0.4 "analytics tables generated" PASS "$(dur "$JOB_SECONDS")"
    else
      record 0.4 "analytics tables generated" FAIL "exit ${rc} after $(dur "$JOB_SECONDS")" "level $(kv_get analytics_level "$out")"
    fi
    if is_done db-access; then
      n=$(psql_lan "$IP" require -c "SELECT count(*) FROM pg_tables WHERE tablename LIKE 'analytics%'" 2>&1 || true)
      record 0.4 "analytics tables in the database" INFO "$n"
    fi
  else
    record 0.4 "analytics tables generated" SKIP "" "RUN_ANALYTICS=no"
  fi
  mark_done seed
}

# --- 0.5 reset-test -------------------------------------------------------------------------------

reset_snapshot() {
  local mode=$1 name label what t0 t_rb marker n off rb_out hw
  case $mode in
    no) name=spike-base label="snapshot reset (no RAM)" what="without RAM" ;;
    ram) name=spike-ram label="snapshot reset (RAM)" what="with RAM" ;;
    ram-sync) name=spike-ramsync label="snapshot reset (RAM, clock sync on)" what="with RAM (clock sync on)" ;;
    *) die "reset_snapshot: unknown mode ${mode}" ;;
  esac
  if grep -qw "$name" <<<"$(qm listsnapshot "$VMID" 2>/dev/null)"; then
    qm delsnapshot "$VMID" "$name" >/dev/null
  fi
  if [[ $mode == ram-sync ]]; then
    # VMs from older kit versions lack hwclock. The agent caches its check for
    # hwclock, so restart it after installing.
    if ! vssh "$IP" 'test -x /sbin/hwclock || { export DEBIAN_FRONTEND=noninteractive
      apt-get -o DPkg::Lock::Timeout=600 -yq install util-linux-extra >/dev/null && systemctl restart qemu-guest-agent; }'; then
      record 0.5 "$label" FAIL "could not install util-linux-extra (hwclock) in the VM"
      return 0
    fi
    wait_agent "$VMID" 60 || true
    hw=$(vssh "$IP" 'test -x /sbin/hwclock && echo yes || echo no' 2>/dev/null || echo unknown)
    record 0.5 "hwclock in the guest" INFO "$hw" "the guest agent refuses guest-set-time without /sbin/hwclock"
  fi
  # A rollback restores the VM config saved in the snapshot, so the clock sync
  # setting has to be in place before the snapshot is taken.
  if [[ $mode == ram ]] && ! set_time_sync 0; then
    record 0.5 "$label" FAIL "could not turn the guest agent's sync-time-on-resume off"
    return 0
  fi
  if [[ $mode == ram-sync ]] && ! set_time_sync 1; then
    record 0.5 "$label" FAIL "could not turn the guest agent's sync-time-on-resume on"
    return 0
  fi
  t0=$(now)
  if [[ $mode != no ]]; then
    qm snapshot "$VMID" "$name" --vmstate 1 --description "Phase 0 spike baseline with RAM" >/dev/null || {
      record 0.5 "snapshot ${what} taken" FAIL "qm snapshot failed"
      return 0
    }
  else
    qm snapshot "$VMID" "$name" --description "Phase 0 spike baseline" >/dev/null || {
      record 0.5 "snapshot ${what} taken" FAIL "qm snapshot failed"
      return 0
    }
  fi
  record 0.5 "snapshot ${what} taken" PASS "$(dur $(($(now) - t0)))"
  if ! marker=$(marker_create "$IP"); then
    record 0.5 "$label" FAIL "could not make a test change through the API"
    return 0
  fi
  t0=$(now)
  if [[ $mode != no ]]; then
    rb_out=$(qm rollback "$VMID" "$name" 2>&1) || {
      record 0.5 "$label" FAIL "qm rollback failed" "$(tail -n 1 <<<"$rb_out")"
      return 0
    }
  else
    rb_out=$(qm rollback "$VMID" "$name" --start 1 2>&1) || {
      record 0.5 "$label" FAIL "qm rollback failed" "$(tail -n 1 <<<"$rb_out")"
      return 0
    }
  fi
  t_rb=$(($(now) - t0))
  # Keep anything Proxmox says about the clock sync or the guest agent
  if [[ $mode != no ]] && grep -qiE 'time|agent' <<<"$rb_out"; then
    record 0.5 "qm rollback output: ${label}" INFO "$(grep -iE 'time|agent' <<<"$rb_out" | head -n 3 | tr '\n' ' ' | cut -c1-300)"
  fi
  if ! vm_running "$VMID"; then
    qm start "$VMID" >/dev/null
  fi
  if wait_api "$IP" "$INSTANCE" 1800; then
    record 0.5 "$label" PASS "DHIS2 ready $(dur $(($(now) - t0))) after the rollback started" "qm rollback took $(dur "$t_rb")"
  else
    record 0.5 "$label" FAIL "DHIS2 not ready after the rollback"
    return 0
  fi
  n=$(marker_count "$IP" "$marker")
  if [[ $n == 0 ]]; then
    record 0.5 "change gone after ${label}" PASS "test constant ${marker} is gone"
  else
    record 0.5 "change gone after ${label}" FAIL "the test constant is still there (${n})"
  fi
  if [[ $mode == ram ]]; then
    off=$(clock_offset "$IP")
    record 0.5 "guest clock right after the RAM rollback" "$(clock_status "$off")" "${off} s against this host" \
      "sync-time-on-resume off (the Proxmox default)"
    sleep 60
    off=$(clock_offset "$IP")
    record 0.5 "guest clock 60 s later" "$(clock_status "$off")" "${off} s against this host"
  elif [[ $mode == ram-sync ]]; then
    off=$(clock_offset "$IP")
    record 0.5 "guest clock right after the RAM rollback with sync-time-on-resume" "$(clock_status "$off")" \
      "${off} s against this host" "agent: $(agent_option)"
  fi
  if [[ $mode != no ]]; then
    qm delsnapshot "$VMID" "$name" >/dev/null || true
  fi
}

agent_option() { qm config "$VMID" --current 1 2>/dev/null | awk '$1 == "agent:" {print $2}' || true; }

time_sync_applied() {
  if [[ $1 == 1 ]]; then
    [[ $(agent_option) == *sync-time-on-resume=1* ]]
  else
    [[ $(agent_option) != *sync-time-on-resume=1* ]]
  fi
}

# set_time_sync <0|1>: whether Proxmox sets the guest clock through the guest
# agent after a RAM rollback; reboots the VM if the change cannot apply live
set_time_sync() {
  local opt="enabled=1,fstrim_cloned_disks=1"
  if [[ $1 == 1 ]]; then
    opt+=",sync-time-on-resume=1"
  fi
  qm set "$VMID" --agent "$opt" >/dev/null || return 1
  if time_sync_applied "$1"; then
    return 0
  fi
  info "Rebooting the VM to apply the guest agent setting"
  qm reboot "$VMID" >/dev/null || return 1
  wait_api "$IP" "$INSTANCE" 1200 || return 1
  time_sync_applied "$1"
}

clock_status() {
  if [[ $1 == unknown ]]; then
    echo WARN
  elif awk -v o="$1" 'BEGIN {exit !(o < -2 || o > 2)}'; then
    echo WARN
  else
    echo PASS
  fi
}

# reset_baseline <ip> <task> <label suffix>: save, change, reset, check
reset_baseline() {
  local ip=$1 task=$2 sfx=$3 out marker t0 n
  if ! out=$(vh "$ip" baseline-save "$INSTANCE"); then
    record "$task" "database baseline saved${sfx}" FAIL "baseline-save failed"
    return 0
  fi
  record "$task" "database baseline saved${sfx}" PASS "$(dur "$(kv_get baseline_save_seconds "$out")")" \
    "$(kv_get baseline_size "$out"), DHIS2 stopped meanwhile"
  if ! wait_api "$ip" "$INSTANCE" 1200; then
    record "$task" "database baseline reset${sfx}" FAIL "DHIS2 did not restart after the save"
    return 0
  fi
  if ! marker=$(marker_create "$ip"); then
    record "$task" "database baseline reset${sfx}" FAIL "could not make a test change through the API"
    return 0
  fi
  t0=$(now)
  if ! out=$(vh "$ip" baseline-reset "$INSTANCE" "$DB_ROLE"); then
    record "$task" "database baseline reset${sfx}" FAIL "baseline-reset failed"
    return 0
  fi
  if wait_api "$ip" "$INSTANCE" 1800; then
    record "$task" "database baseline reset${sfx}" PASS "DHIS2 ready $(dur $(($(now) - t0))) after the reset started" \
      "database copy took $(dur "$(kv_get baseline_reset_seconds "$out")")"
  else
    record "$task" "database baseline reset${sfx}" FAIL "DHIS2 not ready after the reset"
    return 0
  fi
  n=$(marker_count "$ip" "$marker")
  if [[ $n == 0 ]]; then
    record "$task" "change gone after database baseline reset${sfx}" PASS "test constant ${marker} is gone"
  else
    record "$task" "change gone after database baseline reset${sfx}" FAIL "the test constant is still there (${n})"
  fi
  if is_done db-access; then
    if [[ $(psql_lan "$ip" require -c 'SELECT current_user' 2>/dev/null) == "$INSTANCE" ]]; then
      record "$task" "${DB_ROLE} works after the reset${sfx}" PASS "sessions act as ${INSTANCE}"
    else
      record "$task" "${DB_ROLE} works after the reset${sfx}" FAIL "psql failed or the role setting is missing"
    fi
  fi
}

cmd_reset_test() {
  say "0.5 Resets: snapshots with and without RAM, and a database baseline"
  require_main
  wait_api "$IP" "$INSTANCE" 900 || die "DHIS2 is not answering on ${IP}."
  if [[ $(snapshot_support "$STORAGE") == yes ]]; then
    reset_snapshot no
    reset_snapshot ram
    reset_snapshot ram-sync
  else
    record 0.5 "snapshot resets" SKIP "" "${STORAGE} cannot take snapshots"
  fi
  reset_baseline "$IP" 0.5 ""
  mark_done reset-test
}

# --- 0.6 clone-test --------------------------------------------------------------------------------

compare_fact() {
  local task=$1 check=$2 key=$3 a b
  a=$(kv_get "$key" "$4")
  b=$(kv_get "$key" "$5")
  if [[ -n $b && $a != "$b" ]]; then
    record "$task" "$check" PASS "${b:0:40}"
  else
    record "$task" "$check" FAIL "same as the source (${b:0:40})"
  fi
}

# boot_and_verify <vmid> <ip> <label>: start a copy and check it is its own VM
boot_and_verify() {
  local id=$1 ip=$2 label=$3 t0 t_ssh out fwd
  t0=$(now)
  qm start "$id" >/dev/null
  if ! wait_ssh "$ip" 900; then
    record 0.6 "${label} ready" FAIL "no SSH on ${ip}"
    return 1
  fi
  t_ssh=$(($(now) - t0))
  if wait_api "$ip" "$INSTANCE" 1800; then
    record 0.6 "${label} ready" PASS "DHIS2 answers on ${ip} $(dur $(($(now) - t0))) after start" "SSH after $(dur "$t_ssh")"
  else
    record 0.6 "${label} ready" FAIL "DHIS2 does not answer on ${ip}"
  fi
  push_helpers "$ip"
  out=$(vh "$ip" facts)
  printf '%s\n' "$out" >"$STATE/facts-${id}.txt"
  compare_fact 0.6 "${label}: new SMBIOS UUID" product_uuid "$(cat "$STATE/facts-main.txt")" "$out"
  compare_fact 0.6 "${label}: new machine ID" machine_id "$(cat "$STATE/facts-main.txt")" "$out"
  compare_fact 0.6 "${label}: new SSH host keys" hostkey_fp "$(cat "$STATE/facts-main.txt")" "$out"
  fwd=$(kv_get forwards "$out")
  if [[ $fwd == *"${ip}["* && $fwd != *"${IP}["* ]]; then
    record 0.6 "${label}: LXD forward on the new address" PASS "$fwd"
  else
    record 0.6 "${label}: LXD forward on the new address" FAIL "$fwd"
  fi
  record 0.6 "${label}: containers" INFO "$(kv_get containers "$out")"
  record 0.6 "${label}: re-identification" INFO "$(kv_get reidentify "$out" | cut -c1-500)"
  if is_done db-access; then
    if [[ $(psql_lan "$ip" require -c 'SELECT current_user' 2>/dev/null) == "$INSTANCE" ]]; then
      record 0.6 "${label}: psql as ${DB_ROLE}" PASS "$ip"
    else
      record 0.6 "${label}: psql as ${DB_ROLE}" FAIL "$ip"
    fi
  fi
  if vm_running "$VMID"; then
    if [[ -n $(api_version "$IP") ]]; then
      record 0.6 "${label}: source VM unaffected" PASS "${IP} still answers"
    else
      record 0.6 "${label}: source VM unaffected" FAIL "${IP} does not answer"
    fi
  fi
}

remove_if_ours() {
  vm_exists "$1" || return 0
  vm_is_ours "$1" || die "VMID $1 is in use by another guest ($(vm_summary "$1"))."
  info "Removing VM $1 left from an earlier run"
  destroy_vm "$1" quiet
}

clone_full_copy() {
  local t0 how="source stopped"
  local -a fmt=()
  if vm_exists "$TEMPLATE_VMID" && vm_is_template "$TEMPLATE_VMID"; then
    ok "Template ${TEMPLATE_VMID} already exists; skipping the full copy"
    return 0
  fi
  remove_if_ours "$TEMPLATE_VMID"
  check_ram "$MEMORY_MB" "the copy of the VM"
  if [[ -n $(disk_format "$STORAGE") ]]; then
    fmt=(--format qcow2)
  fi
  if vm_running "$VMID"; then
    how="source running"
  fi
  info "Copying VM ${VMID} to ${TEMPLATE_VMID} (full clone, ${how})"
  t0=$(now)
  if ! qm clone "$VMID" "$TEMPLATE_VMID" --full 1 --name "${VM_NAME}-tpl" --storage "$STORAGE" "${fmt[@]}" >/dev/null; then
    record 0.6 "full copy of the VM (Proxmox Clone)" FAIL "qm clone --full failed"
    die "Could not copy VM ${VMID}; the template and clone tests need that copy."
  fi
  record 0.6 "full copy of the VM (Proxmox Clone)" PASS "$(dur $(($(now) - t0)))" "$how"
  qm set "$TEMPLATE_VMID" --ipconfig0 "ip=${CLONE2_IP_CIDR},gw=${GATEWAY}" >/dev/null
  boot_and_verify "$TEMPLATE_VMID" "$CLONE2_IP" "full copy" || true
}

clone_template() {
  local t0
  if vm_exists "$TEMPLATE_VMID" && vm_is_template "$TEMPLATE_VMID"; then
    ok "Template ${TEMPLATE_VMID} already exists"
    return 0
  fi
  vm_exists "$TEMPLATE_VMID" || die "No copy to turn into a template: run './phase0.sh clone-test full-copy' first."
  if vm_running "$TEMPLATE_VMID"; then
    info "Sealing ${TEMPLATE_VMID} (cloud-init clean, machine ID, SSH host keys, fstrim), then powering it off"
    push_helpers "$CLONE2_IP" || true
    vh "$CLONE2_IP" seal || true
  fi
  if ! wait_vm_stopped "$TEMPLATE_VMID" 300; then
    qm shutdown "$TEMPLATE_VMID" --timeout 120 >/dev/null 2>&1 || qm stop "$TEMPLATE_VMID" >/dev/null
  fi
  t0=$(now)
  qm template "$TEMPLATE_VMID" >/dev/null
  qm set "$TEMPLATE_VMID" --tags "dhis2;dhis2-template;dhis2-spike" >/dev/null 2>&1 || true
  record 0.6 "sealed and converted to a template" PASS "$(dur $(($(now) - t0)))" "qm template ${TEMPLATE_VMID}"
}

need_template() {
  if ! vm_exists "$TEMPLATE_VMID" || ! vm_is_template "$TEMPLATE_VMID"; then
    die "No template yet: run './phase0.sh clone-test template' first."
  fi
}

# Evidence that a clone of the template shares its disk. LVM-thin clones keep
# a plain vm-<id>-disk-N name, so ask LVM for the thin volume's origin there.
linked_evidence() {
  local vol path origin
  vol=$(sed -n 's/^scsi0: \([^,]*\).*/\1/p' <<<"$(vm_config "$1")")
  if [[ $vol == *"base-${TEMPLATE_VMID}-"* ]]; then
    echo "$vol"
    return 0
  fi
  path=$(pvesm path "$vol" 2>/dev/null || true)
  if [[ $path == /dev/* ]] && command -v lvs >/dev/null 2>&1; then
    origin=$(lvs --noheadings -o origin "$path" 2>/dev/null | xargs || true)
    if [[ -n $origin ]]; then
      echo "${vol}, thin snapshot of ${origin}"
      return 0
    fi
  fi
  echo "$vol"
}

clone_linked() {
  local t0 kind out
  need_template
  remove_if_ours "$CLONE_VMID"
  check_ram "$MEMORY_MB" "the linked clone"
  t0=$(now)
  # Without --full, cloning a template either links or fails; it never copies.
  if out=$(qm clone "$TEMPLATE_VMID" "$CLONE_VMID" --name "${VM_NAME}-c1" 2>&1); then
    kind="linked: $(linked_evidence "$CLONE_VMID")"
  else
    record 0.6 "linked clones on ${STORAGE}" INFO "not supported" "${out##*$'\n'}"
    t0=$(now)
    if ! qm clone "$TEMPLATE_VMID" "$CLONE_VMID" --full 1 --name "${VM_NAME}-c1" >/dev/null; then
      record 0.6 "clone of the template" FAIL "qm clone failed, linked and full"
      return 0
    fi
    kind="full copy, because ${STORAGE} cannot make linked clones"
  fi
  record 0.6 "clone of the template" PASS "$(dur $(($(now) - t0)))" "$kind"
  qm set "$CLONE_VMID" --ipconfig0 "ip=${CLONE_IP_CIDR},gw=${GATEWAY}" --tags "dhis2;dhis2-lab;dhis2-spike" >/dev/null
  boot_and_verify "$CLONE_VMID" "$CLONE_IP" "linked clone" || true
  if [[ $KEEP_CLONES != yes ]]; then
    destroy_vm "$CLONE_VMID"
  fi
}

clone_nosnap() {
  local t0
  local -a fmt=()
  if [[ -z $STORAGE_NOSNAP ]]; then
    record 0.6 "full clone on storage without snapshots" SKIP "" "STORAGE_NOSNAP is not set"
    return 0
  fi
  need_template
  remove_if_ours "$CLONE2_VMID"
  check_ram "$MEMORY_MB" "the full clone"
  case $(storage_type "$STORAGE_NOSNAP") in
    dir | nfs | cifs | glusterfs) fmt=(--format raw) ;;
  esac
  t0=$(now)
  if ! qm clone "$TEMPLATE_VMID" "$CLONE2_VMID" --full 1 --storage "$STORAGE_NOSNAP" "${fmt[@]}" --name "${VM_NAME}-c2" >/dev/null; then
    record 0.6 "full clone on storage without snapshots" FAIL "qm clone to ${STORAGE_NOSNAP} failed"
    return 0
  fi
  record 0.6 "full clone on storage without snapshots" PASS "$(dur $(($(now) - t0)))" \
    "${STORAGE_NOSNAP} ($(storage_type "$STORAGE_NOSNAP"))"
  qm set "$CLONE2_VMID" --ipconfig0 "ip=${CLONE2_IP_CIDR},gw=${GATEWAY}" --tags "dhis2;dhis2-lab;dhis2-spike" >/dev/null
  boot_and_verify "$CLONE2_VMID" "$CLONE2_IP" "full clone without snapshots" || true
  if qm snapshot "$CLONE2_VMID" spike-test >/dev/null 2>&1; then
    record 0.6 "snapshots on ${STORAGE_NOSNAP}" INFO "possible after all"
    qm delsnapshot "$CLONE2_VMID" spike-test >/dev/null 2>&1 || true
  else
    record 0.6 "snapshots on ${STORAGE_NOSNAP}" INFO "refused, as expected"
  fi
  reset_baseline "$CLONE2_IP" 0.5 " (storage without snapshots)"
  destroy_vm "$CLONE2_VMID"
}

clone_from_snapshot() {
  local t0
  if ! grep -qw spike-base <<<"$(qm listsnapshot "$VMID" 2>/dev/null)"; then
    record 0.6 "full clone from a snapshot" SKIP "" "VM ${VMID} has no spike-base snapshot (reset-test makes it)"
    return 0
  fi
  remove_if_ours "$CLONE2_VMID"
  check_ram "$MEMORY_MB" "the clone from a snapshot"
  t0=$(now)
  if ! qm clone "$VMID" "$CLONE2_VMID" --snapname spike-base --full 1 --name "${VM_NAME}-c3" >/dev/null; then
    record 0.6 "full clone from a snapshot" FAIL "qm clone --snapname failed"
    return 0
  fi
  record 0.6 "full clone from a snapshot" PASS "$(dur $(($(now) - t0)))" "snapshot spike-base of ${VMID}"
  qm set "$CLONE2_VMID" --ipconfig0 "ip=${CLONE2_IP_CIDR},gw=${GATEWAY}" >/dev/null
  boot_and_verify "$CLONE2_VMID" "$CLONE2_IP" "clone from a snapshot" || true
  destroy_vm "$CLONE2_VMID"
}

cmd_clone_test() {
  local part=${1:-all}
  say "0.6 Templates and clones (${part})"
  require_main
  wait_api "$IP" "$INSTANCE" 900 || die "DHIS2 is not answering on ${IP}."
  vh "$IP" facts >"$STATE/facts-main.txt"
  if [[ $STOP_MAIN == yes ]]; then
    info "Shutting the main VM down for the clone tests (--stop-main)"
    qm shutdown "$VMID" --timeout 300 >/dev/null 2>&1 || qm stop "$VMID" >/dev/null
    # Start it again however this step ends.
    trap 'info "Starting the main VM again"; qm start "$VMID" >/dev/null 2>&1 || true' EXIT
  fi
  case $part in
    all)
      clone_full_copy
      clone_template
      clone_linked
      clone_nosnap
      clone_from_snapshot
      ;;
    full-copy) clone_full_copy ;;
    template) clone_template ;;
    linked) clone_linked ;;
    nosnap) clone_nosnap ;;
    from-snapshot) clone_from_snapshot ;;
    *) die "Unknown part '${part}': use full-copy, template, linked, nosnap or from-snapshot." ;;
  esac
  if [[ $part == all ]]; then
    mark_done clone-test
  fi
}

# --- 0.7 tunnel-test -------------------------------------------------------------------------------

# wait_public_api <base url> <timeout> [curl options]: polls until the DHIS2
# API answers through the URL; sets WAIT_SECONDS
wait_public_api() {
  local base=$1 timeout=$2 t0 v
  shift 2
  t0=$(now)
  while (($(now) - t0 < timeout)); do
    v=$(api "$@" "${base}/${INSTANCE}/api/system/info" | jq -r '.version // empty' 2>/dev/null || true)
    if [[ -n $v ]]; then
      WAIT_SECONDS=$(($(now) - t0))
      return 0
    fi
    sleep 5
  done
  return 1
}

# login_result [curl options] <url>: final status and address after redirects
login_result() { curl -sk -L -o /dev/null -w '%{http_code} %{url_effective}' --max-time 60 "$@" 2>/dev/null || true; }

# An address of Cloudflare's edge. Every edge address serves every proxied
# name, so a new quick tunnel can be reached through one before its DNS record
# is visible. Asking DNS too early gets a "no such name" answer that resolvers
# cache for minutes.
cf_edge_ip() { getent ahostsv4 trycloudflare.com 2>/dev/null | awk 'NR == 1 {print $1}' || true; }

named_tunnel_test() {
  local out code
  info "In Cloudflare, ${CF_PUBLIC_HOSTNAME} should use service https://172.19.2.2:443, path ^/${INSTANCE}(/.*)?\$ and No TLS Verify."
  out=$(vh "$IP" tunnel-named-start <<<"$CF_TUNNEL_TOKEN" 2>&1 || true)
  if [[ $(kv_get named_tunnel "$out") != connected ]]; then
    record 0.7 "named tunnel connected from the VM" FAIL "$(kv_get named_tunnel "$out")"
    return 0
  fi
  record 0.7 "named tunnel connected from the VM" PASS "cloudflared service"
  if wait_public_api "https://${CF_PUBLIC_HOSTNAME}" 180; then
    record 0.7 "named tunnel publishes /${INSTANCE}" PASS "https://${CF_PUBLIC_HOSTNAME}/${INSTANCE}" "after $(dur "$WAIT_SECONDS")"
  else
    record 0.7 "named tunnel publishes /${INSTANCE}" FAIL "no API answer at https://${CF_PUBLIC_HOSTNAME}/${INSTANCE}"
  fi
  code=$(http_code -L "https://${CF_PUBLIC_HOSTNAME}/${INSTANCE}-glowroot/")
  if [[ $code != 200 ]]; then
    record 0.7 "Glowroot not published through the tunnel" PASS "HTTP ${code}"
  else
    record 0.7 "Glowroot not published through the tunnel" FAIL "HTTP 200: check the path rule"
  fi
  code=$(http_code "https://${CF_PUBLIC_HOSTNAME}/munin/")
  if [[ $code != 200 && $code != 401 ]]; then
    record 0.7 "Munin not published through the tunnel" PASS "HTTP ${code}"
  else
    record 0.7 "Munin not published through the tunnel" FAIL "HTTP ${code}: check the path rule"
  fi
  if [[ $KEEP_TUNNEL != yes ]]; then
    vh "$IP" tunnel-named-stop >/dev/null 2>&1 || true
    record 0.7 "named tunnel removed from the VM" INFO "cloudflared service uninstalled"
  fi
}

cmd_tunnel_test() {
  say "0.7 External access with cloudflared inside the VM"
  require_main
  wait_api "$IP" "$INSTANCE" 900 || die "DHIS2 is not answering on ${IP}."
  # Each run gets a new quick-tunnel address, so its deploy.sh runs must really run.
  local out url host edge route="through DNS" res conf FORCE=yes
  local -a via=()
  out=$(vh "$IP" tunnel-install)
  record 0.7 "cloudflared installed in the VM" INFO "$(kv_get cloudflared "$out")"

  out=$(vh "$IP" tunnel-quick-start) || die "The quick tunnel did not start."
  url=$(kv_get quick_url "$out")
  host=${url#https://}
  record 0.7 "quick tunnel connected to Cloudflare" INFO "$(kv_get quick_connected "$out")" "$url"
  edge=$(cf_edge_ip)
  if [[ -n $edge ]]; then
    via=(--resolve "${host}:443:${edge}")
    route="through Cloudflare edge ${edge}"
  fi
  if wait_public_api "$url" 180 "${via[@]}"; then
    record 0.7 "quick tunnel reaches the DHIS2 API" PASS "after $(dur "$WAIT_SECONDS")" "${url}, ${route}"
  elif ((${#via[@]})) && wait_public_api "$url" 300; then
    via=()
    record 0.7 "quick tunnel reaches the DHIS2 API" PASS "through DNS, $(dur "$WAIT_SECONDS") after the edge address gave up" "$url"
  else
    record 0.7 "quick tunnel reaches the DHIS2 API" FAIL "$url"
  fi
  res=$(login_result "${via[@]}" "${url}/${INSTANCE}/")
  if [[ ${res%% *} == 200 ]]; then
    record 0.7 "login page through the tunnel" PASS "${res#* }"
  else
    record 0.7 "login page through the tunnel" FAIL "$res"
  fi

  vh "$IP" base-url "$INSTANCE" "${url}/${INSTANCE}" >/dev/null
  deploy_job deploy-url-on 0.7 "deploy.sh run with server_base_url set" || die "deploy.sh failed while setting server_base_url."
  conf=$(vh "$IP" dhis-conf "$INSTANCE")
  if [[ $(kv_get base_url "$conf") == "${url}/${INSTANCE}" ]]; then
    record 0.7 "server.base.url written while fqdn is empty" PASS "$(kv_get base_url "$conf")" "server.https = $(kv_get https "$conf")"
  else
    record 0.7 "server.base.url written while fqdn is empty" FAIL "'$(kv_get base_url "$conf")'"
  fi
  wait_dhis2 0.7 "DHIS2 ready after setting server_base_url" || true
  if [[ -n $(api_version "$IP") ]]; then
    record 0.7 "LAN API by IP still works" PASS "$IP"
  else
    record 0.7 "LAN API by IP still works" FAIL "$IP"
  fi
  res=$(login_result "https://${IP}/${INSTANCE}/")
  if [[ ${res%% *} == 200 && ${res#* } == *"${IP}"* ]]; then
    record 0.7 "LAN login page by IP with server_base_url" PASS "${res#* }"
  else
    record 0.7 "LAN login page by IP with server_base_url" WARN "$res" "a browser on the LAN would end up on the public address"
  fi
  if wait_public_api "$url" 300 "${via[@]}"; then
    res=$(login_result "${via[@]}" "${url}/${INSTANCE}/")
    record 0.7 "login page through the tunnel with server_base_url" INFO "$res"
  fi

  vh "$IP" base-url "$INSTANCE" - >/dev/null
  deploy_job deploy-url-off 0.7 "deploy.sh run with server_base_url cleared" || die "deploy.sh failed while clearing server_base_url."
  conf=$(vh "$IP" dhis-conf "$INSTANCE")
  if [[ -z $(kv_get base_url "$conf") ]]; then
    record 0.7 "server.base.url removed again" PASS "not in dhis.conf"
  else
    record 0.7 "server.base.url removed again" FAIL "$(kv_get base_url "$conf")"
  fi
  vh "$IP" tunnel-quick-stop >/dev/null 2>&1 || true
  if getent ahostsv4 "$host" >/dev/null 2>&1; then
    record 0.7 "quick-tunnel name in DNS" INFO "resolves from this host"
  else
    record 0.7 "quick-tunnel name in DNS" INFO "does not resolve from this host yet" "a new name looked up too early is cached as missing"
  fi
  # Clearing the URL restarts Tomcat; later steps expect DHIS2 to answer.
  wait_dhis2 0.7 "DHIS2 ready after clearing server_base_url" || true

  if [[ -n $CF_TUNNEL_TOKEN && -n $CF_PUBLIC_HOSTNAME ]]; then
    named_tunnel_test
  else
    record 0.7 "named tunnel" SKIP "" "CF_TUNNEL_TOKEN and CF_PUBLIC_HOSTNAME are not set"
  fi
  mark_done tunnel-test
}

# --- 0.2 add-instance -------------------------------------------------------------------------------

cmd_add_instance() {
  say "0.2 Add DHIS2 ${SECOND_INSTANCE_VERSION} (${SECOND_INSTANCE_NAME}) next to ${DHIS2_VERSION}"
  require_main
  local out
  vh "$IP" add-instance "$SECOND_INSTANCE_NAME" "$SECOND_INSTANCE_IP" "$SECOND_INSTANCE_VERSION"
  out=$(vh "$IP" mem "$MEMORY_MB" "$INSTANCE" "$SECOND_INSTANCE_NAME")
  record 0.2 "memory settings for two instances" INFO "heap $(kv_get heap "$out") each"
  deploy_job deploy-instance2 0.2 "deploy.sh run adding ${SECOND_INSTANCE_NAME}" ||
    die "deploy.sh failed while adding ${SECOND_INSTANCE_NAME}."
  if wait_api "$IP" "$SECOND_INSTANCE_NAME" 1800; then
    record 0.2 "second instance answers" PASS "DHIS2 ${API_VERSION} at /${SECOND_INSTANCE_NAME}"
  else
    record 0.2 "second instance answers" FAIL "/${SECOND_INSTANCE_NAME} does not answer"
  fi
  if wait_api "$IP" "$INSTANCE" 900; then
    record 0.2 "first instance still answers" PASS "DHIS2 ${API_VERSION} at /${INSTANCE}"
  else
    record 0.2 "first instance still answers" FAIL "/${INSTANCE} does not answer"
  fi
  out=$(vssh "$IP" "lxc exec ${SECOND_INSTANCE_NAME} -- sh -c '. /etc/os-release; echo \$VERSION_ID'" 2>/dev/null || true)
  record 0.2 "container OS of ${SECOND_INSTANCE_NAME}" INFO "Ubuntu ${out:-unknown}"
  out=$(vh "$IP" facts)
  record 0.2 "RAM with two instances" INFO "$(kv_get mem_used_mb "$out") of $(kv_get mem_total_mb "$out") MiB used" \
    "$(kv_get mem_available_mb "$out") MiB available"
  upstream_check 0.2
  mark_done add-instance
}

# --- 0.8 engine-probe -------------------------------------------------------------------------------

# run_probe <tty|term|log> <VAR=value>...: run engine-probe-vm.sh like a one-liner would.
# tty: the wizard, on the terminal. term: unattended, on the terminal (the
# engine's spinner would flood the log). log: through this command's log.
run_probe() {
  local where=$1
  shift
  local -a probe=(bash "$KIT_DIR/engine-probe-vm.sh")
  if [[ -n $REPO_RAW_URL ]]; then
    probe=(bash -c "$(curl -fsSL "${REPO_RAW_URL}/spike/engine-probe-vm.sh")")
  fi
  case $where in
    tty) env "$@" "${probe[@]}" >&3 2>&4 </dev/tty ;;
    term) env "$@" "${probe[@]}" >&3 2>&4 </dev/null ;;
    *) env "$@" "${probe[@]}" </dev/null ;;
  esac
}

probe_verify() {
  local mode=$1 res id cfg json want_ip
  if [[ ! -f $STATE/probe-result.env ]]; then
    record 0.8 "probe wrote its result" FAIL "no ${STATE}/probe-result.env"
    return 0
  fi
  res=$(cat "$STATE/probe-result.env")
  id=$(kv_get VMID "$res")
  cfg=$(vm_config "$id")
  record 0.8 "probe VM" INFO "VMID ${id}, $(sed -n 's/^cores: //p' <<<"$cfg") vCPU, $(sed -n 's/^memory: //p' <<<"$cfg") MiB" \
    "$(sed -n 's/^scsi0: //p' <<<"$cfg" | grep -o 'size=[^,]*' || true); $(sed -n 's/^ipconfig0: //p' <<<"$cfg")"
  if [[ $mode == unattended ]]; then
    if [[ $(sed -n 's/^cores: //p' <<<"$cfg") == 2 && $(sed -n 's/^memory: //p' <<<"$cfg") == 3072 &&
      $(sed -n 's/^scsi0: //p' <<<"$cfg") == *size=12G* ]]; then
      record 0.8 "VM_CORES, VM_RAM and VM_DISK_SIZE applied" PASS "2 vCPU, 3072 MiB, 12G"
    else
      record 0.8 "VM_CORES, VM_RAM and VM_DISK_SIZE applied" FAIL "see the probe VM line"
    fi
  fi
  if [[ $(sed -n 's/^ciupgrade: //p' <<<"$cfg") == 0 ]]; then
    record 0.8 "cloud-init package upgrade turned off" PASS "ciupgrade 0" "the engine had set $(kv_get CIUPGRADE_FROM_ENGINE "$res")"
  else
    record 0.8 "cloud-init package upgrade turned off" FAIL "ciupgrade $(sed -n 's/^ciupgrade: //p' <<<"$cfg")"
  fi
  if grep -q '^tags:.*dhis2-probe' <<<"$cfg"; then
    record 0.8 "tags set" PASS "$(sed -n 's/^tags: //p' <<<"$cfg")"
  else
    record 0.8 "tags set" FAIL "$(sed -n 's/^tags: //p' <<<"$cfg")"
  fi
  if [[ $mode == unattended && $PROBE_IP_CIDR != dhcp ]]; then
    want_ip="ip=${PROBE_IP_CIDR},gw=${GATEWAY}"
    if [[ $(sed -n 's/^ipconfig0: //p' <<<"$cfg") == "$want_ip" ]]; then
      record 0.8 "static address through CLOUDINIT_* variables" PASS "$want_ip"
    else
      record 0.8 "static address through CLOUDINIT_* variables" FAIL "$(sed -n 's/^ipconfig0: //p' <<<"$cfg")"
    fi
  fi
  json=$(qm guest exec "$id" --timeout 30 -- cat /var/lib/dhis2-probe/firstboot.json 2>/dev/null |
    jq -r '."out-data" // empty' 2>/dev/null || true)
  if [[ -n $json ]]; then
    record 0.8 "first-boot unit ran (vm_firstboot_unit)" PASS "$(jq -r '"finished " + .finished' <<<"$json" 2>/dev/null || true)" \
      "ip $(jq -r '.ip' <<<"$json" 2>/dev/null || true), uuid $(jq -r '.uuid' <<<"$json" 2>/dev/null || true)"
  else
    record 0.8 "first-boot unit ran (vm_firstboot_unit)" FAIL "no /var/lib/dhis2-probe/firstboot.json"
  fi
  record 0.8 "progress followed through the guest agent" INFO "$(kv_get FOLLOWED "$res")"
}

cmd_engine_probe() {
  local mode=${1:-unattended} v rc expect t0 id
  local -a base run
  [[ $mode == unattended || $mode == interactive ]] || die "Use 'engine-probe unattended' or 'engine-probe interactive'."
  say "0.8 Engine probe from this repository (${mode})"
  ensure_key
  base=(ENGINE_REF="$ENGINE_REF" TESTED_PVE="$TESTED_PVE" DHIS2_PROBE_RESULT="$STATE/probe-result.env"
    COMMUNITY_SCRIPTS_CORE_URL="https://raw.githubusercontent.com/community-scripts/core/${ENGINE_REF}")
  if [[ -n $REPO_RAW_URL ]]; then
    base+=(DHIS2_PROXMOX_URL="$REPO_RAW_URL")
  else
    record 0.8 "unofficial-source notice" SKIP "" "REPO_RAW_URL is not set, so the probe ran from this checkout"
  fi

  for v in "$TESTED_PVE" 9.99 10.0; do
    expect=0
    if [[ $v == 10.* ]]; then
      expect=105
    fi
    rc=0
    run_probe log "${base[@]}" VM_UNATTENDED=1 DHIS2_PROBE_GATE_ONLY=1 DHIS2_FAKE_PVE_VERSION="$v" || rc=$?
    if [[ $rc == "$expect" ]]; then
      record 0.8 "version gate with Proxmox VE ${v}" PASS "exit ${rc}"
    else
      record 0.8 "version gate with Proxmox VE ${v}" FAIL "exit ${rc}, expected ${expect}"
    fi
  done

  if vm_exists "$PROBE_VMID"; then
    vm_is_ours "$PROBE_VMID" || die "VMID ${PROBE_VMID} is in use by another guest ($(vm_summary "$PROBE_VMID"))."
    confirm "Remove the probe VM ${PROBE_VMID} from an earlier run?" || die "Stopped."
    destroy_vm "$PROBE_VMID" quiet
  fi
  rm -f "$STATE/probe-result.env"
  run=("${base[@]}" CLOUDINIT_SSH_KEYS="$SSHKEYS" CLOUDINIT_KEY_ONLY=yes CLOUDINIT_DNS="$VM_DNS")
  t0=$(now)
  rc=0
  if [[ $mode == unattended ]]; then
    if [[ $PROBE_IP_CIDR == dhcp ]]; then
      run+=(var_dhis2_ip=dhcp)
    else
      run+=(var_dhis2_ip="$PROBE_IP_CIDR" var_dhis2_gw="$GATEWAY")
    fi
    run+=(VM_UNATTENDED=1 VM_VMID="$PROBE_VMID" VM_HOSTNAME=dhis2-probe VM_CORES=2 VM_RAM=3072 VM_DISK_SIZE=12G
      VM_STORAGE="$STORAGE" VM_BRIDGE="$BRIDGE" VM_CLOUD_INIT=yes)
    if [[ -n $VLAN ]]; then
      run+=(VM_VLAN="$VLAN")
    fi
    run_probe term "${run[@]}" || rc=$?
  else
    info "Answer the wizard as you like (Advanced asks for vCPU, RAM, disk and the network); the checks afterwards read what it created."
    run_probe tty "${run[@]}" || rc=$?
  fi
  if ((rc != 0)); then
    record 0.8 "probe script run (${mode})" FAIL "exit ${rc}"
    return 0
  fi
  record 0.8 "probe script run (${mode})" PASS "$(dur $(($(now) - t0)))"
  probe_verify "$mode"
  # The probe VM has done its job; stop it holding host RAM through later steps.
  id=$(kv_get VMID "$(cat "$STATE/probe-result.env" 2>/dev/null || true)")
  if [[ $KEEP_CLONES == yes ]]; then
    info "Keeping probe VM ${id} (KEEP_CLONES=yes)"
  elif [[ -n $id ]] && vm_exists "$id" && vm_is_ours "$id"; then
    destroy_vm "$id"
  fi
  mark_done engine-probe
}

# --- report, bundle, status, ssh, cleanup ------------------------------------------------------------

task_title() {
  case $1 in
    env) echo "Environment" ;;
    0.1) echo "0.1 Build by hand" ;;
    0.2) echo "0.2 LAN checks, idempotence and mixed versions" ;;
    0.3) echo "0.3 Database access" ;;
    0.4) echo "0.4 Demo data" ;;
    0.5) echo "0.5 Resets" ;;
    0.6) echo "0.6 Templates and clones" ;;
    0.7) echo "0.7 External access" ;;
    0.8) echo "0.8 Engine probe" ;;
    teardown) echo "Teardown" ;;
    *) echo "$1" ;;
  esac
}

# The latest result of each check of a task, as a Markdown table
results_table() {
  awk -F'\t' -v t="$1" '
    $2 == t { if (!($3 in seen)) { seen[$3] = 1; order[++n] = $3 } row[$3] = $0 }
    END {
      if (n == 0) exit
      print "| Check | Result | Value | Notes |"
      print "|---|---|---|---|"
      for (i = 1; i <= n; i++) {
        split(row[order[i]], f, "\t")
        for (j = 3; j <= 6; j++) gsub(/\|/, "/", f[j])
        printf "| %s | %s | %s | %s |\n", f[3], f[4], f[5], f[6]
      }
    }' "$RESULTS"
}

status_of() { awk -F'\t' -v t="$1" -v c="$2" '$2 == t && $3 == c {s = $4} END {print s}' "$RESULTS"; }

last_status_of_check() { awk -F'\t' -v c="$1" '$3 == c {s = $4} END {print s}' "$RESULTS"; }

criteria_rows() {
  local c1=no c2=no c3=no c4=no c5=no
  if [[ $(status_of 0.4 "organisation units via API") == PASS && $(status_of 0.2 "login page") == PASS ]]; then c1=yes; fi
  if [[ $(status_of 0.3 "connect as ${DB_ROLE} over SSL") == PASS ]]; then c2=yes; fi
  if [[ $(status_of 0.5 "change gone after snapshot reset (no RAM)") == PASS ||
    $(status_of 0.5 "change gone after snapshot reset (RAM)") == PASS ||
    $(status_of 0.5 "change gone after database baseline reset") == PASS ]]; then c3=yes; fi
  if [[ $(status_of 0.6 "linked clone ready") == PASS || $(status_of 0.6 "full copy ready") == PASS ]]; then c4=yes; fi
  if [[ $(last_status_of_check "upstream files unmodified") == PASS ]]; then c5=yes; fi
  echo "| Criterion | Met |"
  echo "|---|---|"
  echo "| A seeded DHIS2 answers on the LAN at a static IP | ${c1} |"
  echo "| psql from the LAN works with the ${DB_ROLE} role | ${c2} |"
  echo "| A reset has been demonstrated | ${c3} |"
  echo "| A clone has been demonstrated | ${c4} |"
  echo "| No upstream files were modified | ${c5} |"
  echo
  if [[ "$c1$c2$c3$c4$c5" == yesyesyesyesyes ]]; then
    echo "**All Phase 0 exit criteria are met.** The go/no-go decision also weighs the timings and the WARN and FAIL rows below."
  else
    echo "**Not all exit criteria are met yet.** Run the missing steps, or look at the FAIL rows below."
  fi
}

fetch_vm_logs() {
  if vm_running "$VMID" && vssh "$IP" true >/dev/null 2>&1; then
    vssh "$IP" 'tar -C /var/log/dhis2-spike -czf - . 2>/dev/null' | tar -C "$VMLOGS" -xzf - 2>/dev/null || true
  fi
}

cmd_report() {
  local out=$SPIKE_HOME/report.md task f counts
  say "Writing the report"
  fetch_vm_logs
  counts=$(awk -F'\t' '{s[$2 SUBSEP $3] = $4} END {for (k in s) c[s[k]]++; printf "%d PASS, %d FAIL, %d WARN, %d INFO, %d SKIP", c["PASS"], c["FAIL"], c["WARN"], c["INFO"], c["SKIP"]}' "$RESULTS")
  {
    echo "# DHIS2 on Proxmox VE: Phase 0 spike report"
    echo
    echo "Generated $(date '+%F %T %Z') on $(hostname) by \`spike/phase0.sh\`. Checks: ${counts}."
    echo
    echo "## Exit criteria (PLAN.md §9, Phase 0)"
    echo
    criteria_rows
    for task in env 0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 teardown; do
      if [[ -n $(results_table "$task") ]]; then
        echo
        echo "## $(task_title "$task")"
        echo
        results_table "$task"
      fi
    done
    echo
    echo "## deploy.sh timings"
    for f in "$SPIKE_HOME"/timings-*.txt; do
      [[ -f $f ]] || continue
      echo
      echo "### $(basename "$f" .txt | sed 's/^timings-//')"
      echo
      echo '```text'
      cat "$f"
      echo '```'
    done
    echo
    echo "## Files"
    echo
    echo "- Results: \`${RESULTS}\`"
    echo "- Host logs: \`${LOGS}\`; VM logs: \`${VMLOGS}\`; facts and listings: \`${STATE}\`"
  } >"$out"
  ok "Report: ${out}"
}

cmd_bundle() {
  local bundle
  cmd_report
  bundle=$SPIKE_HOME/phase0-bundle-$(date +%Y%m%d-%H%M%S).tar.gz
  tar -C "$SPIKE_HOME" --exclude=./secrets --exclude=./cache --exclude='./phase0-bundle-*' -czf "$bundle" .
  ok "Bundle: ${bundle}"
  info "It holds the report, results and logs, but not ${SECRETS}. Glance through it before sharing it."
}

cmd_status() {
  local s id
  say "Phase 0 spike status"
  for s in preflight "${STEPS[@]}"; do
    if is_done "$s"; then
      ok "${s} ($(cat "$STATE/$s.done"))"
    else
      info "  ${s}: not done"
    fi
  done
  for id in "$VMID" "$TEMPLATE_VMID" "$CLONE_VMID" "$CLONE2_VMID" "$PROBE_VMID"; do
    if vm_exists "$id"; then
      info "VM ${id}: $(vm_state "$id")$(if vm_is_template "$id"; then echo ' (template)'; fi)"
    fi
  done
  if [[ -s $RESULTS ]]; then
    info "Latest results: $(awk -F'\t' '{s[$2 SUBSEP $3] = $4} END {for (k in s) c[s[k]]++; printf "%d PASS, %d FAIL, %d WARN", c["PASS"], c["FAIL"], c["WARN"]}' "$RESULTS")"
  fi
}

cmd_ssh() {
  local ip
  case ${1:-main} in
    main) ip=$IP ;;
    clone) ip=$CLONE_IP ;;
    clone2 | template) ip=$CLONE2_IP ;;
    *) ip=$1 ;;
  esac
  ensure_key
  exec ssh -i "$KEY" "${SSH_OPTS[@]/BatchMode=yes/BatchMode=no}" "root@${ip}"
}

cmd_cleanup() {
  local id pkg probe_id=""
  local -a ids=()
  say "Remove the spike VMs"
  # The interactive probe may have used a VMID of your choosing.
  if [[ -f $STATE/probe-result.env ]]; then
    probe_id=$(kv_get VMID "$(cat "$STATE/probe-result.env")")
  fi
  for id in "$CLONE_VMID" "$CLONE2_VMID" "$PROBE_VMID" $probe_id "$TEMPLATE_VMID" "$VMID"; do
    if vm_exists "$id" && vm_is_ours "$id" && [[ " ${ids[*]} " != *" ${id} "* ]]; then
      ids+=("$id")
    fi
  done
  if ((${#ids[@]} == 0)); then
    ok "No spike VMs to remove"
  else
    confirm "Destroy VM(s) ${ids[*]} with their disks and snapshots?" || die "Cancelled; nothing was removed."
    for id in "${ids[@]}"; do
      destroy_vm "$id"
    done
  fi
  for id in "${STEPS[@]}"; do
    rm -f "$STATE/$id.done"
  done
  rm -f "$SECRETS/db-${DB_ROLE}" "$STATE/probe-result.env"
  if [[ $PURGE_CACHE == yes ]]; then
    rm -rf "$CACHE"
    ok "Removed the cloud image cache"
  fi
  if [[ -s $STATE/installed-packages ]]; then
    pkg=$(sort -u "$STATE/installed-packages" | paste -sd ' ' -)
    info "This kit installed on the host: ${pkg}. Remove them with: apt-get remove ${pkg}"
  fi
  info "Kept the results, report and logs in ${SPIKE_HOME}; delete that folder to remove everything."
}

cmd_all() {
  local s rc
  for s in preflight "${STEPS[@]}"; do
    if [[ $s != preflight ]] && is_done "$s" && [[ $FORCE != yes ]]; then
      info "Already done: ${s}"
      continue
    fi
    set +e
    (
      set -e
      "cmd_${s//-/_}"
    )
    rc=$?
    set -e
    if ((rc != 0)); then
      fail "Step ${s} stopped (exit ${rc}). Fix the cause, then run './phase0.sh all' again to carry on."
      cmd_report || true
      return "$rc"
    fi
  done
  cmd_report
}

main() {
  local cmd=${1:-help}
  local -a args=()
  shift || true
  while (($#)); do
    case $1 in
      --yes | -y) ASSUME_YES=yes ;;
      --force) FORCE=yes ;;
      --stop-main) STOP_MAIN=yes ;;
      --keep-tunnel) KEEP_TUNNEL=yes ;;
      --purge-cache) PURGE_CACHE=yes ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  case $cmd in
    help | -h | --help)
      usage
      return 0
      ;;
  esac
  [[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox VE host."
  load_config
  if [[ $cmd == ssh ]]; then
    cmd_ssh "${args[@]}"
  fi
  start_log "$cmd"
  trap on_interrupt INT
  ensure_tool jq jq
  case $cmd in
    preflight) cmd_preflight ;;
    create) cmd_create ;;
    deploy) cmd_deploy ;;
    check) cmd_check ;;
    redeploy) cmd_redeploy ;;
    db-access) cmd_db_access ;;
    seed) cmd_seed ;;
    reset-test) cmd_reset_test ;;
    clone-test) cmd_clone_test "${args[@]}" ;;
    tunnel-test) cmd_tunnel_test ;;
    engine-probe) cmd_engine_probe "${args[@]}" ;;
    add-instance) cmd_add_instance ;;
    all) cmd_all ;;
    report) cmd_report ;;
    bundle) cmd_bundle ;;
    status) cmd_status ;;
    cleanup) cmd_cleanup ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
