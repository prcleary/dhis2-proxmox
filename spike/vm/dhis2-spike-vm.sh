#!/usr/bin/env bash
# DHIS2 on Proxmox VE: Phase 0 spike helper that runs inside the DHIS2 VM.
#
# phase0.sh copies this file to /usr/local/lib/dhis2-spike/ and calls it over
# SSH as root. It is a prototype: the parts Phase 0 proves become dhis2-stack
# in Phases 1 to 4 (PLAN.md §9). It never edits files that dhis2-server-tools
# tracks. It writes the inventory (which upstream ignores), host_vars files,
# and marker-delimited blocks of its own.
set -Eeuo pipefail
export PATH="$PATH:/snap/bin"
export LC_ALL=C.UTF-8

LIB_DIR=/usr/local/lib/dhis2-spike
SELF=$LIB_DIR/dhis2-spike-vm.sh
STATE_DIR=/var/lib/dhis2-spike
LOG_DIR=/var/log/dhis2-spike
WORK_DIR=/var/tmp/dhis2-spike
STACK_STATE=/var/lib/dhis2-stack
SECRETS_DIR=/etc/dhis2-stack/secrets
TOOLKIT_DIR=/opt/dhis2-server-tools
TOOLKIT_URL=https://github.com/dhis2/dhis2-server-tools.git
DEPLOY_DIR=$TOOLKIT_DIR/deploy
INVENTORY=$DEPLOY_DIR/inventory/hosts
HOST_VARS=$DEPLOY_DIR/inventory/host_vars
BRIDGE=lxdbr1
NAT_CHAIN=DHIS2-STACK-PG
NAT_BEGIN='# BEGIN DHIS2-STACK POSTGRES'
NAT_END='# END DHIS2-STACK POSTGRES'
HBA_BEGIN='# BEGIN DHIS2-STACK'
HBA_END='# END DHIS2-STACK'
ADMIN_AUTH=admin:district
SEED_BASE=https://databases.dhis2.org/sierra-leone
CLOUDFLARED_DEB=https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb
QUICK_UNIT=dhis2-spike-quicktunnel
# Top-level folders of DHIS2's file store, used to find the right folder in
# the demo database's .filestore archive, whose layout is not documented.
FILESTORE_DOMAINS="dataValue document messageAttachment userAvatar organisationUnit pushAnalysis icon jobData"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

log() { printf '%(%F %T)T %s\n' -1 "$*"; }

# Results go back to phase0.sh as key=value lines.
kv() { printf '%s=%s\n' "$1" "${2//$'\n'/ }"; }

usage() {
  cat <<'EOF'
Usage: dhis2-spike-vm.sh <command> [arguments]   (as root, inside the DHIS2 VM)

Facts
  facts                                  key=value facts about this VM
  netcheck                               gateway, internet and DNS reachability
  upstream-clean                         changes in the dhis2-server-tools checkout
  inventory-show                         inventory diff against hosts.template, plus host_vars
  dhis-conf <instance>                   server.base.url and server.https from dhis.conf
  startup <instance>                     DHIS2's last start-up time, from Tomcat's log

Toolkit and deploy.sh
  prepare <toolkit-ref> <dhis2-version> <timezone> [proxmox-host-ip]
  mem <memory-mb> <instance>...          memory settings in host_vars (PLAN.md §4.3)
  add-instance <name> <ip> <version>     add an instance to the inventory
  base-url <instance> <url|->            set or clear server_base_url
  deploy-start <job>                     run deploy.sh as a background job
  apt-hold <on|off>                      pause Ubuntu's apt timers around deploy.sh runs

Background jobs (transient systemd units; logs in /var/log/dhis2-spike)
  start <job> <command>...   follow <job>   status <job>   result <job>
  job-kv <job>               recap <job>    timings <job>  log-errors <job>

Database access, demo data and baselines
  dbaccess-on <lan-cidr> <role> <nat|forward> <instance>...
  dbaccess-role <role> <instance>...     re-apply the role's per-database settings
  dbaccess-status <role> <instance>...
  nat-reload-test                        DNAT rule counts before and after "ufw reload"
  seed-fetch <version>                   download a Sierra Leone database and .filestore
  filestore-inspect <file>
  filestore-install <instance> <file>
  filestore-verify <instance>
  restore-start <job> <instance> <file>  run upstream's dhis2-restoredb as a job
  wait-ready <instance> [seconds]
  analytics <instance> [seconds]
  baseline-save <instance>
  baseline-reset <instance> <role>

Clones, templates and tunnels
  reidentify-install                     install and run the dhis2-reidentify boot unit
  seal                                   prepare for conversion to a template, then power off
  tunnel-install
  tunnel-quick-start | tunnel-quick-url | tunnel-quick-stop
  tunnel-named-start (token on stdin) | tunnel-named-wait | tunnel-named-stop
EOF
}

# --- Helpers -------------------------------------------------------------------

wait_cloud_init() {
  command -v cloud-init >/dev/null 2>&1 || return 0
  cloud-init status --wait >/dev/null 2>&1 || true
}

# True while apt or dpkg is working: Ubuntu's daily apt services, or an apt,
# apt-get or dpkg process. The unattended-upgrades service that only waits
# for a shutdown runs all the time under the name "unattended-upgr" (the same
# name as a real upgrade run), so process names alone can't tell them apart.
apt_busy() {
  local states
  states=$(systemctl show -p ActiveState --value apt-daily.service apt-daily-upgrade.service 2>/dev/null || true)
  if grep -qxE 'activating|active|deactivating|reloading' <<<"$states"; then
    return 0
  fi
  pgrep -x 'apt|apt-get|dpkg' >/dev/null
}

wait_apt_idle() {
  local i
  for ((i = 0; i < 180; i++)); do
    if ! apt_busy; then
      return 0
    fi
    if ((i % 12 == 0)); then
      log "Waiting for apt in the VM to finish (Ubuntu's daily apt run or an upgrade), $((i / 12)) min so far"
    fi
    sleep 5
  done
  log "apt is still busy after 15 minutes; continuing anyway"
}

apt_get() { DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 -yq "$@"; }

route_field() {
  ip -4 route get 1.1.1.1 2>/dev/null |
    awk -v k="$1" '{for (i = 1; i < NF; i++) if ($i == k) {print $(i + 1); exit}}'
}

vm_ip() { route_field src; }

vm_iface() { route_field dev; }

# Container addresses come from the inventory, falling back to LXD.
ct_ip() {
  local name=$1 ip=""
  if [[ -f $INVENTORY ]]; then
    ip=$(awk -v h="$name" '$1 == h {for (i = 2; i <= NF; i++) if ($i ~ /^ansible_host=/) {sub(/^ansible_host=/, "", $i); print $i; exit}}' "$INVENTORY")
  fi
  if [[ -z $ip ]]; then
    ip=$(lxc list "^${name}\$" -c 4 -f csv 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1 || true)
  fi
  [[ -n $ip ]] || die "cannot find the address of container ${name}"
  printf '%s\n' "$ip"
}

# psql as the superuser "root" role that upstream creates in the postgres container
pg() {
  local db=$1
  shift
  lxc exec postgres -- psql -X -v ON_ERROR_STOP=1 -qtA -d "$db" "$@"
}

fetch() {
  local url=$1 dest=$2
  [[ -s $dest ]] && return 0
  curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 20 -o "$dest.part" "$url"
  mv -f "$dest.part" "$dest"
}

# Replaces, or with empty text removes, a marker-delimited block in a file,
# at its top or bottom. Runs on the VM, or in a container through lxc exec.
PY_BLOCK='
import os
path = os.environ["BLOCK_FILE"]
begin = os.environ["BLOCK_BEGIN"]
end = os.environ["BLOCK_END"]
text = os.environ.get("BLOCK_TEXT", "")
where = os.environ.get("BLOCK_WHERE", "bottom")
with open(path) as f:
    lines = f.read().splitlines()
out, skip = [], False
for line in lines:
    if line.startswith(begin):
        skip = True
        continue
    if skip:
        if line.startswith(end):
            skip = False
        continue
    out.append(line)
new = text.splitlines() if text else []
out = new + out if where == "top" else out + new
with open(path, "w") as f:
    f.write("\n".join(out) + "\n")
'

edit_block() {
  BLOCK_FILE=$1 BLOCK_BEGIN=$2 BLOCK_END=$3 BLOCK_WHERE=$4 BLOCK_TEXT=$5 python3 -c "$PY_BLOCK"
}

edit_block_ct() {
  local ct=$1
  shift
  lxc exec "$ct" --env "BLOCK_FILE=$1" --env "BLOCK_BEGIN=$2" --env "BLOCK_END=$3" \
    --env "BLOCK_WHERE=$4" --env "BLOCK_TEXT=$5" -- python3 -c "$PY_BLOCK"
}

# ufw cannot delete by comment, so delete matching numbered rules one by one.
ufw_delete_by_comment() {
  local comment=$1 n
  while true; do
    n=$(ufw status numbered | grep -F "# ${comment}" | head -n 1 | sed -E 's/^\[ *([0-9]+)\].*/\1/' || true)
    [[ -n $n ]] || break
    ufw --force delete "$n" >/dev/null
  done
}

forward_summary() {
  lxc network forward list "$BRIDGE" -f json 2>/dev/null | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin) or []
except Exception:
    data = []
out = []
for f in data:
    ports = ",".join("%s/%s->%s:%s" % (p.get("protocol"), p.get("listen_port"), p.get("target_address"), p.get("target_port") or p.get("listen_port")) for p in f.get("ports") or [])
    out.append("%s[%s]" % (f.get("listen_address"), ports))
print(" ".join(out) or "none")
' || echo none
}

check_job_name() {
  [[ $1 =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid job name: $1"
}

# --- Facts -----------------------------------------------------------------------

cmd_facts() {
  kv hostname "$(hostname)"
  kv product_uuid "$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || echo unknown)"
  kv machine_id "$(cat /etc/machine-id 2>/dev/null || echo none)"
  kv hostkey_fp "$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | awk '{print $2}' || true)"
  kv ip "$(vm_ip)"
  kv iface "$(vm_iface)"
  kv os "$(
    # shellcheck disable=SC1091
    . /etc/os-release && echo "$PRETTY_NAME"
  )"
  kv kernel "$(uname -r)"
  kv cpus "$(nproc)"
  kv mem_total_mb "$(free -m | awk '/^Mem:/ {print $2}')"
  kv mem_used_mb "$(free -m | awk '/^Mem:/ {print $3}')"
  kv mem_available_mb "$(free -m | awk '/^Mem:/ {print $7}')"
  kv disk_root "$(df -h --output=used,size / | tail -n 1 | xargs)"
  kv uptime_seconds "$(cut -d. -f1 /proc/uptime)"
  if command -v lxc >/dev/null 2>&1 && lxc info >/dev/null 2>&1; then
    kv containers "$(lxc list -c ns -f csv 2>/dev/null | paste -sd ' ' - || true)"
    kv forwards "$(forward_summary)"
  fi
  if [[ -d $TOOLKIT_DIR/.git ]]; then
    kv toolkit "$(git -C "$TOOLKIT_DIR" describe --tags --always 2>/dev/null || true)"
    kv toolkit_commit "$(git -C "$TOOLKIT_DIR" rev-parse HEAD)"
  fi
  if [[ -f $STACK_STATE/reidentify.json ]]; then
    kv reidentify "$(tr -d '\n' <"$STACK_STATE/reidentify.json" | tr -s ' ')"
  fi
}

cmd_upstream_clean() {
  local st
  st=$(git -C "$TOOLKIT_DIR" status --porcelain --untracked-files=all)
  if [[ -z $st ]]; then
    kv modified 0
    kv modified_files ""
    kv untracked ""
    return 0
  fi
  kv modified "$(grep -vc '^??' <<<"$st" || true)"
  kv modified_files "$(grep -v '^??' <<<"$st" | cut -c4- | paste -sd ' ' - || true)"
  kv untracked "$(grep '^??' <<<"$st" | cut -c4- | paste -sd ' ' - || true)"
}

cmd_inventory_show() {
  local f
  echo "--- diff hosts.template -> hosts"
  diff -u "$DEPLOY_DIR/inventory/hosts.template" "$INVENTORY" || true
  for f in "$HOST_VARS"/*/*.yml; do
    [[ -f $f ]] || continue
    echo "--- ${f#"$DEPLOY_DIR"/}"
    cat "$f"
  done
}

cmd_dhis_conf() {
  local inst=$1
  kv base_url "$(lxc exec "$inst" -- sed -n 's/^server\.base\.url *= *//p' /opt/dhis2/dhis.conf | head -n 1 || true)"
  kv https "$(lxc exec "$inst" -- sed -n 's/^server\.https *= *//p' /opt/dhis2/dhis.conf | head -n 1 || true)"
}

# How long Tomcat took to start DHIS2 the last time, from Tomcat's own log
cmd_startup() {
  local inst=$1 line ms
  line=$(lxc exec "$inst" -- sh -c 'grep -h "Server startup in" /var/log/tomcat*/catalina.*.log 2>/dev/null | tail -n 1' || true)
  if [[ -z $line ]]; then
    line=$(lxc exec "$inst" -- sh -c 'journalctl -u "tomcat*" -o cat --no-pager 2>/dev/null | grep "Server startup in" | tail -n 1' || true)
  fi
  ms=$(grep -oE 'Server startup in \[?[0-9][0-9,]*\]? ?(ms|milliseconds)' <<<"$line" | grep -oE '[0-9][0-9,]*' | head -n 1 | tr -d ',' || true)
  kv startup_ms "${ms:-unknown}"
}

# dns_query <server>: does the server answer an A query for a well-known name?
dns_query() {
  python3 - "$1" 2>/dev/null <<'PY'
import socket, struct, sys
name = b"".join(bytes([len(p)]) + p.encode() for p in "archive.ubuntu.com".split("."))
query = struct.pack(">6H", 0x2B2B, 0x0100, 1, 0, 0, 0) + name + b"\0" + struct.pack(">2H", 1, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3)
try:
    s.sendto(query, (sys.argv[1], 53))
    reply = s.recv(512)
except OSError:
    sys.exit(1)
flags, answers = struct.unpack(">H", reply[2:4])[0], struct.unpack(">H", reply[6:8])[0]
sys.exit(0 if len(reply) > 12 and flags & 0xF == 0 and answers > 0 else 1)
PY
}

# Can this VM reach its gateway, the internet and its DNS servers? Runs before
# anything needs the network, so a wrong gateway or DNS server is named.
cmd_netcheck() {
  local gw dns ns
  wait_cloud_init
  gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}' || true)
  kv gateway "${gw:-none}"
  if [[ -n $gw ]] && ping -c 2 -W 2 "$gw" >/dev/null 2>&1; then
    kv gateway_ping yes
  else
    kv gateway_ping no
  fi
  if ping -c 2 -W 2 1.1.1.1 >/dev/null 2>&1; then
    kv internet_ping yes
  else
    kv internet_ping no
  fi
  if timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null; then
    kv internet_tcp yes
  else
    kv internet_tcp no
  fi
  dns=$(resolvectl dns 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u | paste -sd ' ' - || true)
  if [[ -z $dns ]]; then
    dns=$(awk '$1 == "nameserver" {print $2}' /run/systemd/resolve/resolv.conf 2>/dev/null | paste -sd ' ' - || true)
  fi
  kv dns_servers "${dns:-none}"
  for ns in $dns; do
    if dns_query "$ns"; then
      kv "dns_${ns//./_}" yes
    else
      kv "dns_${ns//./_}" no
    fi
  done
  if getent ahostsv4 archive.ubuntu.com >/dev/null 2>&1; then
    kv resolve yes
  else
    kv resolve no
  fi
}

# --- Toolkit and inventory ----------------------------------------------------------

render_inventory() {
  local ref=$1 version=$2 tz=$3 tpl=$DEPLOY_DIR/inventory/hosts.template tmp
  [[ -f $tpl ]] || die "missing ${tpl}"
  tmp=$(mktemp)
  {
    echo "# Written by the dhis2-proxmox Phase 0 spike from hosts.template (${ref})."
    cat "$tpl"
  } >"$tmp"
  grep -qE '^timezone=' "$tmp" || die "hosts.template has no timezone= line"
  grep -qE '^dhis[[:space:]].*dhis2_version=' "$tmp" || die "hosts.template has no 'dhis' instance line"
  sed -i -E "s|^timezone=.*|timezone=${tz}|" "$tmp"
  sed -i -E "s|^(dhis[[:space:]].*dhis2_version=)[^[:space:]]+|\\1${version}|" "$tmp"
  install -m 600 -o root -g root "$tmp" "$INVENTORY"
  rm -f "$tmp"
  log "Inventory written from hosts.template: dhis2_version=${version}, timezone=${tz}"
}

cmd_prepare() {
  local ref=$1 version=$2 tz=$3 admin_ip=${4:-}
  wait_cloud_init
  wait_apt_idle
  log "Rate-limiting SSH and enabling ufw (deploy.sh refuses to run without it)"
  ufw limit 22/tcp >/dev/null
  # ufw's limit rule refuses a sixth new connection from one address within
  # 30 seconds. The Proxmox host makes many short ones, so its address skips
  # the limit; the rule goes first because ufw stops at the first match.
  if [[ $admin_ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    ufw insert 1 allow proto tcp from "$admin_ip" to any port 22 comment 'dhis2-stack: Proxmox host' >/dev/null ||
      log "Could not add the ufw rule for ${admin_ip}; bursts of SSH connections may be refused"
  fi
  if grep -q 'Status: inactive' <<<"$(ufw status)"; then
    ufw --force enable >/dev/null
  fi
  log "Installing git and jq"
  apt_get update >/dev/null
  apt_get install git jq >/dev/null
  if [[ ! -d $TOOLKIT_DIR/.git ]]; then
    log "Cloning dhis2-server-tools"
    git clone --quiet "$TOOLKIT_URL" "$TOOLKIT_DIR"
  fi
  git -C "$TOOLKIT_DIR" fetch --quiet --tags origin
  git -C "$TOOLKIT_DIR" -c advice.detachedHead=false checkout --quiet "$ref"
  if [[ -f $INVENTORY ]]; then
    log "The inventory already exists; leaving it as it is"
  else
    render_inventory "$ref" "$version" "$tz"
  fi
  kv toolkit_ref "$ref"
  kv toolkit_commit "$(git -C "$TOOLKIT_DIR" rev-parse HEAD)"
  kv ufw "$(ufw status | head -n 1 || true)"
  kv ssh_exempt "$(ufw status | grep -c 'dhis2-stack: Proxmox host' || true)"
}

mem_fmt() {
  local mb=$1
  if ((mb % 1024 == 0)); then
    echo "$((mb / 1024))GB"
  else
    echo "${mb}MB"
  fi
}

write_host_vars() {
  local host=$1 file=$2
  shift 2
  install -d -m 700 "$HOST_VARS/$host"
  {
    echo "# Managed by the dhis2-proxmox spike."
    printf '%s\n' "$@"
  } >"$HOST_VARS/$host/$file"
  chmod 600 "$HOST_VARS/$host/$file"
}

# PLAN.md §4.3: M = VM RAM, N = instances, A = M - 2 GB.
cmd_mem() {
  local m=$1 n a heap_mb heap_g sb ecs mwm maxc inst note
  shift
  n=$#
  ((n > 0)) || die "mem: name at least one instance"
  a=$((m - 2048))
  # 80% of (45% of A / N) = 36% of A / N
  heap_mb=$((a * 36 / (100 * n)))
  heap_g=$((heap_mb / 1024))
  if ((heap_g < 2)); then
    heap_g=2
  fi
  sb=$(mem_fmt $((a * 20 / 100)))
  ecs=$(mem_fmt $((a * 45 / 100)))
  mwm=$((m * 5 / 100))
  if ((mwm > 2048)); then
    mwm=2048
  fi
  mwm=$(mem_fmt "$mwm")
  maxc=$((80 * n + 40))
  if ((maxc < 200)); then
    maxc=200
  fi
  note="# Sized for ${n} instance(s) in ${m} MiB of RAM (PLAN.md section 4.3)"
  for inst in "$@"; do
    write_host_vars "$inst" 10-dhis2-stack.yml "$note" "heap_memory_size: \"${heap_g}G\""
  done
  write_host_vars postgres 10-dhis2-stack.yml "$note" \
    "pg_shared_buffers: \"${sb}\"" "pg_effective_cache_size: \"${ecs}\"" \
    "pg_maintenance_work_mem: \"${mwm}\"" "pg_work_mem: \"16MB\"" "pg_max_connections: \"${maxc}\""
  kv heap "${heap_g}G"
  kv shared_buffers "$sb"
  kv effective_cache_size "$ecs"
  kv maintenance_work_mem "$mwm"
  kv work_mem 16MB
  kv max_connections "$maxc"
}

cmd_add_instance() {
  local name=$1 ip=$2 version=$3
  if grep -qE "^${name}[[:space:]]" "$INVENTORY"; then
    log "${name} is already in the inventory"
    return 0
  fi
  python3 - "$INVENTORY" "$name" "$ip" "$version" <<'PY'
import sys
path, name, ip, version = sys.argv[1:]
with open(path) as f:
    lines = f.read().splitlines()
section, last = None, None
for i, line in enumerate(lines):
    s = line.strip()
    if s.startswith("["):
        section = s
    elif section == "[instances]" and s and not s.startswith("#"):
        last = i
if last is None:
    sys.exit("no host line in [instances]")
lines.insert(last + 1, "%s  ansible_host=%s  database_host=postgres  dhis2_version=%s" % (name, ip, version))
with open(path, "w") as f:
    f.write("\n".join(lines) + "\n")
PY
  log "Added ${name} (${ip}, DHIS2 ${version}) to [instances]"
}

cmd_base_url() {
  local inst=$1 url=$2
  if [[ $url == - ]]; then
    rm -f "$HOST_VARS/$inst/20-dhis2-stack-url.yml"
    log "Cleared server_base_url for ${inst}"
  else
    write_host_vars "$inst" 20-dhis2-stack-url.yml \
      "# Public URL while published through a tunnel (PLAN.md section 6)" "server_base_url: \"${url}\""
    log "Set server_base_url=${url} for ${inst}"
  fi
}

# --- Background jobs -------------------------------------------------------------------
# Long steps run as transient systemd units, so they survive a dropped SSH
# session. Each line of output is timestamped for the timing summary.

cmd_start() {
  local job=$1
  shift
  check_job_name "$job"
  (($#)) || die "start: no command given"
  install -d -m 755 "$STATE_DIR" "$LOG_DIR"
  if systemctl is-active --quiet "dhis2-spike-${job}.service"; then
    log "Job ${job} is already running"
    return 0
  fi
  rm -f "$STATE_DIR/$job.start" "$STATE_DIR/$job.end" "$STATE_DIR/$job.rc"
  if [[ -s $LOG_DIR/$job.log ]]; then
    mv -f "$LOG_DIR/$job.log" "$LOG_DIR/$job.log.$(date +%Y%m%d-%H%M%S)"
  fi
  : >"$LOG_DIR/$job.log"
  systemctl reset-failed "dhis2-spike-${job}.service" >/dev/null 2>&1 || true
  systemd-run --quiet --collect --unit="dhis2-spike-${job}" \
    --description="DHIS2 spike job: ${job}" \
    --property=Type=exec --property=WorkingDirectory=/root \
    --setenv=USER=root --setenv=HOME=/root --setenv=LC_ALL=C.UTF-8 \
    --setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin \
    --setenv=DEBIAN_FRONTEND=noninteractive --setenv=NEEDRESTART_MODE=a \
    "$SELF" _run "$job" "$@"
  log "Started job ${job}"
}

cmd__run() {
  local job=$1 rc=0
  shift
  printf '%(%s)T\n' -1 >"$STATE_DIR/$job.start"
  {
    log "BEGIN ${job}: $*"
    set +e
    "$@" </dev/null 2>&1 | while IFS= read -r line || [[ -n $line ]]; do
      printf '%(%F %T)T %s\n' -1 "$line"
    done
    rc=${PIPESTATUS[0]}
    set -e
    log "END ${job}: exit ${rc}"
  } >>"$LOG_DIR/$job.log" 2>&1
  printf '%(%s)T\n' -1 >"$STATE_DIR/$job.end"
  printf '%s\n' "$rc" >"$STATE_DIR/$job.rc"
  return "$rc"
}

cmd_follow() {
  local job=$1 tail_pid rc
  check_job_name "$job"
  [[ -f $LOG_DIR/$job.log ]] || die "no such job: ${job}"
  if [[ -f $STATE_DIR/$job.rc ]]; then
    tail -n 40 "$LOG_DIR/$job.log"
    rc=$(<"$STATE_DIR/$job.rc")
    return "$rc"
  fi
  tail -n +1 -F "$LOG_DIR/$job.log" 2>/dev/null &
  tail_pid=$!
  while [[ ! -f $STATE_DIR/$job.rc ]]; do
    if ! systemctl is-active --quiet "dhis2-spike-${job}.service"; then
      sleep 2
      if [[ ! -f $STATE_DIR/$job.rc ]]; then
        kill "$tail_pid" 2>/dev/null || true
        echo "Job ${job} stopped without a result (was the VM restarted?)" >&2
        return 99
      fi
    fi
    sleep 3
  done
  sleep 2
  kill "$tail_pid" 2>/dev/null || true
  wait "$tail_pid" 2>/dev/null || true
  rc=$(<"$STATE_DIR/$job.rc")
  return "$rc"
}

cmd_status() {
  local job=$1
  check_job_name "$job"
  if [[ -f $STATE_DIR/$job.rc ]]; then
    echo "done:$(<"$STATE_DIR/$job.rc")"
  elif systemctl is-active --quiet "dhis2-spike-${job}.service"; then
    echo running
  elif [[ -f $STATE_DIR/$job.start ]]; then
    echo interrupted
  else
    echo missing
  fi
}

cmd_result() {
  local job=$1 rc start end
  check_job_name "$job"
  rc=$(cat "$STATE_DIR/$job.rc" 2>/dev/null || echo none)
  start=$(cat "$STATE_DIR/$job.start" 2>/dev/null || echo 0)
  end=$(cat "$STATE_DIR/$job.end" 2>/dev/null || echo 0)
  kv rc "$rc"
  kv start "$start"
  kv end "$end"
  if [[ $start != 0 && $end != 0 ]]; then
    kv seconds "$((end - start))"
  fi
}

# key=value lines a job printed, without their timestamps
cmd_job_kv() {
  local job=$1
  check_job_name "$job"
  sed -nE 's/^[0-9-]{10} [0-9:]{8} ([a-z0-9_]+=)/\1/p' "$LOG_DIR/$job.log"
}

cmd_log_errors() {
  local job=$1
  check_job_name "$job"
  kv error_lines "$(grep -c 'ERROR:' "$LOG_DIR/$job.log" || true)"
  kv first_errors "$(grep 'ERROR:' "$LOG_DIR/$job.log" | head -n 3 | cut -c21-200 | paste -sd '~' - | sed 's/~/ \/ /g' || true)"
}

cmd_recap() {
  local job=$1
  check_job_name "$job"
  awk '
    /PLAY RECAP/ { inrecap = 1; next }
    inrecap && / : ok=/ {
      line = $0
      sub(/^[0-9-]+ [0-9:]+ /, "", line)
      split(line, parts, " : ")
      host = parts[1]; gsub(/ /, "", host)
      changed = failed = unreach = 0
      n = split(parts[2], f, /[ \t]+/)
      for (i = 1; i <= n; i++) {
        split(f[i], pair, "=")
        if (pair[1] == "changed") changed = pair[2]
        else if (pair[1] == "failed") failed = pair[2]
        else if (pair[1] == "unreachable") unreach = pair[2]
      }
      hosts++; tc += changed; tf += failed; tu += unreach
      detail = detail (detail ? "," : "") host ":" changed
    }
    END {
      printf "recap_hosts=%d\nrecap_changed=%d\nrecap_failed=%d\nrecap_unreachable=%d\nrecap_changed_by_host=%s\n", hosts, tc, tf, tu, detail
    }' "$LOG_DIR/$job.log"
}

cmd_timings() {
  local job=$1
  check_job_name "$job"
  python3 - "$LOG_DIR/$job.log" <<'PY'
import re
import sys
from datetime import datetime

line_re = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (.*)$")
play_re = re.compile(r"^PLAY \[(.*)\] \*+")
task_re = re.compile(r"^(?:TASK|RUNNING HANDLER) \[(.*)\] \*+")
events, first, last = [], None, None
with open(sys.argv[1], errors="replace") as f:
    for raw in f:
        m = line_re.match(raw.rstrip("\n"))
        if not m:
            continue
        ts = datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S")
        first = first or ts
        last = ts
        text = m.group(2)
        pm = play_re.match(text)
        if pm:
            events.append((ts, "play", pm.group(1)))
            continue
        tm = task_re.match(text)
        if tm:
            events.append((ts, "task", tm.group(1)))
if not first:
    print("no timestamped lines")
    sys.exit(0)
events.append((last, "end", ""))
plays, roles, order, current = {}, {}, [], None
for (ts, kind, name), (nts, _, _) in zip(events, events[1:]):
    span = (nts - ts).total_seconds()
    if kind == "play":
        current = name
        if name not in plays:
            order.append(name)
            plays[name] = 0
    if current is not None:
        plays[current] += span
    if kind == "task":
        role = name.split(" : ", 1)[0] if " : " in name else "(tasks outside roles)"
        roles[role] = roles.get(role, 0) + span


def fmt(s):
    s = int(s)
    if s >= 3600:
        return "%dh%02dm%02ds" % (s // 3600, s % 3600 // 60, s % 60)
    return "%dm%02ds" % (s // 60, s % 60)


print("total %s" % fmt((last - first).total_seconds()))
print("\nby play:")
for name in order:
    print("  %10s  %s" % (fmt(plays[name]), name))
print("\nslowest roles:")
for role, secs in sorted(roles.items(), key=lambda kv: -kv[1])[:15]:
    print("  %10s  %s" % (fmt(secs), role))
PY
}

cmd_deploy_start() {
  local job=$1
  [[ -f $DEPLOY_DIR/deploy.sh && -f $INVENTORY ]] || die "the toolkit is not prepared yet"
  cmd_start "$job" /bin/bash -c "cd '$DEPLOY_DIR' && exec /bin/bash ./deploy.sh"
}

# Ubuntu's apt timers can hold the dpkg lock for minutes on a fresh VM, longer
# than Ansible's apt tasks wait. Pause them while deploy.sh runs.
cmd_apt_hold() {
  case ${1:-on} in
    on)
      systemctl stop apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
      wait_apt_idle
      ;;
    off)
      systemctl start apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
      ;;
    *) die "apt-hold: on or off" ;;
  esac
}

# --- Database access (PLAN.md §5.4) ------------------------------------------------------
# A LAN-only role with the instance owner's rights: a member of the owner role,
# whose sessions in that database SET ROLE to it, so new objects belong to the
# owner. Two ways to reach PostgreSQL are compared:
#   nat     - upstream's how-to: a DNAT rule in /etc/ufw/before.rules (own marker)
#   forward - an extra port on upstream's LXD network forward, limited by ufw route rules

role_sql() {
  local role=$1 pw=$2 inst
  shift 2
  printf "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '%s') THEN CREATE ROLE \"%s\" LOGIN; END IF; END \$\$;\n" "$role" "$role"
  if [[ -n $pw ]]; then
    printf "ALTER ROLE \"%s\" WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT PASSWORD '%s';\n" "$role" "$pw"
  fi
  for inst in "$@"; do
    printf 'GRANT "%s" TO "%s";\n' "$inst" "$role"
    printf "ALTER ROLE \"%s\" IN DATABASE \"%s\" SET role = '%s';\n" "$role" "$inst" "$inst"
  done
}

nat_counts() {
  kv nat_jumps "$(iptables -t nat -S PREROUTING 2>/dev/null | grep -c -- "-j ${NAT_CHAIN}" || true)"
  kv nat_rules "$(iptables -t nat -S "$NAT_CHAIN" 2>/dev/null | grep -c -- '-j DNAT' || true)"
}

set_nat() {
  local lan=$1 iface=$2 pg_ip=$3 block
  block=$(printf '%s\n' \
    "${NAT_BEGIN} (dhis2-proxmox: LAN access to PostgreSQL. Upstream only removes its own \"NAT configuration\" block.)" \
    '*nat' \
    ':PREROUTING ACCEPT [0:0]' \
    ":${NAT_CHAIN} - [0:0]" \
    "-A PREROUTING -j ${NAT_CHAIN}" \
    "-A ${NAT_CHAIN} -i ${iface} -s ${lan} -p tcp --dport 5432 -m addrtype --dst-type LOCAL -j DNAT --to-destination ${pg_ip}:5432" \
    'COMMIT' \
    "$NAT_END")
  edit_block /etc/ufw/before.rules "$NAT_BEGIN" "$NAT_END" top "$block"
  ufw_delete_by_comment 'dhis2-stack: LAN to PostgreSQL'
  ufw route allow in on "$iface" out on "$BRIDGE" proto tcp from "$lan" to "$pg_ip" port 5432 \
    comment 'dhis2-stack: LAN to PostgreSQL' >/dev/null
  # Start from a single jump and an empty chain; nat-reload-test then shows
  # whether later reloads add duplicates.
  while iptables -t nat -D PREROUTING -j "$NAT_CHAIN" 2>/dev/null; do :; done
  iptables -t nat -F "$NAT_CHAIN" 2>/dev/null || true
  ufw reload >/dev/null
}

unset_nat() {
  if grep -qF "$NAT_BEGIN" /etc/ufw/before.rules; then
    edit_block /etc/ufw/before.rules "$NAT_BEGIN" "$NAT_END" top ""
  fi
  ufw_delete_by_comment 'dhis2-stack: LAN to PostgreSQL'
  ufw reload >/dev/null
  # ufw does not flush built-in chains, so remove what it left in the running rules.
  while iptables -t nat -D PREROUTING -j "$NAT_CHAIN" 2>/dev/null; do :; done
  iptables -t nat -F "$NAT_CHAIN" 2>/dev/null || true
  iptables -t nat -X "$NAT_CHAIN" 2>/dev/null || true
}

set_forward_port() {
  local lan=$1 iface=$2 ip=$3 pg_ip=$4
  lxc network forward port add "$BRIDGE" "$ip" tcp 5432 "$pg_ip" 5432 >/dev/null 2>&1 || true
  ufw_delete_by_comment 'dhis2-stack: forward LAN to PostgreSQL'
  ufw_delete_by_comment 'dhis2-stack: forward others to PostgreSQL'
  ufw route allow in on "$iface" proto tcp from "$lan" to "$pg_ip" port 5432 \
    comment 'dhis2-stack: forward LAN to PostgreSQL' >/dev/null
  ufw route deny in on "$iface" proto tcp to "$pg_ip" port 5432 \
    comment 'dhis2-stack: forward others to PostgreSQL' >/dev/null
}

unset_forward_port() {
  local ip=$1
  lxc network forward port remove "$BRIDGE" "$ip" tcp 5432 >/dev/null 2>&1 || true
  ufw_delete_by_comment 'dhis2-stack: forward LAN to PostgreSQL'
  ufw_delete_by_comment 'dhis2-stack: forward others to PostgreSQL'
}

cmd_dbaccess_on() {
  local lan=$1 role=$2 method=$3 pg_ip iface ip pw hba inst
  local -a lines=()
  shift 3
  (($#)) || die "dbaccess-on: name at least one instance"
  pg_ip=$(ct_ip postgres)
  iface=$(vm_iface)
  ip=$(vm_ip)
  install -d -m 700 "$SECRETS_DIR"
  if [[ ! -s $SECRETS_DIR/db-$role ]]; then
    (
      umask 077
      openssl rand -hex 16 >"$SECRETS_DIR/db-$role"
    )
  fi
  pw=$(<"$SECRETS_DIR/db-$role")
  role_sql "$role" "$pw" "$@" | pg postgres >/dev/null
  for inst in "$@"; do
    lines+=("hostssl  ${inst}  ${role}  ${lan}  scram-sha-256")
  done
  hba=$(pg postgres -c 'SHOW hba_file')
  edit_block_ct postgres "$hba" "$HBA_BEGIN" "$HBA_END" bottom \
    "$(printf '%s\n' "${HBA_BEGIN} (dhis2-proxmox: LAN access for role ${role})" "${lines[@]}" "$HBA_END")"
  pg postgres -c 'SELECT pg_reload_conf()' >/dev/null
  lxc exec postgres -- ufw allow proto tcp from "$lan" to any port 5432 comment 'dhis2-stack: LAN access' >/dev/null
  case $method in
    nat)
      unset_forward_port "$ip"
      set_nat "$lan" "$iface" "$pg_ip"
      ;;
    forward)
      unset_nat
      set_forward_port "$lan" "$iface" "$ip" "$pg_ip"
      ;;
    *) die "unknown method: ${method} (nat or forward)" ;;
  esac
  kv method "$method"
  kv pg_ip "$pg_ip"
  kv iface "$iface"
  kv lan "$lan"
  kv hba_file "$hba"
}

cmd_dbaccess_role() {
  local role=$1
  shift
  role_sql "$role" "" "$@" | pg postgres >/dev/null
  kv reapplied "$*"
}

cmd_dbaccess_status() {
  local role=$1 inst hba hba_text ct_rules
  shift
  kv role_exists "$(pg postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = '${role}'")"
  for inst in "$@"; do
    kv "member_of_${inst}" "$(pg postgres -c "SELECT pg_has_role('${role}', '${inst}', 'MEMBER')" 2>/dev/null || echo error)"
    kv "db_setting_${inst}" "$(pg postgres -c "SELECT coalesce(array_to_string(s.setconfig, ','), 'none') FROM pg_roles r LEFT JOIN pg_database d ON d.datname = '${inst}' LEFT JOIN pg_db_role_setting s ON s.setrole = r.oid AND s.setdatabase = d.oid WHERE r.rolname = '${role}'" 2>/dev/null || echo error)"
  done
  hba=$(pg postgres -c 'SHOW hba_file')
  hba_text=$(lxc exec postgres -- cat "$hba")
  kv hba_lines "$(grep -cE "^hostssl[[:space:]]+[^[:space:]]+[[:space:]]+${role}[[:space:]]" <<<"$hba_text" || true)"
  kv ssl "$(pg postgres -c 'SHOW ssl')"
  ct_rules=$(lxc exec postgres -- ufw status 2>/dev/null || true)
  kv ct_ufw_rules "$(grep -c 'dhis2-stack: LAN access' <<<"$ct_rules" || true)"
  kv forward_policy "$(sed -n 's/^DEFAULT_FORWARD_POLICY=//p' /etc/default/ufw | tr -d '"')"
  nat_counts
  kv forwards "$(forward_summary)"
}

cmd_nat_reload_test() {
  local before
  before=$(nat_counts | paste -sd ' ' -)
  ufw reload >/dev/null
  kv before_reload "$before"
  nat_counts
}

# --- Demo data (PLAN.md §5.3) -----------------------------------------------------------

cmd_seed_fetch() {
  local want=$1 major v used="" dir=$WORK_DIR/seed sql fs t0
  install -d "$dir"
  major=$(cut -d. -f1-2 <<<"$want")
  for v in "$want" "$major"; do
    if curl -fsIL --max-time 30 "$SEED_BASE/$v/dhis2-db-sierra-leone.sql.gz" >/dev/null 2>&1; then
      used=$v
      break
    fi
  done
  [[ -n $used ]] || die "no Sierra Leone database is published for ${want} or ${major}"
  t0=$SECONDS
  sql=$dir/sierra-leone-$used.sql.gz
  fetch "$SEED_BASE/$used/dhis2-db-sierra-leone.sql.gz" "$sql"
  gzip -t "$sql" || die "the downloaded database is corrupt: ${sql}"
  kv seed_version "$used"
  kv sql "$sql"
  kv sql_bytes "$(stat -c%s "$sql")"
  fs=$dir/sierra-leone-$used.filestore
  if curl -fsIL --max-time 30 "$SEED_BASE/$used/dhis2-db-sierra-leone.filestore" >/dev/null 2>&1; then
    fetch "$SEED_BASE/$used/dhis2-db-sierra-leone.filestore" "$fs"
    kv filestore "$fs"
    kv filestore_bytes "$(stat -c%s "$fs")"
  else
    kv filestore none
  fi
  kv download_seconds "$((SECONDS - t0))"
}

cmd_filestore_inspect() {
  local f=$1 size listing=$WORK_DIR/filestore-listing.txt
  [[ -f $f ]] || die "no such file: ${f}"
  install -d "$WORK_DIR"
  size=$(stat -c%s "$f")
  kv filestore_bytes "$size"
  kv filestore_magic "$(file -b "$f" 2>/dev/null || echo unknown)"
  if tar -tzf "$f" >"$listing" 2>/dev/null; then
    kv filestore_format tar.gz
  elif unzip -Z1 "$f" >"$listing" 2>/dev/null; then
    kv filestore_format zip
  elif tar -tf "$f" >"$listing" 2>/dev/null; then
    kv filestore_format tar
  else
    : >"$listing"
    kv filestore_format unknown
    if ((size < 4096)); then
      kv filestore_text "$(head -c 600 "$f" | tr -c '[:print:]' ' ')"
    fi
    return 0
  fi
  kv filestore_entries "$(grep -vc '/$' "$listing" || true)"
  kv filestore_top "$(awk -F/ '{print ($2 == "" ? $1 : $1 "/" $2)}' "$listing" | sort -u | head -n 25 | paste -sd ' ' - || true)"
  kv filestore_listing "$listing"
}

# The shallowest folder that holds any of DHIS2's file store folders
find_filestore_root() {
  local stage=$1 d dom depth best="" best_depth=999 top
  while IFS= read -r d; do
    # shellcheck disable=SC2086 # word splitting of the domain list is intended
    for dom in $FILESTORE_DOMAINS; do
      if [[ -d $d/$dom ]]; then
        depth=$(awk -F/ '{print NF}' <<<"${d#"$stage"}")
        if ((depth < best_depth)); then
          best=$d
          best_depth=$depth
        fi
        break
      fi
    done
  done < <(find "$stage" -type d)
  if [[ -z $best ]]; then
    top=$(find "$stage" -mindepth 1 -maxdepth 1)
    if [[ -n $top && $(wc -l <<<"$top") -eq 1 && -d $top ]]; then
      best=$top
    else
      best=$stage
    fi
  fi
  printf '%s\n' "$best"
}

cmd_filestore_install() {
  local inst=$1 f=$2 stage=$WORK_DIR/filestore-stage root
  [[ -f $f ]] || die "no such file: ${f}"
  rm -rf "$stage"
  install -d "$stage"
  if tar -tzf "$f" >/dev/null 2>&1; then
    tar -xzf "$f" -C "$stage" --no-same-owner
  elif unzip -Z1 "$f" >/dev/null 2>&1; then
    unzip -q "$f" -d "$stage"
  elif tar -tf "$f" >/dev/null 2>&1; then
    tar -xf "$f" -C "$stage" --no-same-owner
  else
    die "unrecognised .filestore format"
  fi
  root=$(find_filestore_root "$stage")
  lxc exec "$inst" -- install -d -o tomcat -g tomcat -m 750 /opt/dhis2/files
  tar -C "$root" -cf - . | lxc exec "$inst" -- tar -C /opt/dhis2/files -xf - --no-same-owner
  lxc exec "$inst" -- chown -R tomcat:tomcat /opt/dhis2/files
  kv filestore_root "/${root#"$stage"}"
  kv filestore_files "$(find "$root" -type f | wc -l)"
  kv filestore_folders "$(find "$root" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | paste -sd ' ' - || true)"
  rm -rf "$stage"
}

# How many stored file resources in the database have a file in the file store
cmd_filestore_verify() {
  local inst=$1 keys total present
  keys=$(pg "$inst" -c "SELECT storagekey FROM fileresource WHERE storagestatus = 'STORED' AND storagekey IS NOT NULL" 2>/dev/null || true)
  total=$(grep -c . <<<"$keys" || true)
  present=$(lxc exec "$inst" -- bash -c 'n=0; while IFS= read -r k; do [ -n "$k" ] && [ -e "/opt/dhis2/files/$k" ] && n=$((n + 1)); done; echo "$n"' <<<"$keys")
  kv fileresources_stored "$total"
  kv fileresources_present "$present"
}

cmd_restore_start() {
  local job=$1 inst=$2 f=$3
  [[ -f $f ]] || die "no such file: ${f}"
  [[ -x /usr/local/bin/dhis2-restoredb ]] || die "dhis2-restoredb is not installed (has deploy.sh run?)"
  cmd_start "$job" /usr/local/bin/dhis2-restoredb "$f" "$inst"
}

api_base() { echo "https://$(ct_ip proxy)/$1"; }

cmd_wait_ready() {
  local inst=$1 timeout=${2:-1800} base t0 body version
  base=$(api_base "$inst")
  t0=$SECONDS
  while ((SECONDS - t0 < timeout)); do
    body=$(curl -sk --max-time 15 -u "$ADMIN_AUTH" "$base/api/system/info" 2>/dev/null || true)
    version=$(jq -r '.version // empty' <<<"$body" 2>/dev/null || true)
    if [[ -n $version ]]; then
      kv ready_seconds "$((SECONDS - t0))"
      kv version "$version"
      kv revision "$(jq -r '.revision // empty' <<<"$body" 2>/dev/null || true)"
      return 0
    fi
    sleep 5
  done
  kv ready_seconds timeout
  return 1
}

cmd_analytics() {
  local inst=$1 timeout=${2:-5400} base resp id endpoint t0 tasks level
  local notes='def notes: if type == "array" then . elif type == "object" then [.[] | arrays | .[]] else [] end;'
  base=$(api_base "$inst")
  resp=$(curl -sk --max-time 120 -u "$ADMIN_AUTH" -X POST "$base/api/resourceTables/analytics" || true)
  id=$(jq -r '.response.id // .response.jobId // empty' <<<"$resp" 2>/dev/null || true)
  [[ -n $id ]] || die "could not start the analytics job: ${resp:0:300}"
  endpoint=$(jq -r '.response.relativeNotifierEndpoint // empty' <<<"$resp" 2>/dev/null || true)
  endpoint=${endpoint:-/api/system/tasks/ANALYTICS_TABLE/$id}
  log "Analytics job ${id} started"
  t0=$SECONDS
  while ((SECONDS - t0 < timeout)); do
    sleep 15
    tasks=$(curl -sk --max-time 30 -u "$ADMIN_AUTH" "$base$endpoint" 2>/dev/null || true)
    if jq -e "$notes notes | any(.completed == true)" <<<"$tasks" >/dev/null 2>&1; then
      level=$(jq -r "$notes [notes[] | select(.completed == true)][0].level // \"INFO\"" <<<"$tasks")
      log "Analytics finished: $(jq -r "$notes [notes[] | select(.completed == true)][0].message // \"\"" <<<"$tasks")"
      kv analytics_seconds "$((SECONDS - t0))"
      kv analytics_level "$level"
      if [[ $level == ERROR ]]; then
        return 1
      fi
      return 0
    fi
    log "Analytics: $(jq -r "$notes (notes | first | .message) // \"waiting\"" <<<"$tasks" 2>/dev/null || echo waiting)"
  done
  kv analytics_seconds timeout
  return 1
}

# --- Database baselines (PLAN.md §5.5) ---------------------------------------------------

stop_instance() {
  local inst=$1
  if [[ $(lxc list "^${inst}\$" -c s -f csv 2>/dev/null) == RUNNING ]]; then
    lxc stop "$inst" --timeout 120 || lxc stop "$inst" --force
  fi
}

terminate_sessions() {
  pg postgres -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '$1' AND pid <> pg_backend_pid()" >/dev/null
}

# CREATE DATABASE ... TEMPLATE needs the source to have no sessions at all.
copy_database() {
  local target=$1 template=$2 owner=${3:-} i sql
  sql="CREATE DATABASE \"${target}\" TEMPLATE \"${template}\"${owner:+ OWNER \"${owner}\"} STRATEGY = FILE_COPY"
  for i in 1 2 3; do
    terminate_sessions "$template"
    if pg postgres -c "$sql" >/dev/null; then
      return 0
    fi
    log "Copy attempt ${i} failed; retrying"
    sleep 3
  done
  die "could not copy ${template} to ${target}"
}

cmd_baseline_save() {
  local inst=$1 base="${1}_baseline" t0=$SECONDS
  stop_instance "$inst"
  pg postgres -c "DROP DATABASE IF EXISTS \"${base}\" WITH (FORCE)" >/dev/null
  copy_database "$base" "$inst"
  lxc start "$inst"
  kv baseline "$base"
  kv baseline_size "$(pg postgres -c "SELECT pg_size_pretty(pg_database_size('${base}'))")"
  kv baseline_save_seconds "$((SECONDS - t0))"
}

cmd_baseline_reset() {
  local inst=$1 role=$2 base="${1}_baseline" t0=$SECONDS
  [[ $(pg postgres -c "SELECT count(*) FROM pg_database WHERE datname = '${base}'") == 1 ]] ||
    die "no baseline has been saved for ${inst}"
  stop_instance "$inst"
  pg postgres -c "DROP DATABASE IF EXISTS \"${inst}\" WITH (FORCE)" >/dev/null
  copy_database "$inst" "$base" "$inst"
  # Per-database role settings belong to the dropped database, so set them again.
  if [[ $(pg postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = '${role}'") == 1 ]]; then
    role_sql "$role" "" "$inst" | pg postgres >/dev/null
    kv role_settings reapplied
  fi
  lxc start "$inst"
  kv baseline_reset_seconds "$((SECONDS - t0))"
}

# --- Clones and templates (PLAN.md §5.2) ----------------------------------------------------

cmd_reidentify_install() {
  install -m 755 "$LIB_DIR/dhis2-reidentify.sh" /usr/local/sbin/dhis2-reidentify
  cat >/etc/systemd/system/dhis2-reidentify.service <<'EOF'
[Unit]
Description=DHIS2 stack: give copies their own identity and keep the LXD port forward on the current address
Wants=network-online.target
After=network-online.target snap.lxd.daemon.service

[Service]
Type=oneshot
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
ExecStart=/usr/local/sbin/dhis2-reidentify
RemainAfterExit=yes
TimeoutStartSec=15min

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable dhis2-reidentify.service >/dev/null 2>&1
  systemctl restart dhis2-reidentify.service
  kv reidentify "$(tr -d '\n' <"$STACK_STATE/reidentify.json" | tr -s ' ')"
}

cmd_seal() {
  systemctl disable --now cloudflared.service >/dev/null 2>&1 || true
  install -d "$STACK_STATE"
  touch "$STACK_STATE/sealed"
  rm -f "$STACK_STATE/identity.env"
  cloud-init clean --logs >/dev/null 2>&1 || true
  # An empty machine-id is regenerated at boot without counting as a first boot.
  truncate -s 0 /etc/machine-id
  rm -f /etc/ssh/ssh_host_*key*
  apt-get clean
  journalctl --rotate >/dev/null 2>&1 || true
  journalctl --vacuum-time=1s >/dev/null 2>&1 || true
  rm -f /root/.bash_history
  fstrim -a >/dev/null 2>&1 || true
  sync
  systemd-run --quiet --on-active=3 /usr/bin/systemctl poweroff
  log "Sealed; powering off in 3 seconds"
}

# --- Cloudflare tunnels (PLAN.md §6) -------------------------------------------------------

cmd_tunnel_install() {
  if ! command -v cloudflared >/dev/null 2>&1; then
    install -d "$WORK_DIR"
    curl -fsSL --retry 3 -o "$WORK_DIR/cloudflared.deb" "$CLOUDFLARED_DEB"
    apt_get install "$WORK_DIR/cloudflared.deb" >/dev/null
  fi
  kv cloudflared "$(cloudflared --version 2>&1 | head -n 1 || true)"
}

cmd_tunnel_quick_start() {
  local proxy
  proxy=$(ct_ip proxy)
  systemctl stop "$QUICK_UNIT" >/dev/null 2>&1 || true
  systemctl reset-failed "$QUICK_UNIT" >/dev/null 2>&1 || true
  # The journal still holds earlier runs' addresses; only read what this run logs.
  install -d "$STATE_DIR"
  printf '%(%s)T\n' -1 >"$STATE_DIR/quicktunnel.since"
  systemd-run --quiet --collect --unit="$QUICK_UNIT" --description="DHIS2 spike: Cloudflare quick tunnel" \
    /usr/bin/cloudflared tunnel --no-autoupdate --url "https://${proxy}:443" --no-tls-verify
  cmd_tunnel_quick_url
  quick_wait_connected
}

# The address is printed before cloudflared has connected to Cloudflare's edge
quick_wait_connected() {
  local i journal since
  since=$(cat "$STATE_DIR/quicktunnel.since" 2>/dev/null || echo 0)
  for ((i = 0; i < 30; i++)); do
    journal=$(journalctl -u "$QUICK_UNIT" --since "@${since}" -o cat --no-pager 2>/dev/null || true)
    if grep -q 'Registered tunnel connection' <<<"$journal"; then
      kv quick_connected "yes, $((i * 2)) s after the address appeared"
      return 0
    fi
    sleep 2
  done
  kv quick_connected "no registered connection after 60 s"
}

cmd_tunnel_quick_url() {
  local i url="" journal since
  since=$(cat "$STATE_DIR/quicktunnel.since" 2>/dev/null || echo 0)
  for ((i = 0; i < 45; i++)); do
    journal=$(journalctl -u "$QUICK_UNIT" --since "@${since}" -o cat --no-pager 2>/dev/null || true)
    url=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' <<<"$journal" | tail -n 1 || true)
    if [[ -n $url ]]; then
      break
    fi
    sleep 2
  done
  [[ -n $url ]] || die "the quick tunnel did not report an address (journalctl -u ${QUICK_UNIT})"
  kv quick_url "$url"
}

cmd_tunnel_quick_stop() {
  systemctl stop "$QUICK_UNIT" >/dev/null 2>&1 || true
  kv quick_tunnel stopped
}

cmd_tunnel_named_start() {
  local token=""
  IFS= read -r token || true
  [[ -n $token ]] || die "no tunnel token on stdin"
  cloudflared service uninstall >/dev/null 2>&1 || true
  install -d "$STATE_DIR"
  printf '%(%s)T\n' -1 >"$STATE_DIR/namedtunnel.since"
  cloudflared service install "$token" >/dev/null 2>&1 || die "cloudflared service install failed"
  cmd_tunnel_named_wait
}

cmd_tunnel_named_wait() {
  local i journal since
  since=$(cat "$STATE_DIR/namedtunnel.since" 2>/dev/null || echo 0)
  for ((i = 0; i < 45; i++)); do
    journal=$(journalctl -u cloudflared --since "@${since}" -o cat --no-pager 2>/dev/null || true)
    if grep -q 'Registered tunnel connection' <<<"$journal"; then
      kv named_tunnel connected
      return 0
    fi
    sleep 2
  done
  kv named_tunnel not-connected
  return 1
}

cmd_tunnel_named_stop() {
  cloudflared service uninstall >/dev/null 2>&1 || true
  kv named_tunnel removed
}

# --- Dispatch ---------------------------------------------------------------------------

main() {
  local cmd=${1:-help}
  shift || true
  case $cmd in
    help | -h | --help) usage ;;
    facts) cmd_facts ;;
    netcheck) cmd_netcheck ;;
    upstream-clean) cmd_upstream_clean ;;
    inventory-show) cmd_inventory_show ;;
    dhis-conf) cmd_dhis_conf "$@" ;;
    startup) cmd_startup "$@" ;;
    prepare) cmd_prepare "$@" ;;
    mem) cmd_mem "$@" ;;
    add-instance) cmd_add_instance "$@" ;;
    base-url) cmd_base_url "$@" ;;
    deploy-start) cmd_deploy_start "$@" ;;
    apt-hold) cmd_apt_hold "$@" ;;
    start) cmd_start "$@" ;;
    _run) cmd__run "$@" ;;
    follow) cmd_follow "$@" ;;
    status) cmd_status "$@" ;;
    result) cmd_result "$@" ;;
    job-kv) cmd_job_kv "$@" ;;
    log-errors) cmd_log_errors "$@" ;;
    recap) cmd_recap "$@" ;;
    timings) cmd_timings "$@" ;;
    dbaccess-on) cmd_dbaccess_on "$@" ;;
    dbaccess-role) cmd_dbaccess_role "$@" ;;
    dbaccess-status) cmd_dbaccess_status "$@" ;;
    nat-reload-test) cmd_nat_reload_test ;;
    seed-fetch) cmd_seed_fetch "$@" ;;
    filestore-inspect) cmd_filestore_inspect "$@" ;;
    filestore-install) cmd_filestore_install "$@" ;;
    filestore-verify) cmd_filestore_verify "$@" ;;
    restore-start) cmd_restore_start "$@" ;;
    wait-ready) cmd_wait_ready "$@" ;;
    analytics) cmd_analytics "$@" ;;
    baseline-save) cmd_baseline_save "$@" ;;
    baseline-reset) cmd_baseline_reset "$@" ;;
    reidentify-install) cmd_reidentify_install ;;
    seal) cmd_seal ;;
    tunnel-install) cmd_tunnel_install ;;
    tunnel-quick-start) cmd_tunnel_quick_start ;;
    tunnel-quick-url) cmd_tunnel_quick_url ;;
    tunnel-quick-stop) cmd_tunnel_quick_stop ;;
    tunnel-named-start) cmd_tunnel_named_start ;;
    tunnel-named-wait) cmd_tunnel_named_wait ;;
    tunnel-named-stop) cmd_tunnel_named_stop ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
}

[[ $EUID -eq 0 ]] || die "run as root"
main "$@"
