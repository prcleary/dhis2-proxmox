# DHIS2 on Proxmox VE, the community-scripts way

**Feasibility study and implementation plan (revision 4)**

> **Goal:** a script that feels like a [community-scripts](https://community-scripts.org/) one-liner on your Proxmox server, gives you everything [dhis2-server-tools](https://github.com/dhis2/dhis2-server-tools) does and keeps benefiting from its updates. It should also make DHIS2 environments for integration testing quick to create, reset and remove.
>
> **Revision 3 (21 Dec 2026)** adds your second round of answers ([what changed](#what-changed-since-revision-1)). As in revision 2, the appliance VM ("Mode B" in revision 1) is the design. Testing integrations against the DHIS2 database and API comes first, and production use may follow.
>
> **Revision 4 (23 Dec 2026)** makes the default a true one-liner. It asks nothing except which storage to use, and anything else is a variable on the one-liner.
>
> **Phase 0 is done, and the verdict is go.** Timings in this plan are now the measured ones ([results](spike/RESULTS.md)).
>
> Baselines examined:
>
> - dhis2-server-tools **v1.15.1** (released 3 Dec 2026)
> - community-scripts `core@1f3cda4`, `ProxmoxVE@046ee1f` and `DevScripts@5f1cbd6` (all 21 Dec 2026)
> - Proxmox VE **9.3** (released 25 Nov 2026)
> - DHIS2 **2.43** (latest stable: 43.3.0) and its Sierra Leone demo database

## Contents

1. [Summary](#1-summary)
2. [Requirements](#2-requirements)
3. [Research findings](#3-research-findings)
4. [Architecture](#4-architecture)
5. [Integration-testing workflow](#5-integration-testing-workflow)
6. [External access later](#6-external-access-later)
7. [Staying current with upstream](#7-staying-current-with-upstream)
8. [User experience](#8-user-experience)
9. [Implementation plan](#9-implementation-plan)
10. [Testing strategy](#10-testing-strategy)
11. [Effort](#11-effort)
12. [Risks and mitigations](#12-risks-and-mitigations)
13. [Decisions](#13-decisions)
14. [Repository layout](#14-repository-layout)
15. [References](#15-references)
- [Appendix A: example `stack.yml`](#appendix-a-example-stackyml)
- [Appendix B: example rendered inventory](#appendix-b-example-rendered-inventory)
- [Appendix C: deferred native LXC design](#appendix-c-deferred-native-lxc-design)

---

## 1. Summary

### Verdict

**Yes, it's feasible, and simpler than revision 1's primary design.** Each DHIS2 environment is one Ubuntu 24.04 VM. Inside it, upstream's default single-server deployment runs unmodified, with LXD containers for the proxy, PostgreSQL, monitoring and each DHIS2 instance. You get **all** of upstream's features.

Three pieces sit around it:

| Piece | Runs on | What it does |
|---|---|---|
| `vm/dhis2-vm.sh` | The Proxmox host, as a community-style one-liner | Asks a few questions (or none), creates the VM and builds DHIS2 inside it |
| `dhis2-lab` | The Proxmox host | Lists, snapshots, resets, clones, updates and removes DHIS2 VMs, and manages golden templates |
| `dhis2-stack` | Each VM | Runs upstream's playbook, loads demo data, opens PostgreSQL to your LAN, reports URLs and credentials, applies updates and, later, publishes DHIS2 externally |

### Your decisions

| Topic | Decision | Effect on the plan |
|---|---|---|
| Design | Appliance VM: one VM runs all the services | The only committed design. The native per-container design is deferred ([Appendix C](#appendix-c-deferred-native-lxc-design)). |
| First use | Integration testing against the database and API, with environments created and removed often. Production may follow. | Adds the testing workflow ([§5](#5-integration-testing-workflow)) and, later, a production profile (Phase 6). |
| Where it lives | Your own GitHub repository | The scripts load the community-scripts engine at a pinned commit. There's no submission process. |
| One-liner | The default run is a one-liner, as in community scripts | Default mode asks nothing except, when there's a choice, which storage to use. The VMID, name and address are worked out automatically. Anything else is a variable on the one-liner ([§8.1](#81-creating-a-vm), [§8.6](#86-unattended-creation)). |
| Exposure | LAN by default. Later, a Cloudflare tunnel run from inside each VM and pointed at the web server. | LAN-only defaults. `dhis2-stack expose` adds the tunnel, and LAN access keeps working ([§6](#6-external-access-later)). |
| Addressing | DHCP by default, as in community scripts; a static address when you pass one | Nothing is asked: the summary shows the address the VM got. `var_dhis2_ip=<address>/<prefix>` on the one-liner sets a static one, and `var_dhis2_ip_pool` takes the first free address in a range ([§4.4](#44-networking-and-addresses)). |
| VM size | 4 vCPU, 12 GB RAM and an 80 GB disk by default, changeable as in other community scripts | Advanced asks for each one separately, and memory tuning follows ([§4.2](#42-vm-specification-and-sizes)). |
| Demo data | Sierra Leone by default, with an easy way to leave it out | Default mode stays question-free. Choose `none` in Advanced or set `var_dhis2_seed=none` ([§5.3](#53-seed-data)). |
| Database access | From the LAN only, with the same rights as DHIS2's own database user | An `integration` role with owner rights, over SSL ([§5.4](#54-access-for-integration-tests)). |
| Storage | Chosen from a menu on each run, usually the storage with the most free space. Not all of it supports snapshots. | The engine's storage menu shows each storage's type and free space, with the most free space preselected, and `VM_STORAGE` skips it. Without snapshot support, resets fall back to a database baseline and clones become full copies ([§4.5](#45-storage)). |
| Templates | Proxmox's own Convert to template is fine too | Every VM is safe to clone, whichever tool makes the template or clone ([§5.2](#52-creating-environments)). |
| Trusted HTTPS | Optional | Off until you run `dhis2-lab lab-ca init` ([§5.4](#54-access-for-integration-tests)). |
| Proxmox | Always the latest version | Targets PVE 9.3. CI tests each new release, and the script doesn't block newer 9.x releases ([§7.6](#76-engine-pin-and-new-proxmox-releases)). |

### What changed since revision 1

**Revision 2**

- **The appliance VM replaces the native container stack.** Upstream's LXD mode is its default and best-documented path, and the VM has its own kernel. Revision 1's main risk, ufw inside unprivileged Proxmox containers, no longer applies.
- **New sections** cover the testing workflow ([§5](#5-integration-testing-workflow)) and external access ([§6](#6-external-access-later)). Updates ([§7](#7-staying-current-with-upstream)) are reworked for VMs.
- **The tools are renamed.** `dhis2-lab` (on the Proxmox host) and `dhis2-stack` (inside each VM) replace revision 1's `dhis2-pve`.

**Revision 3**

- **Database access** from the LAN now has the same rights as DHIS2's own database user ([§5.4](#54-access-for-integration-tests)).
- **Demo data** stays the default without an extra question. Leave it out by choosing `none` in Advanced or setting `var_dhis2_seed=none` ([§5.3](#53-seed-data)).
- **Addresses** stay static from a pool, now with the reasons, and DHCP becomes an option ([§4.4](#44-networking-and-addresses)).
- **Sizes** can be changed separately in Advanced, as in other community scripts ([§4.2](#42-vm-specification-and-sizes)).
- **Storage without snapshots** is fully supported: resets use a database baseline, and clones are full copies ([§4.5](#45-storage)). Templates can also be made with Proxmox's own tools ([§5.2](#52-creating-environments)).
- **Cloudflare:** `cloudflared` runs inside each VM, and the tunnel only ever points at the web server ([§6](#6-external-access-later)).

**After Phase 0**

- **Timings** are measured: a fresh build with demo data takes about 12 minutes, and a clone about a minute ([§5.2](#52-creating-environments), [§5.5](#55-resetting-to-a-known-state)).
- **Database access** goes through an extra port on upstream's LXD forward, which survives `deploy.sh` ([Phase 2](#phase-2-one-liner-mvp-with-the-testing-essentials-6-to-8-days)).
- **The guest clock** is corrected by Proxmox after a RAM rollback, through `sync-time-on-resume`. This only works with `hwclock` in the VM, so every VM gets `util-linux-extra` ([§3.3](#33-proxmox-ve-93)).
- **Restores and baseline resets** re-apply the `integration` role's setting, which is dropped with the database (Phases 2.3 and 3.2).

**Revision 4**

- **The default run is a one-liner.** The first-run questions (address pool, VMID range and SSH key) are gone. A default run asks only which storage to use, and only when there's a choice. The storage with the most free space is preselected. The VMID is the next free one and the address comes from DHCP. Anything else, such as a static address, a VMID or the storage, is a variable on the one-liner ([§8.1](#81-creating-a-vm), [§8.6](#86-unattended-creation)).
- **Addresses** come from DHCP unless you pass one. An address range exported in the host's shell profile gives every new VM a static address without typing one ([§4.4](#44-networking-and-addresses)).

### What Phase 0 confirmed

Phase 0 ran the appliance VM on PVE 9.3.1, and every exit criterion was met ([results](spike/RESULTS.md)):

- **Speed.** A fresh build with demo data is ready in about 12 minutes, and a clone in about a minute.
- **Database access.** The PostgreSQL access rule survives upstream re-runs, and tables created through the LAN database role are owned by DHIS2's own user.
- **Clones.** Every kind of clone re-identifies cleanly, with a new SMBIOS UUID, machine ID and SSH host keys, and the LXD port forward moved to its new IP. The kinds tested were a full copy (as Proxmox's Clone makes it), a linked clone of a template and a full clone from a snapshot.
- **Demo data.** The `.filestore` archive is a tar.gz of DHIS2's file store folder.
- **External access.** `server_base_url` works without an FQDN, and LAN access by IP keeps working.

A follow-up run settled how Phase 2.4 opens the database: an extra port on upstream's LXD forward also survives `deploy.sh`. It also found that Proxmox's clock sync after a RAM rollback needs `hwclock` in the VM, and a second run confirmed that fix.

### Effort

- About **3 weeks** to a one-liner that produces a seeded DHIS2 VM with API and database access (Phases 0 to 2).
- About **5 weeks** with resets, teardown and fast clones (Phases 3 and 4).
- About **7 weeks** including safe updates, external access and a production profile ([§11](#11-effort)).

---

## 2. Requirements

| # | Requirement | How the plan meets it |
|---|---|---|
| R1 | Works like a community script | It's built on the engine's VM toolkit: the same wizard style, Default and Advanced modes (including changing vCPU, RAM and disk), unattended runs and summary. The default run is a one-liner that asks only which storage to use. |
| R2 | Same capabilities as dhis2-server-tools | Upstream's playbooks run unmodified in their default mode, so parity is 100%. |
| R3 | Benefits from upstream updates | New VMs always get the latest tested upstream release. Templates and long-lived VMs update through a *tested*, *latest* or *pinned* channel, with a snapshot or backup to roll back to ([§7](#7-staying-current-with-upstream)). |
| R4 | Repeated creation and clean teardown, on any storage | An automatic VMID and address, golden templates and clones, resets by snapshot or database baseline, `destroy` and `prune` ([§5](#5-integration-testing-workflow)) |
| R5 | Integration tests against the database and API | Optional demo data, a PostgreSQL role with DHIS2's own rights reachable from your LAN, connection details as JSON for test harnesses, and optional trusted HTTPS ([§5.3](#53-seed-data), [§5.4](#54-access-for-integration-tests)) |
| R6 | LAN by default, external access later | Nothing is published beyond your LAN until you run `dhis2-stack expose`. A Cloudflare tunnel then runs from inside the VM and points at the web server ([§6](#6-external-access-later)). |
| R7 | Static IP when wanted | DHCP by default, and a static cloud-init address passed on the one-liner (`var_dhis2_ip`) or taken from a range (`var_dhis2_ip_pool`) ([§4.4](#44-networking-and-addresses)) |
| R8 | Latest Proxmox VE | A PVE 9.3 baseline, canary CI on each new release, and a workaround for the engine's version gate ([§7.6](#76-engine-pin-and-new-proxmox-releases)) |
| R9 | Production use later | A production profile with autostart, deletion protection, a Proxmox backup job, no database exposure and secret rotation (Phase 6) |

---

## 3. Research findings

### 3.1 dhis2-server-tools (v1.15.1)

| Topic | Finding | What it means for this project |
|---|---|---|
| Default architecture | A single server running LXD containers (`ansible_connection=lxd`) on an internal bridge: `proxy` (172.19.2.2), `postgres` (172.19.2.20), `monitor` (172.19.2.30) and one container per DHIS2 instance, such as `dhis` (172.19.2.11). | One VM holds one complete stack, exactly as upstream intends. |
| Entry point | `deploy/deploy.sh` installs Ansible if needed, refuses to run unless ufw is active, then runs `ansible-playbook dhis2.yml`. | The VM's first boot enables ufw (with SSH rate-limited), writes the inventory and runs `deploy.sh` unmodified. |
| Publishing | The playbook creates an LXD network forward on the host's default IPv4 address, sending ports 80 and 443 to the proxy container. | DHIS2 is served on the VM's IP. A clone with a new IP needs the forward re-created ([§5.2](#52-creating-environments)). |
| Host helpers | LXD mode installs `dhis2-restoredb`, `dhis2-deploy-war`, `dhis2-logview`, `dhis2-dbactivity` and the daily `dhis2-backup` on the host. | Every VM gets them. `dhis2-stack` wraps them rather than replacing them. |
| Several versions | Each instance's container OS follows its DHIS2 version. Versions before 2.42 get Ubuntu 22.04 with Tomcat 9, and 2.42 and later get 24.04 with Tomcat 10. With `dhis2_auto_upgrade`, upstream rebuilds a container when an upgrade needs a newer OS. | Several DHIS2 versions can run side by side in one VM, and major upgrades work as upstream designed. |
| Version list | Resolved live from `releases.dhis2.org/v1/versions/stable.json`. `2.43` means the latest 43.x patch. | The wizard lists versions from the same source. |
| Memory | The Tomcat heap is only set through `heap_memory_size`, and PostgreSQL is only tuned through `pg_*` variables (`conf.d/dhispg.conf` is written once). Otherwise each JVM takes 25% of the RAM it sees. | The wrapper computes heap and PostgreSQL settings from the VM's RAM and the number of instances ([§4.3](#43-memory-inside-the-vm)). |
| Exposing PostgreSQL | Upstream's how-to (`docs/how-to/expose-container-port.md`) adds a DNAT rule, restricted by source address, to `/etc/ufw/before.rules`, plus `hostssl` lines in `pg_hba.conf`. There's no SNAT, so PostgreSQL sees the client's real IP. The postgres container also runs ufw, which upstream turns on when it opens port 5432 to the instances. | Database access uses a rule limited to your LAN, a ufw rule in the container, a `pg_hba` line and a dedicated role. In Phase 0, upstream's DNAT rule and an extra port on upstream's LXD forward both worked and survived `deploy.sh`. The wrapper uses the forward port ([Phase 2.4](#phase-2-one-liner-mvp-with-the-testing-essentials-6-to-8-days)). |
| Firewall block marker | On every run, upstream deletes any block in `/etc/ufw/before.rules` marked `NAT configuration`. | The wrapper's rules use their own marker. |
| TLS without an FQDN | The self-signed certificate is generated without a CSR, so it names no host or address. Its paths are set in a static `default.conf`, which upstream creates once and never overwrites for nginx and OpenResty (apache2 rewrites its copy on every run). | Clones don't need a new certificate. On nginx and OpenResty, a certificate from a lab CA can replace it ([§5.4](#54-access-for-integration-tests)). |
| FQDN behaviour | Once every instance has an FQDN, nginx and OpenResty add a default server that rejects requests by IP. Going by the template code, `server_base_url` is written to `dhis.conf` even when `fqdn` is empty. | Tunnels use `server_base_url` without `fqdn`, so LAN access by IP keeps working ([§6](#6-external-access-later)). |
| Secrets and defaults | Secrets are generated under `/opt/ansible/secrets/`. DHIS2 uses `admin`/`district`, Munin uses `admin`/`district` unless `munin_users` is set, and Glowroot ships with a fixed admin password hash. | The wrapper randomises Munin's password and adds guardrails before any external exposure ([§6.3](#63-guardrails)). |
| Releases and config | release-please publishes GitHub Releases, and recent releases have been frequent. `.gitignore` excludes `hosts`, `host_vars/*` and `group_vars/*`. | The toolkit is a git checkout of a release tag. Your configuration survives upgrades, and a rollback is a checkout. |

### 3.2 community-scripts engine: VM toolkit

| Topic | Finding | What it means for this project |
|---|---|---|
| VM helpers | `pve/vm-core.func` and `vm/common.func` provide cloud image download with checksum and cache, `vm_customize`, `vm_firstboot_unit`, guest-agent helpers (`vm_guest_exec` and `vm_wait_for_ip`), `vm_wait_http` and summary helpers. `vm/netbird-server.sh` is a close template. | The VM script is mostly assembly. |
| Static IP | Cloud-init static addressing through `CLOUDINIT_NETWORK_MODE=static`, `CLOUDINIT_IP`, `CLOUDINIT_GW` and `CLOUDINIT_DNS`, applied with `qm set --ipconfig0`. | Used as is. |
| VMID | `get_valid_nextid` returns the next free VMID, and the Advanced prompt refuses an ID that's in use. | Default runs take the next free ID, and `VM_VMID` sets one. |
| Storage menu | `vm_select_storage` lists every storage that can hold VM disks, with its type and free space. It chooses by itself when there's only one, and takes a preselected `STORAGE` without asking. | Default runs ask only this. The script builds the same menu with the storage that has the most free space preselected, then hands the choice to `vm_select_storage`. |
| DHCP addresses | `vm_wait_for_ip` reads the VM's address through the guest agent, matched by its MAC. | The summary shows a DHCP address. Phase 0's probe VM got and reported one this way. |
| Unattended runs | `VM_UNATTENDED=1` takes the script's defaults and applies overrides such as `VM_VMID`, `VM_HOSTNAME`, `VM_CORES`, `VM_RAM`, `VM_DISK_SIZE`, `VM_BRIDGE`, `VM_VLAN` and `VM_STORAGE`. | Creation is scriptable. DHIS2 options use `var_dhis2_*` variables. |
| Free IPs | The container wizard can pick a free address from a range by pinging each one (`resolve_ip_from_range`). | `var_dhis2_ip_pool` uses the same idea, but also checks Proxmox guest configs, because a stopped VM doesn't answer pings. |
| Version gate | `pve_check` accepts PVE 8.0 to 8.9 and 9.0 to 9.3 and refuses anything newer. | With a pinned engine, a new PVE release would block the script, so the script relaxes this check ([§7.6](#76-engine-pin-and-new-proxmox-releases)). |
| Own repository | Scripts run from any repository (`COMMUNITY_SCRIPTS_URL` and `COMMUNITY_SCRIPTS_CORE_URL`). Unofficial sources show a one-time notice. You can turn off telemetry in `/usr/local/community-scripts/diagnostics`. | Works out of the box. |

### 3.3 Proxmox VE 9.3

- **Current release.** 9.3 came out on 25 Nov 2026 (Debian 13.8, kernel 7.0 and QEMU 11.1).
- **Templates and clones.** Any VM can be converted to a template directly, with Convert to template in the web interface or `qm template`, and no backup is needed. You can also restore a backup to a new VM and convert that. `qm clone` from a template makes a linked clone by default, which needs LVM-thin, ZFS, Ceph RBD or qcow2 on file storage; elsewhere, clones are full copies. `--full` forces a full copy, `--snapname` clones from a snapshot, and `--name` and `--pool` set the name and pool.
- **Snapshot support by storage.** LVM-thin, ZFS, Ceph RBD, Btrfs and qcow2 files on directory, NFS or SMB storage support snapshots. Raw files and thick LVM don't, although thick LVM can in 9.3 once volume-chain snapshots are turned on for it.
- **Snapshots.** `qm snapshot --vmstate 1` includes RAM. `qm rollback --start` starts the VM after a rollback, and a snapshot with RAM resumes running. With `agent: enabled=1,sync-time-on-resume=1`, Proxmox then sets the guest clock through the guest agent. This is off by default, and without it Phase 0 saw the clock 6 to 11.5 s behind after a rollback. The guest agent in Ubuntu 24.04 (QEMU 8.2) refuses to set the clock unless `/sbin/hwclock` exists. Ubuntu ships that in `util-linux-extra`, which the cloud image lacks, so the VM needs that package as well. With both in place, Phase 0 measured the clock 0.2 s from the host right after a rollback.
- **Teardown.** `qm destroy --purge` also removes the VM from backup, replication and HA jobs. `--destroy-unreferenced-disks` removes stray disks carrying the VM's ID.
- **Cloud-init upgrades.** `--ciupgrade` is on by default and upgrades packages on first boot. The script turns it off: upstream's playbook upgrades packages itself, and clones then start faster.
- **No nested virtualisation.** LXD runs system containers on the VM's own kernel, so the VM doesn't need nested virtualisation.
- **Memory sharing.** Proxmox's KSM can merge identical memory pages between similar VMs, which helps when several lab VMs run at once.

### 3.4 DHIS2 demo databases

- **Index.** `https://databases.dhis2.org/static-list.json` lists every file. The Sierra Leone demo is published for each release, for example `sierra-leone/2.43.3/dhis2-db-sierra-leone.sql.gz` (about 90 MB). It comes with a matching `.filestore` archive (about 127 MB). Phase 0 found that this archive is a tar.gz of DHIS2's file store folder, holding installed apps (`apps/`) and job data (`jobData/`), and that it unpacks into `/opt/dhis2/files` in the instance container. Major-version aliases exist, such as `sierra-leone/2.43/…`, but they're small placeholders, so use the exact patch's files. A Climate and Health demo is also published (`climate/laos/2.42/laos.sql.gz`).
- **Restoring.** The dumps are plain SQL, so upstream's `dhis2-restoredb` can restore them. It stops the instance container, recreates the database, restores the dump, fixes ownership and starts the container again.
- **Analytics.** Analytics tables have to be generated after a restore (`POST /api/resourceTables/analytics`). That takes a while, so it's optional and best done once in a golden template.

---

## 4. Architecture

### 4.1 One VM per environment

```mermaid
flowchart LR
    subgraph lan["Your LAN"]
        client["Integration solution,<br/>test runner or browser"]
    end
    subgraph vm["DHIS2 VM (Ubuntu 24.04, LAN IP)"]
        direction LR
        host["VM host OS<br/>ufw + LXD port forward<br/>dhis2-server-tools at a release tag<br/>dhis2-stack + secrets"]
        subgraph lxd["LXD bridge lxdbr1 (172.19.2.0/24)"]
            proxy["proxy<br/>nginx"]
            inst["dhis (one per instance)<br/>Tomcat + DHIS2 + Glowroot"]
            db["postgres<br/>PostgreSQL 16 + PostGIS"]
            mon["monitor<br/>Munin or Grafana"]
        end
    end
    client -->|"HTTPS 443"| host
    client -.->|"PostgreSQL 5432 (optional, LAN only)"| host
    host -->|forward| proxy
    host -.->|5432, LAN only| db
    proxy --> inst
    inst --> db
    mon -.-> inst
    mon -.-> db
```

Everything inside the VM is upstream's standard layout. The wrapper adds only the first-boot automation, the `dhis2-stack` CLI and the optional PostgreSQL rule.

### 4.2 VM specification and sizes

- **Image and hardware.** Ubuntu 24.04 LTS cloud image (amd64), q35 with OVMF (UEFI), CPU type `host`, VirtIO SCSI and qemu-guest-agent.
- **Cloud-init.** A DHCP or static IPv4 address, SSH keys and `--ciupgrade 0`.
- **Organisation.** Tags `dhis2;dhis2-lab` (or `dhis2-prod`), plus one per DHIS2 version, such as `dhis2-v43`. Lab VMs join the pool `dhis2-lab`, and production VMs the pool `dhis2-prod`.
- **Autostart.** Off for lab VMs, so a host reboot doesn't start every test environment. On for production.

| Size | vCPU | RAM | Disk (thin) | Suits |
|---|---|---|---|---|
| Lab (default) | 4 | 12 GB | 80 GB | One instance with Sierra Leone demo data |
| Lab multi | 6 | 20 GB | 120 GB | Two or three instances, for example several DHIS2 versions |
| Production small | 8 | 32 GB | 250 GB | Small production, with a backup job |

Lab is the default. As in other community scripts, Advanced asks for vCPU, RAM and disk separately, starting from these values, and unattended runs accept `VM_CORES`, `VM_RAM` (in MiB) and `VM_DISK_SIZE`. The memory settings in [§4.3](#43-memory-inside-the-vm) follow whatever RAM you choose. In Phase 0, a Lab VM used about 4 GB of its 12 GB after the first build, and 5.7 GB with a second instance. On thin storage, disk space is only consumed as it's used.

### 4.3 Memory inside the VM

The wrapper sets upstream's memory variables in their documented formats. In the rules, M is the VM's RAM, N is the number of instances and A is M minus 2 GB reserved for the OS, proxy and monitoring.

| Variable | Rule | Lab (12 GB, 1 instance) | Lab multi (20 GB, 2) | Production small (32 GB, 1) |
|---|---|---|---|---|
| `heap_memory_size` (each instance) | 80% of (45% of A ÷ N), in whole GB, at least 2G | 3G | 3G | 10G |
| `pg_shared_buffers` | 20% of A | 2GB | 3686MB | 6GB |
| `pg_effective_cache_size` | 45% of A | 4608MB | 8294MB | 13824MB |
| `pg_maintenance_work_mem` | 5% of M, at most 2 GB | 614MB | 1GB | 1638MB |
| `pg_work_mem` | Fixed | 16MB | 16MB | 16MB |
| `pg_max_connections` | 80 × N + 40, at least 200 | 200 | 200 | 200 |

After you change a VM's RAM, `dhis2-stack retune` recalculates the values. It deletes `dhispg.conf` so upstream writes it again, then re-applies the playbook.

### 4.4 Networking and addresses

- **Nothing to answer.** As in other community scripts, a default run works the network settings out. It uses the bridge `vmbr0` with no VLAN, and the address comes from DHCP. The script reads the address back through the guest agent and shows it in the summary and in `dhis2-lab info`.
- **A static address on the one-liner.** `var_dhis2_ip=192.168.1.161/24` sets one, and Advanced asks too. The gateway and DNS servers default to the host's own on that bridge, and `var_dhis2_gw` and `var_dhis2_dns` override them. The script refuses an address that any Proxmox guest config uses (running or stopped, VM or container), or that answers ping or ARP.
- **A range for repeated builds.** `var_dhis2_ip_pool=192.168.1.160-192.168.1.189` takes the first free address in the range, with the same checks. Keep the range outside your DHCP server's.

  Community scripts read their variables from the environment. So if you export the range once in the host's shell profile, every later one-liner gets a static address without typing one.
- **DHCP trade-offs.** Each new VM, clones included, gets a new MAC address and so a new lease. That suits throwaway test VMs. When integration configs need an address that doesn't change, pass one, use a range, or reserve the lease in your router. If the address changes, the VM re-creates its port forward at boot.
- **VMIDs.** The next free ID, as in other community scripts. `VM_VMID` sets one, and `dhis2-lab template create --vmid` does the same for templates.
- **Published on the VM's IP:**
  - 443 for DHIS2, Glowroot and Munin (port 80 redirects to it)
  - 22 for SSH, key only
  - 5432 for PostgreSQL, optional and restricted to your LAN subnet

  Everything else stays on the internal LXD bridge.
- **Internal network.** Upstream's `172.19.2.0/24` is the same in every VM and never visible on your LAN. If your LAN overlaps it, the renderer moves the internal network, and every container address, to a free private range.
- **Extra layer (optional).** Proxmox firewall rules on the VM.

### 4.5 Storage

- **Choosing.** By default the script shows the engine's storage menu, as other community scripts do. It lists each storage that can hold VM disks, with its type and free space, and preselects the one with the most free space. With only one such storage there's nothing to ask. `VM_STORAGE=<storage>` on the one-liner skips the menu. An unattended run without it takes the storage with the most free space. The script then says whether that storage supports snapshots, and warns when it's short of space.
- **Any storage works.** Storage with snapshot support ([§3.3](#33-proxmox-ve-93)) adds snapshot resets and linked clones. Without snapshot support:
  - resets use the database baseline instead ([§5.5](#55-resetting-to-a-known-state))
  - clones from templates and copies of VMs are full copies, which take longer and use more space
  - everything else works the same
- **Inside the VM.** LXD uses upstream's default `dir` storage driver.
- **Backups.** Upstream's daily database dump runs at 03:00 in every VM, and the sizes leave room for it. For long-lived and production VMs, `dhis2-lab backup-job` adds a Proxmox backup job (vzdump or PBS).

### 4.6 Security

- **Exposure.** LAN only by default. Nothing is published externally until you run `dhis2-stack expose`.
- **SSH.** Nothing is asked. The host's own `/root/.ssh/authorized_keys` is added through cloud-init if it exists. `CLOUDINIT_SSH_KEYS=<file>` on the one-liner, or the engine's Advanced prompt, adds other keys. With the engine's key-only option, password login is turned off. The host tool creates its own lab key the first time it needs one and adds it to every VM, for file transfers.
- **Secrets.** They stay inside each VM, with mode 0600: upstream's in `/opt/ansible/secrets/` and the wrapper's in `/etc/dhis2-stack/secrets/`. The host tool reads them through the guest agent only when you ask (`--secrets`).
- **Database access.** A dedicated role, `integration`, has the same rights as DHIS2's own database user. It's a member of each instance's owner role and its sessions act as that role, so anything it creates belongs to DHIS2's user. Read-only (`pg_read_all_data`) and read-write (adding `pg_write_all_data`) are options. It only accepts connections from your LAN subnet, over SSL (`hostssl`) with `scram-sha-256`. Because it can change anything, keep a baseline to reset to ([§5.5](#55-resetting-to-a-known-state)).
- **Known defaults.** DHIS2 (`admin`/`district`, plus the demo database's users) and Glowroot (upstream's fixed hash) keep their defaults. That's acceptable in a LAN lab, and the guardrails in [§6.3](#63-guardrails) apply before any exposure. Munin's password is randomised.
- **Clones.** Templates and their clones share secrets, the self-signed certificate and DHIS2's system ID. That's fine for testing. Build production VMs fresh, or run `dhis2-stack rotate-secrets`.
- **Telemetry.** The engine's anonymous telemetry can be turned off as for any community script ([§3.2](#32-community-scripts-engine-vm-toolkit)).

---

## 5. Integration-testing workflow

### 5.1 Lifecycle

```mermaid
flowchart LR
    tpl["Golden template<br/>(per DHIS2 version)"] -.->|"linked clone"| create
    create["Create VM<br/>(fresh build or clone)"] --> seed["Load data<br/>(demo or your dump)"]
    seed --> base["Baseline<br/>(snapshot or database)"]
    base --> test["Run integration tests<br/>(API + database)"]
    test -->|reset| base
    test --> destroy["Destroy or prune"]
    seed -.->|"once per version"| tpl
```

### 5.2 Creating environments

| Way | Command | Time to ready (measured in Phase 0) | Use it for |
|---|---|---|---|
| Fresh build | The one-liner, or `dhis2-lab create` | About 11 minutes. Demo data adds about 1.5 minutes and analytics about 4.5 minutes. The first build also downloads the cloud image (about 2 minutes). | The first build of each version, and production |
| Clone of a golden template | `dhis2-lab clone <template>` (linked where the storage allows, otherwise a full copy) | About a minute: a linked clone is created in seconds, and DHIS2 answers about a minute after it starts. A full copy adds the disk copy (49 s in Phase 0). | Everyday test environments |
| Copy of an existing VM | `dhis2-lab clone <vmid> [--snapshot <name>]` (full copy) | About 2 minutes in Phase 0; depends on disk size | Reproducing a problem together with its data |

**Making clones safe to run next to the original:**

1. The host tool clones the template (linked) or VM (full), then sets the new IP, name, tags, pool and expiry.
2. On first boot, `dhis2-stack` detects that it's a clone from its new SMBIOS UUID. It re-creates the LXD port forward on the new IP, switches off any tunnel the source had, regenerates the SSH host keys and machine ID, and rewrites its connection details.
3. If you use the lab CA, the host tool issues a certificate for the new IP and installs it.

**Golden templates** can be made in two ways:

- **`dhis2-lab template create <vm>`** seals the VM, converts it and tags it with its toolkit release, DHIS2 version and data. Sealing cleans cloud-init, resets the machine ID, removes the SSH host keys and trims free space. `dhis2-lab template list` then shows when a template is out of date.
- **Proxmox's own tools** work too: Convert to template in the web interface (or `qm template`), or restore a backup to a new VM and convert that. If you then clone with Proxmox's Clone, set a new IP on the clone's Cloud-Init tab before its first start. The re-identification in step 2 handles the rest.

### 5.3 Seed data

| Option | Source | Notes |
|---|---|---|
| `none` | | DHIS2 creates an empty database on first start. |
| `sierra-leone` (default) | databases.dhis2.org, matched to the instance's exact patch, or else the newest published patch of the same version (the major-version aliases are placeholders) | Also restores the `.filestore` archive: a tar.gz of the file store, unpacked into `/opt/dhis2/files`. |
| `climate` | The Climate and Health demo, where it's published for the version | |
| Your own dump | A URL, or a file on the PVE host (copied over SSH with the lab key) | Plain SQL (`.sql.gz`), restored with upstream's `dhis2-restoredb` |

Default mode loads the Sierra Leone data without asking. To leave it out, choose `none` in Advanced, or start the one-liner with the variable:

```bash
var_dhis2_seed=none bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/dhis2-proxmox/main/vm/dhis2-vm.sh)"
```

Add `--analytics` to generate analytics tables after loading, so analytics API tests work straight away. It takes a while, so do it once in a golden template.

### 5.4 Access for integration tests

| What | Default | Options |
|---|---|---|
| API base URL | `https://<vm-ip>/<instance>/api` (`/dhis/api` for the default instance) | Set `dhis2_base_path=ROOT` to serve DHIS2 at `/`. |
| API credentials | `admin`/`district`, plus the demo users | `dhis2-stack api token` creates a Personal Access Token. |
| PostgreSQL | `host=<vm-ip> port=5432 dbname=dhis user=integration sslmode=require`, with the same rights as DHIS2's own user | Read-only or read-write instead, off, or a different allowed subnet |
| HTTPS trust | Self-signed, so clients must skip certificate checks | **Lab CA:** run `dhis2-lab lab-ca init` once and import its certificate into your clients. Each VM then gets a certificate for its IP and hostname, and clients verify HTTPS normally (nginx and OpenResty only). |
| Machine-readable details | `dhis2-lab info <vmid> --json` on the host, or `dhis2-stack info --json` in the VM | `--secrets` adds passwords. |

Example `info --json` output:

```json
{
  "vmid": 8101,
  "name": "dhis2-43-01",
  "ip": "192.168.10.201",
  "toolkit": "v1.15.1",
  "tls": "self-signed",
  "baseline": "baseline",
  "instances": [
    {
      "name": "dhis",
      "version": "2.43.3",
      "data": "sierra-leone 2.43.3",
      "url": "https://192.168.10.201/dhis",
      "api": "https://192.168.10.201/dhis/api",
      "db": { "host": "192.168.10.201", "port": 5432, "name": "dhis", "user": "integration", "access": "owner", "sslmode": "require" }
    }
  ]
}
```

### 5.5 Resetting to a known state

| Method | Commands | Speed (measured in Phase 0) | What it restores |
|---|---|---|---|
| VM snapshot with RAM | `dhis2-lab snapshot <vm> baseline --with-ram`, then `dhis2-lab reset <vm>` | DHIS2 answered 12 s after the rollback started, still warm. Taking the snapshot took 28 s. | Everything, including caches |
| VM snapshot without RAM | `dhis2-lab snapshot <vm> baseline`, then `dhis2-lab reset <vm>` | DHIS2 answered about a minute after the rollback started. | Everything on disk |
| Database baseline | `dhis2-stack db baseline save <instance>`, then `dhis2-stack db baseline reset <instance>` | About 40 s for the Sierra Leone database (1.8 GB), and grows with the database. Saving took 5 s. It needs no Proxmox snapshot. | The instance's database only, copied back from a PostgreSQL template database |

By default, the baseline is a VM snapshot without RAM when the storage supports snapshots, and a database baseline when it doesn't. The database baseline works on any storage and keeps logs and monitoring history.

### 5.6 Several DHIS2 versions

| Approach | Advantages | Disadvantages |
|---|---|---|
| One VM with several instances (`dhis2-stack instance add`) | One IP and one PostgreSQL server; uses less RAM | Resets affect every instance. Adding an instance re-runs the playbook (about 5 minutes in Phase 0). |
| One VM per version, cloned from templates | Independent resets and teardown; quick to create | More RAM and more IP addresses |

Use one VM per version to keep tests isolated, and a multi-instance VM to compare versions side by side.

### 5.7 Teardown and tidy-up

- **Destroy.** `dhis2-lab destroy <vmid…>` stops the VM, then runs `qm destroy --purge --destroy-unreferenced-disks`. That removes its disks, snapshots and cloud-init drive, its firewall rules, and its entries in backup, replication and HA jobs. It asks for confirmation unless you add `--yes`.
- **Expiry.** `--expires 14d` on `create` or `clone` adds a tag such as `dhis2-exp-20270104`. `dhis2-lab prune --expired` (or `--older-than 14d`, or `--stopped`) lists matching VMs and destroys them after you confirm. Templates and production VMs are never pruned.
- **Templates.** `dhis2-lab template list` marks outdated templates. `dhis2-lab template prune --keep 2` removes older ones once no linked clones depend on them.
- **Host leftovers.** Only the cloud image cache (`dhis2-lab cache clear`), the lab SSH key, the lab CA if you created one, and the installed `dhis2-lab` command stay on the host.
- **Tunnels.** If a VM was published through a named Cloudflare tunnel, `destroy` reminds you to remove the tunnel's DNS record, because it can't reach your Cloudflare account.

### 5.8 Automation

Every `dhis2-lab` command returns a non-zero exit code on failure and can produce `--json` output. A CI job on the PVE host might do:

```bash
vm=$(dhis2-lab clone tpl-dhis2-43-sl --expires 1d --quiet)   # prints the new VMID
dhis2-lab wait "$vm" --ready
dhis2-lab info "$vm" --json --secrets > env.json             # API URL, database details, credentials
./run-integration-tests --env env.json
dhis2-lab destroy "$vm" --yes
```

---

## 6. External access later

### 6.1 Options

| Option | How it works | DHIS2 settings | LAN access by IP | Notes |
|---|---|---|---|---|
| Router port forward with Let's Encrypt | Forward public ports 80 and 443 to the VM's IP, and point a DNS record at your public IP. | `fqdn` and `email` | **Stops working**, because nginx and OpenResty reject requests by IP once every instance has an FQDN. Use the FQDN on your LAN too (split DNS or hairpin NAT). | A real public certificate, renewed automatically |
| Cloudflare named tunnel (your choice) | `cloudflared` runs inside the VM and connects out to Cloudflare, so no inbound ports are needed. | `server_base_url=https://<public-name>/<instance>`, with `fqdn` left empty | Keeps working | The tunnel points only at the web server (the proxy container), never at Tomcat or PostgreSQL. A path rule publishes only `/<instance>`. TLS ends at Cloudflare, and `cloudflared` reaches the proxy over HTTPS without verifying its self-signed certificate. |
| Cloudflare quick tunnel | `cloudflared tunnel --url …` gives a random `trycloudflare.com` address. No account is needed. | None, or a temporary `server_base_url` | Keeps working | For short ad hoc tests; the address changes each time. |
| Tailscale Funnel or similar | Works like the Cloudflare tunnel | `server_base_url` | Keeps working | |

### 6.2 `dhis2-stack expose`

| Command | What it does |
|---|---|
| `expose cloudflare --token … --hostname …` | Installs `cloudflared` in the VM as a service, using your tunnel's token. Prints the public hostname settings to enter in Cloudflare's dashboard: the proxy container's HTTPS address as the service, a path rule for `/<instance>` only, and No TLS Verify. Sets `server_base_url` and re-applies the playbook. |
| `expose router --fqdn … --email …` | Sets the FQDN and Let's Encrypt, prints a port-forwarding checklist and warns that LAN access by IP will stop. |
| `expose quick [--hours 4]` | Starts a quick tunnel that stops itself. |
| `expose off` | Reverses whichever is active. |

### 6.3 Guardrails

- **Admin password.** `expose` refuses while `admin`/`district` still logs in (checked through the API), and offers to set a new password.
- **Monitoring pages.** The tunnel settings that `expose` gives you publish only `/<instance>`, so Glowroot, Munin, Grafana and PostgreSQL stay private. A router forward publishes the whole site, so the command makes sure Munin has a generated password and warns that Glowroot is exposed. Upstream's WireGuard lockdown can restrict the monitoring pages to VPN users.
- **PostgreSQL.** It's never published beyond your LAN, and `db access` refuses an allowed subnet of `0.0.0.0/0`.
- **One tunnel per VM.** Every connector on a tunnel receives some of its traffic, so each VM needs its own tunnel and token. Templates and clones never inherit an active tunnel.

---

## 7. Staying current with upstream

### 7.1 Principles

1. **Never modify upstream files.** The wrapper's extras (database access and the lab certificate) are separate steps that run after `dhis2.yml`. They only touch files upstream doesn't manage, or blocks with their own markers.
2. **Use release tags.** The toolkit is a git checkout of a release tag at `/opt/dhis2-server-tools` in each VM.
3. **Generate upstream-format files from one model.** `/etc/dhis2-stack/stack.yml` ([Appendix A](#appendix-a-example-stackyml)) is the single source of truth. From it, the wrapper writes:
   - `deploy/inventory/hosts`, from the checked-out tag's `hosts.template`, keeping every default and comment ([Appendix B](#appendix-b-example-rendered-inventory))
   - `host_vars/<host>/10-dhis2-stack.yml`, for memory settings and generated passwords
4. **Keep your overrides separate.** The wrapper never touches `host_vars/<host>/90-local.yml` or `group_vars/all/90-local.yml`.
5. **Show what's new.** Each update shows upstream's release notes and the changes to `hosts.template`.

### 7.2 Channels

`compat/versions.env` in this repo holds `TESTED_TOOLKIT_TAG` (currently `v1.15.1`), `MIN_TOOLKIT_TAG`, `ENGINE_REF` and `TESTED_PVE` (currently 9.3).

| Channel | Behaviour |
|---|---|
| `tested` (default) | Uses `TESTED_TOOLKIT_TAG`, the newest upstream release our CI has validated |
| `latest` | Uses the newest upstream release, with a warning |
| `pinned` | Stays on a release you choose |

### 7.3 What gets updated where

| Component | New VMs | Golden templates | Long-lived VMs |
|---|---|---|---|
| dhis2-server-tools | The tested release at build time | Rebuilt with `dhis2-lab template refresh` | `dhis2-lab update <vm>` |
| DHIS2 patch release | The latest patch of the chosen version at build time | Rebuilt with `template refresh` | `dhis2-stack instance upgrade`, or upstream's `dhis2_auto_upgrade` |
| Ubuntu packages | Upgraded during the build | Rebuilt with `template refresh` | Upstream's unattended upgrades, in the VM and its containers |
| `dhis2-stack` | The latest release at build time | Rebuilt with `template refresh` | Included in `update` |
| Cloud image | Cached on the host; `--refresh-image` downloads it again | Rebuilt with `template refresh` | Not applicable |
| community-scripts engine | The pinned `ENGINE_REF` | Not applicable | Not applicable (host side only) |

Test VMs are short-lived, so most of your environments stay current simply because they're new.

### 7.4 Updating a long-lived VM

`dhis2-lab update <vm>`:

1. **Checks first** that the VM is running, the guest agent answers and there's enough disk space. It then takes a fresh database dump with upstream's `dhis2-backup`.
2. **Takes a snapshot** named `pre-update-<tag>`. On storage without snapshots, it offers a Proxmox backup (vzdump) instead, and keeps the database dump from step 1.
3. **Runs `dhis2-stack update` inside the VM.** This updates the wrapper, checks out the new tag and runs `ansible-galaxy collection install community.general --upgrade`, as `deploy.sh` does. It can preview the changes with `--check --diff`. It then applies them in a `systemd-run` unit that survives disconnects, logging to `/var/log/dhis2-stack/`.
4. **Runs health checks** (the acceptance checks in [§10](#10-testing-strategy)).
5. **Offers to roll back** to the snapshot, or to restore the backup, if anything fails. `--auto-rollback` rolls back to the snapshot without asking.
6. **Keeps or deletes the snapshot or backup**, as you choose.

Inside the VM, `update` is a shortcut for `dhis2-stack update`, as in community-script containers. A VM can't snapshot itself, so it prints the host command that would.

### 7.5 Canary CI

A scheduled workflow in this repo:

1. **Polls** daily for new upstream releases and new Proxmox VE releases.
2. **Checks for breaking changes:**
   - the inventory groups and `[all:vars]` keys in `hosts.template`
   - the playbook tags the wrapper uses (`deploy-war`, `create-instance`, `postgresql-conf` and `backup-script`)
   - the helper scripts it wraps
   - `force: false` on the static proxy `default.conf` (needed for the lab CA)
   - the `NAT configuration` marker
   - how `server_base_url` is handled
3. **Validates golden inventories** with `ansible-playbook dhis2.yml --syntax-check` and `--list-tags`.
4. **Builds for real** on a self-hosted runner, a nested PVE VM on the latest release. Each new upstream release gets a fresh build and an upgrade from the previous tested release, and the full scenario matrix runs weekly.
5. **Promotes or reports.** If everything passes, a bot opens a PR that bumps `TESTED_TOOLKIT_TAG`. If anything fails, it opens an issue, and users stay on the last tested release.

### 7.6 Engine pin and new Proxmox releases

- **Pinned engine.** The script loads the engine at the `ENGINE_REF` commit rather than `main`.
- **Version gate.** The engine's `pve_check` refuses PVE releases newer than it knows (9.3 today). Because you follow the latest Proxmox, the script replaces it with its own check. That check accepts what the engine accepts, plus newer 9.x releases, with a warning until CI has tested them. A new major release (10.x) is refused until tested.
- **Keeping up.** When CI sees a new PVE release, it runs the fresh-build scenario on it, then bumps `TESTED_PVE` and, if needed, `ENGINE_REF`.

---

## 8. User experience

### 8.1 Creating a VM

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/dhis2-proxmox/main/vm/dhis2-vm.sh)"
```

1. The banner appears, followed by a one-time notice that this isn't an official community-scripts repository.
2. You choose Default or Advanced, as in other community scripts. **Default asks nothing more, except which storage to use when more than one can hold the VM's disks.** That menu shows each storage's type and free space, with the most free space preselected. Default uses the next free VMID, a DHCP address, the Lab size, the latest DHIS2, Sierra Leone data, LAN database access and a baseline.
3. The VM is created and boots in under a minute. The first time on a host, downloading the cloud image adds about 2 minutes.
4. DHIS2 is built inside the VM, with progress streamed to your console. That takes about 11 minutes with the demo data, or 16 with analytics. It's safe to close the console, and `dhis2-lab watch <vmid>` picks up the progress again.
5. A summary appears, with the address the VM got ([§8.3](#83-summary-example)).

Anything Default works out can be set on the one-liner instead, for example a static address and a VMID ([§8.6](#86-unattended-creation)):

```bash
var_dhis2_ip=192.168.1.161/24 VM_VMID=8190 bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/dhis2-proxmox/main/vm/dhis2-vm.sh)"
```

To skip the demo data, choose Advanced or start the one-liner with `var_dhis2_seed=none`.

### 8.2 Advanced questions

| Question | Default |
|---|---|
| VMID | The next free ID |
| Name | `dhis2-<version>-<nn>`, for example `dhis2-43-01` |
| Address | DHCP, or a static address and prefix (the gateway and DNS default to the host's) |
| Bridge and VLAN | `vmbr0`, no VLAN |
| vCPU | 4 |
| RAM | 12 GB |
| Disk | 80 GB |
| Storage | The storage menu, with the most free space preselected |
| DHIS2 version | The latest supported (2.43 today), listed live from releases.dhis2.org |
| Instances | One, named `dhis`. You can add more, each with its own version. |
| Seed data | Sierra Leone demo (or none, Climate, or your own dump) |
| Analytics after loading data | No |
| Database access | An `integration` role with DHIS2's own rights, from your LAN (or read-only, read-write or off) |
| Proxy | nginx (or apache2, or OpenResty) |
| Server monitoring | Munin (or Grafana with Prometheus and Loki, or none) |
| Application monitoring | Glowroot (or none) |
| HTTPS | Self-signed, or the lab CA once you've created it |
| Baseline | Yes: a VM snapshot without RAM where the storage supports it, otherwise a database baseline |
| Expiry | None (for example `7d`) |
| Toolkit channel | `tested` |
| Profile | `lab`. `production` turns on autostart, protection and a backup job, and turns off database access. |
| Upstream extras | Off: CrowdSec (needs OpenResty), alerting, WireGuard, S3 backups and Apache Doris |

### 8.3 Summary example

```text
 ✔ DHIS2 VM ready: dhis2-43-01 (VMID 8101) at 192.168.10.201

   Address      DHCP lease on vmbr0, MAC BC:24:11:5E:01:9A (reserve it to keep this address)
   DHIS2        https://192.168.10.201/dhis           admin / district
   API          https://192.168.10.201/dhis/api
   PostgreSQL   host=192.168.10.201 port=5432 dbname=dhis user=integration sslmode=require
   Glowroot     https://192.168.10.201/dhis-glowroot
   Munin        https://192.168.10.201/munin
   Passwords    dhis2-lab info 8101 --secrets
   Data         Sierra Leone demo 2.43.3
   Reset        dhis2-lab reset 8101          (snapshot "baseline")
   Remove       dhis2-lab destroy 8101
```

### 8.4 On the Proxmox host: `dhis2-lab`

Run it as a menu through a one-liner, or install it with `dhis2-lab install` and use it as a command. It finds DHIS2 VMs and templates by their tags and keeps no database of its own.

| Command | What it does |
|---|---|
| `create [options]` | The same as the one-liner, with options instead of questions |
| `list` | Shows VMs and templates with their ID, name, IP, versions, toolkit release, state, age and expiry |
| `info <vm> [--json] [--secrets]` | Shows URLs, credentials and database details |
| `watch <vm>` and `wait <vm> --ready` | Follow a build, or wait until the VM is ready |
| `snapshot <vm> [name] [--with-ram]` | Takes a snapshot |
| `reset <vm> [name]` | Rolls back (to `baseline` by default) and starts the VM |
| `clone <template or vm> [--ip …] [--name …] [--expires …] [--snapshot …] [--quiet]` | Makes a linked clone of a template, or a full copy of a VM |
| `template create`, `template refresh`, `template list` and `template prune` | Manage golden templates |
| `update <vm> [--auto-rollback]` | Updates a long-lived VM safely ([§7.4](#74-updating-a-long-lived-vm)) |
| `destroy <vm…> [--yes]` | Removes VMs completely |
| `prune [--expired] [--older-than 14d] [--stopped]` | Tidies up in bulk |
| `lab-ca init` and `lab-ca export` | Manage the lab certificate authority for trusted HTTPS |
| `backup-job <vm>` | Creates a Proxmox backup job for a long-lived VM |
| `cache clear` | Removes cached cloud images and demo databases |
| `install` | Installs `dhis2-lab` as a command on the host |

### 8.5 Inside a VM: `dhis2-stack`

| Command | What it does |
|---|---|
| `update` (shortcut) or `dhis2-stack update` | Updates the wrapper and toolkit, then re-applies |
| `status` | Shows services, versions, the certificate, the last backup and database access |
| `info [--json] [--secrets]` | Shows URLs, credentials and database details |
| `deploy [--tags …] [--limit …] [--check]` | Runs upstream's playbook, with logging |
| `instance add`, `instance remove` and `instance upgrade` | Manage DHIS2 instances. Upgrades follow upstream's rules. |
| `seed <instance> <source> [--analytics]` | Loads demo data or your own dump |
| `db access on` or `off` `[--owner, --write or --read] [--cidr …]` | Opens or closes PostgreSQL to the LAN (owner rights by default) |
| `db baseline save` or `reset` `<instance>` | Saves or restores a database-level baseline |
| `api token` | Creates a DHIS2 Personal Access Token |
| `retune` | Recalculates memory settings after a resize |
| `expose …` | Manages external access ([§6](#6-external-access-later)) |
| `backup now`, `backup list` and `restore` | Run upstream's `dhis2-backup` and `dhis2-restoredb` |
| `logs <instance>` | Runs upstream's `dhis2-logview` |
| `rotate-secrets` | Sets new database, Munin and wrapper passwords (for clones used in production) |

### 8.6 Unattended creation

Every question has a variable, so a run that asks nothing at all is still a one-liner:

```bash
VM_UNATTENDED=1 VM_HOSTNAME=dhis2-43-ci VM_STORAGE=local-lvm \
var_dhis2_version=2.43 var_dhis2_seed=sierra-leone \
var_dhis2_ip=192.168.10.215/24 var_dhis2_expires=1d \
bash -c "$(curl -fsSL https://raw.githubusercontent.com/<you>/dhis2-proxmox/main/vm/dhis2-vm.sh)"
```

| Variable | Default | What it sets |
|---|---|---|
| `VM_UNATTENDED=1` | Off | Skips every question, including the storage menu |
| `VM_VMID` | The next free ID | The VMID |
| `VM_HOSTNAME` | `dhis2-<version>-<nn>` | The name |
| `VM_STORAGE` | The menu; unattended, the storage with the most free space | Where the VM's disks go |
| `VM_BRIDGE` and `VM_VLAN` | `vmbr0`, no VLAN | The network |
| `VM_CORES`, `VM_RAM` (in MiB) and `VM_DISK_SIZE` | 4, 12288 and 80G | The size |
| `var_dhis2_ip` | `dhcp` | A static address, such as `192.168.10.215/24` |
| `var_dhis2_gw` and `var_dhis2_dns` | The host's | The gateway and DNS servers for a static address |
| `var_dhis2_ip_pool` | None | A range to take the first free static address from |
| `var_dhis2_version` | The latest supported | The DHIS2 version |
| `var_dhis2_seed` | `sierra-leone` | The demo data, or `none` |
| `var_dhis2_expires` | None | An expiry, such as `1d` |
| `CLOUDINIT_SSH_KEYS` | The host's `/root/.ssh/authorized_keys` | A file of SSH public keys for the VM |

Variables exported in the host's shell profile apply to every run, which suits settings you always want, such as `var_dhis2_ip_pool`.

---

## 9. Implementation plan

Estimates assume one experienced bash, Ansible and Proxmox developer. Each phase lists its exit criteria.

### Phase 0: Prove the appliance VM on PVE 9.3 (3 to 4 days)

| # | Task |
|---|---|
| 0.1 | **Build by hand.** Create an Ubuntu 24.04 cloud-image VM: q35 with OVMF, CPU type `host`, 4 vCPU, 12 GB RAM, an 80 GB disk, a static IP and `--ciupgrade 0`. Enable ufw, check out toolkit v1.15.1, write `hosts` from the template and run `deploy.sh` unmodified. Record how long each stage takes. |
| 0.2 | **Check the result** from the LAN: the `/dhis` login page, the API, Glowroot and Munin. Re-run to check idempotence, and add a 2.41 instance to check mixed versions. |
| 0.3 | **Work out database access:** a DNAT block with its own marker, a ufw rule in the postgres container, a `hostssl` line in `pg_hba.conf` for the LAN subnet, and an `integration` role that's a member of the instance's owner role and acts as it. Connect with `psql` from the LAN, create a table and check that DHIS2's user owns it. Then confirm that another `deploy.sh` run leaves it all working. |
| 0.4 | **Load demo data.** Restore Sierra Leone 2.43.3 with `dhis2-restoredb`, and work out the `.filestore` format and where its contents go. Time the restore and an analytics run. |
| 0.5 | **Test resets.** Take snapshots with and without RAM on LVM-thin, and on ZFS if available. Measure the rollback time and how long until DHIS2 answers, and check the guest clock after a RAM rollback. On storage without snapshots, time a database baseline save and reset. |
| 0.6 | **Test templates and clones.** Seal a VM, convert it with `qm template` and make a linked clone with a new IP. Confirm the containers start and that the clone has a new SMBIOS UUID. Regenerate the SSH host keys and machine ID, re-create the LXD port forward and time how long until the clone is ready. Repeat with Proxmox's own Convert to template and Clone, with a full clone on storage without snapshots, and with a full clone from a snapshot. |
| 0.7 | **Try external access.** Run `cloudflared` inside the VM, first as a quick tunnel and then on a named test tunnel pointed at the proxy container with a `/dhis` path rule. Set `server_base_url` with `fqdn` empty, and confirm that LAN access by IP still works. |
| 0.8 | **Probe the engine** from your own repo: the pinned `COMMUNITY_SCRIPTS_CORE_URL`, static and DHCP addressing through `CLOUDINIT_*`, the engine's vCPU, RAM and disk prompts, `VM_UNATTENDED`, replacing `pve_check`, `vm_firstboot_unit` and following progress through the guest agent. |

- **Deliverable:** a spike report with timings and a go/no-go decision. The [spike kit](spike/README.md) runs these tasks on your host and writes the report (`spike/phase0.sh report`).
- **Exit criteria:** a seeded DHIS2 is reachable on the LAN at a static IP, `psql` from the LAN works with the `integration` role, and a reset and a clone have been demonstrated. None of this modifies upstream files.
- **Outcome:** all exit criteria met on PVE 9.3.1, and the verdict is go ([results](spike/RESULTS.md)).

### Phase 1: Foundations (3 to 4 days)

| # | Task |
|---|---|
| 1.1 | **Set up the repo:** the scaffold ([§14](#14-repository-layout)), an MIT licence (upstream is BSD-3-Clause and isn't vendored), README and CONTRIBUTING. CI runs shellcheck, shfmt, ruff, pytest and yamllint. |
| 1.2 | **Define `stack.yml`:** a JSON Schema, a loader, and validation messages that say how to fix each problem. |
| 1.3 | **Build the inventory renderer** in Python 3.12, using the standard library plus `python3-yaml`. Starting from the tag's `hosts.template`, it replaces `[instances]`, sets only the `[all:vars]` keys you chose and keeps everything else verbatim. It moves the internal network if it overlaps your LAN, writes `host_vars/<host>/10-dhis2-stack.yml` and never touches `90-local.yml`. Golden-file tests cover the last three upstream releases. |
| 1.4 | **Write the supporting modules,** with tests: memory sizing ([§4.3](#43-memory-inside-the-vm)), static address checks and range allocation ([§4.4](#44-networking-and-addresses)), storage ranking by free space ([§4.5](#45-storage)), name allocation, the DHIS2 version list and the demo database lookup. |
| 1.5 | **Create the `dhis2-stack` CLI skeleton:** `render`, `deploy`, `status` and `info`, logging to `/var/log/dhis2-stack/`. |

- **Exit criteria:** the tests pass, and rendered inventories pass `ansible-playbook --syntax-check` against v1.15.1.

### Phase 2: One-liner MVP with the testing essentials (6 to 8 days)

| # | Task |
|---|---|
| 2.1 | **Write `vm/dhis2-vm.sh`.** In order, it: <ul><li>loads the pinned engine and replaces `pve_check` ([§7.6](#76-engine-pin-and-new-proxmox-releases)).</li><li>runs the engine's Default or Advanced wizard. Default asks nothing more. Advanced uses the engine's standard VMID, vCPU, RAM, disk, bridge and VLAN prompts, then adds DHIS2's own: version, demo data, and a DHCP or static address.</li><li>works out the rest: the next free VMID (or `VM_VMID`), the name, and a DHCP address unless `var_dhis2_ip` or `var_dhis2_ip_pool` gives a static one, with the host's gateway and DNS.</li><li>shows the storage menu with the most free space preselected. The menu is skipped when there's only one storage, when `VM_STORAGE` is set, or in an unattended run, which takes the storage with the most free space. The script hands the choice to `vm_select_storage`, reports whether the storage supports snapshots, and warns when space is short.</li><li>downloads (or reuses) and verifies the cloud image.</li><li>adds the guest agent, `util-linux-extra` and base packages with `vm_customize`. The agent needs that package's `hwclock` to set the clock. It then uploads `stack.yml` and the first-boot script, and registers the script with `vm_firstboot_unit`.</li><li>creates the VM with its tags, pool, autostart setting and `--ciupgrade 0`, and sets its address and SSH keys. The engine turns `ciupgrade` back on and applies extra tags only in `set_description`, so the script resets `ciupgrade` after `vm_provision` and calls `_vm_apply_tags` (both verified in Phase 0). The guest agent gets `sync-time-on-resume=1`, so Proxmox corrects the clock after a RAM rollback.</li><li>starts the VM, follows progress through the guest agent, waits with `vm_wait_http` and prints the summary, with the address read back through the guest agent.</li></ul> |
| 2.2 | **Write the first-boot script,** which runs in the VM. It waits for the network, sets ufw to `limit 22` and enables it, installs the `dhis2-stack` release and checks out the toolkit tag. It then writes the inventory and runs `deploy.sh` from a systemd unit. The unit sets `USER` and the inventory is pre-written with mode 0600, because `deploy.sh` relies on both. It also waits for DHIS2 to answer, because upstream restarts Tomcat without waiting. It finishes with completion markers and a MOTD. The `limit` rule refuses a sixth new SSH connection within 30 seconds, so the first-boot script also lets the Proxmox host's address through ahead of it; otherwise `dhis2-lab` must reuse connections or use the guest agent (found in Phase 0). |
| 2.3 | **Load data:** Sierra Leone, Climate or your own dump by URL, through `dhis2-restoredb`, plus the `.filestore` (unpacked into `/opt/dhis2/files`, owned by `tomcat`). A restore drops the `integration` role's per-database setting along with the database, so it's re-applied afterwards. |
| 2.4 | **Open the database:** `db access on` and `off`, as a step the wrapper owns. It sets up the container ufw rule, the `pg_hba` line and the `integration` role, with owner rights by default. It forwards port 5432 from the LAN with an extra port on upstream's LXD forward, limited by ufw route rules. Phase 0 showed that this port survives `deploy.sh`. Re-identification copies every port of the forward to a clone's new address, although Phase 0 only saw it move ports 80 and 443. Upstream's DNAT recipe also works, and stays the fallback. |
| 2.5 | **Report:** `status`, `info --json` and `logs`, plus a baseline (snapshot or database) when requested. |

- **Exit criteria:**
  - The one-liner without variables produces a seeded DHIS2 VM that's reachable on the LAN through the API and PostgreSQL. With several storages it asks only which storage to use, and otherwise it asks nothing.
  - An unattended run with variables asks nothing at all.
  - Re-running `dhis2-stack deploy` succeeds and database access keeps working.
  - Closing the console mid-build doesn't break anything.

### Phase 3: Lab lifecycle (4 to 6 days)

| # | Task |
|---|---|
| 3.1 | **Write `tools/dhis2-lab.sh`**, usable as a menu or an installed command: `list`, `info`, `watch`, `wait`, `snapshot`, `reset`, `destroy`, `prune` and expiry tags. After a RAM rollback, `reset` checks the guest clock through the guest agent, and restarts `systemd-timesyncd` if Proxmox's sync didn't correct it. |
| 3.2 | **Add the database baseline:** `db baseline save` and `reset`, used automatically for resets on storage without snapshots. A reset re-applies the `integration` role's per-database setting, which the copy drops. |
| 3.3 | **Manage instances:** `instance add`, `remove` and `upgrade`, following upstream's rules. |
| 3.4 | **Add the extras:** `api token`, and loading your own dump from a file on the PVE host, copied over SSH with the lab key. |

- **Exit criteria:**
  - The full cycle passes: create, load data, take a baseline, change data through the API, reset, verify and destroy.
  - `prune` removes expired VMs and leaves nothing behind.

### Phase 4: Fast environments (3 to 5 days)

| # | Task |
|---|---|
| 4.1 | **Golden templates:** `template create` (seal and convert), `refresh`, `list` and `prune`, plus docs for making templates with Proxmox's own tools. |
| 4.2 | **Clones:** `clone` for templates (linked where the storage allows, otherwise full) and VMs (full, optionally from a snapshot). Re-identification on first boot also covers clones made with Proxmox's Clone ([§5.2](#52-creating-environments)). |
| 4.3 | **Lab CA:** `lab-ca init` and `export`, a certificate for each VM, and installation for nginx and OpenResty. |
| 4.4 | **Optional caches** on the host for the cloud image and demo databases, to cut download time. |

- **Exit criteria:**
  - A clone from a template is ready within the time measured in Phase 0.
  - Once the lab CA is trusted, `curl` verifies HTTPS without `-k`.

### Phase 5: Updates and operations (4 to 6 days)

| # | Task |
|---|---|
| 5.1 | **In-VM updates:** `dhis2-stack update` with channels, release notes, the `hosts.template` diff, pre-flight checks and rollback to the previous tag. |
| 5.2 | **Host-driven updates:** `dhis2-lab update` with a snapshot (or a backup on storage without snapshots), health checks and optional automatic rollback ([§7.4](#74-updating-a-long-lived-vm)). |
| 5.3 | **Backups:** the `backup-job` helper for long-lived VMs. |
| 5.4 | **Canary CI** on a self-hosted runner (a nested PVE VM on the latest release), with the promotion bot and the Proxmox release watcher ([§7.5](#75-canary-ci), [§7.6](#76-engine-pin-and-new-proxmox-releases)). |

- **Exit criteria:**
  - Updating a seeded VM from the previous tested release to the current one succeeds, and a forced failure rolls back cleanly.
  - The canary promotes a new upstream release.

### Phase 6: External access and production profile (3 to 5 days)

| # | Task |
|---|---|
| 6.1 | **`dhis2-stack expose`:** `cloudflared` inside the VM for named and quick tunnels, pointed at the proxy, plus router forwarding with Let's Encrypt and `expose off` ([§6](#6-external-access-later)). |
| 6.2 | **Guardrails** ([§6.3](#63-guardrails)) and `rotate-secrets`. |
| 6.3 | **Production profile:** autostart, deletion protection, a backup job and no database access by default. LXD snap refreshes are scheduled or held, and Ansible Vault is optional. |

- **Exit criteria:**
  - A tunnel publishes only `/<instance>`, and LAN access by IP keeps working.
  - `expose` refuses while the default admin password works.
  - A production-profile build passes the acceptance checks.

### Phase 7: Optional extras

- **Publish** versioned releases with release-please, plus docs and a post on the DHIS2 Community of Practice.
- **Revisit the native container design** ([Appendix C](#appendix-c-deferred-native-lxc-design)) if production needs separate Proxmox resources, backups or HA for each component.
- **Consider submitting** a plain DHIS2 VM script to community-scripts DevScripts.

---

## 10. Testing strategy

| Layer | Tooling | What it covers |
|---|---|---|
| Unit | pytest and bats | The renderer (golden files for each upstream release), memory sizing, IP and VMID allocation, and the version and demo database lookups |
| Static | shellcheck, shfmt, ruff and yamllint | All scripts |
| Contract | `ansible-inventory --graph`, and `ansible-playbook --syntax-check` and `--list-tags` | Rendered inventories against each upstream release. Detects renamed tags or groups. |
| Integration | A self-hosted runner: a nested PVE VM on the latest release | The scenario matrix below |
| Upgrade | Same | Toolkit N-1 to N, DHIS2 patch and major upgrades, and the wrapper's self-update |
| Resilience | Same | The console closed mid-build, the VM rebooted mid-build (the first-boot unit retries) and a re-run after a failure |

**Scenario matrix**

| # | Scenario | When it runs |
|---|---|---|
| S1 | Default build: nginx, Munin, Glowroot, self-signed TLS, 2.43 with Sierra Leone data, LAN database access and a DHCP address | Every PR that touches the VM script, the first-boot script or `dhis2-stack` |
| S2 | Lab cycle: S1, then a baseline, a data change through the API, a reset (with and without RAM) and a check, including the guest clock after the RAM rollback. Also a database baseline reset. | Every PR that touches lab features |
| S3 | Several versions in one VM: 2.41 and 2.43 | Each upstream release |
| S4 | Template, then a linked clone with a new IP, passing the acceptance checks. Also a clone made with Proxmox's own Clone, and a full clone from a snapshot. | Weekly, and PRs that touch cloning |
| S5 | OpenResty with CrowdSec, Grafana with Loki, and alerting | Each upstream release |
| S6 | Toolkit update from the previous tested release on a seeded VM, including a forced-failure rollback | Each upstream release |
| S7 | External access: `cloudflared` in the VM with a quick tunnel and `server_base_url` | Weekly, or by hand |
| S8 | Teardown: `destroy` and `prune` leave no disks, snapshots or job entries | Every PR that touches `dhis2-lab` |
| S9 | Storage without snapshots: a build, a database baseline reset and a full clone from a template | Weekly |
| S10 | A build without demo data (`var_dhis2_seed=none`) and with a static address (`var_dhis2_ip`). Also an unattended run on a host with several storages, which takes the one with the most free space. | Weekly |

**Acceptance checks**

| Check | Expected result |
|---|---|
| `https://<ip>/<instance>/` | Redirects to the DHIS2 login page, which returns 200 |
| `GET /<instance>/api/system/info` as admin | Shows the expected version |
| `psql "host=<ip> dbname=<instance> user=integration sslmode=require" -c 'select count(*) from organisationunit'` | More than 0 when Sierra Leone data is loaded |
| `create table` as `integration` | Succeeds, and DHIS2's user owns the new table (refused when access is read-only) |
| `/<instance>-glowroot/` | Reachable |
| `/munin/` | 401 without credentials, 200 with them |
| `dhis2-backup` | Produces a non-trivial dump |
| After `reset` | Changes made after the baseline are gone |
| After `destroy` | No disks, snapshots or backup-job entries remain for the VMID. Count only volumes named for it, because `pvesm list --vmid` also lists files that belong to no VM, such as snippets. |

Also record whether a second run changes anything. Track this, but don't fail the build on it, because upstream may not be fully idempotent.

---

## 11. Effort

| Phase | Estimate | Cumulative | Outcome |
|---|---|---|---|
| 0. Prove it | 3 to 4 days | About 1 week | Timings and a go/no-go decision |
| 1. Foundations | 3 to 4 days | About 1.5 weeks | Renderer, CLI core and CI |
| 2. One-liner MVP | 6 to 8 days | **About 3 weeks** | **A seeded DHIS2 VM with API and database access** |
| 3. Lab lifecycle | 4 to 6 days | About 4 weeks | Resets, destroy and prune |
| 4. Fast environments | 3 to 5 days | **About 5 weeks** | **Templates, clones and trusted HTTPS** |
| 5. Updates and operations | 4 to 6 days | About 6 weeks | Safe updates and canary CI |
| 6. External access and production | 3 to 5 days | About 7 weeks | Tunnels, guardrails and a production profile |
| 7. Optional extras | | | Publishing and the native design |

If you work on this part-time, expect it to take proportionally longer. If fast clones matter more to you than `prune` and the database baseline, Phase 4 can start as soon as `dhis2-lab`'s basic commands exist (task 3.1).

---

## 12. Risks and mitigations

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Fresh builds are slow (downloads, the first DHIS2 start and data loading) | Low | Medium | Phase 0 measured about 12 minutes with demo data. Golden templates and clones (about a minute), snapshot resets and host-side caches make it faster still. |
| Several lab VMs exhaust the host's RAM or disk | Medium | Medium | Size presets, autostart off, expiry and `prune`, thin disks and KSM. A Lab VM used about 4 GB of its 12 GB in Phase 0, so smaller sizes in Advanced suit hosts short of RAM. |
| IP address conflicts | Low | Medium | DHCP by default. A static address or range given on the one-liner is checked against every guest config, ping and ARP. |
| Some storage can't snapshot or make linked clones | Certain, on some of your storage | Medium | Detected for each VM. Resets use the database baseline, and clones are full copies. |
| Clones share secrets, the certificate and DHIS2's system ID | Certain, by design | Low for testing | Build production VMs fresh, or run `rotate-secrets`. |
| A lab VM is exposed with default credentials | Medium | High | The `expose` guardrails. PostgreSQL is never published beyond the LAN. |
| Tests damage a database through the LAN role, which has owner rights | Medium | Low for testing | Baselines and resets. Read-only access is one option away, and the role only works from your LAN. |
| A changing DHCP address breaks integration configs | Medium, as DHCP is the default | Low | Pass a static address or range on the one-liner, or reserve the lease. `dhis2-lab info` always shows the current address, and the VM re-creates its port forward at boot. |
| A clone or second VM joins an existing tunnel | Low | Medium | Clones never inherit a tunnel, and each VM needs its own tunnel and token. |
| Upstream LXD-mode changes break the wrapper's extras | Low to medium | Medium | Canary checks, the *tested* channel and small, separate extras |
| Engine changes, or its PVE version gate, block runs | Medium | Medium | A pinned engine, the script's own version check and CI on the latest PVE |
| The demo database layout or availability changes | Low | Low | Lookup through the published index, with fallbacks. Your own dumps always work. |
| RAM snapshots use a lot of storage | Medium | Low | Baselines are taken without RAM unless you ask for it. |
| Data loss on long-lived VMs | Low | High | Pre-update snapshots or backups, upstream's daily dumps and a Proxmox backup job |
| Licensing | Low | Low | The wrapper is MIT, upstream (BSD-3-Clause) is consumed rather than vendored, and the engine is MIT. |

---

## 13. Decisions

All decisions are made, and [§1](#your-decisions) lists them. Nothing is open. These defaults came from my suggestions, and each is easy to change:

| Default | Value | How to change it |
|---|---|---|
| Address | DHCP | `var_dhis2_ip`, `var_dhis2_ip_pool`, or Advanced |
| VMID | The next free ID | `VM_VMID`, or Advanced |
| Storage | The storage menu, with the most free space preselected | `VM_STORAGE`, or another choice in the menu |
| Size | 4 vCPU, 12 GB RAM and an 80 GB disk | Advanced, or `VM_CORES`, `VM_RAM` and `VM_DISK_SIZE` |
| Demo data | Sierra Leone | Advanced, or `var_dhis2_seed` |
| Database role rights | The same as DHIS2's own user | Advanced, or `dhis2-stack db access on --read` or `--write` |
| Baseline | A VM snapshot without RAM where supported, otherwise a database baseline | Advanced, or `dhis2-lab snapshot <vm> --with-ram` |
| Template strategy | One golden template per DHIS2 version, with Sierra Leone data and analytics | `dhis2-lab template create`, or Proxmox's own Convert to template |
| Trusted HTTPS | Off | `dhis2-lab lab-ca init` |
| Tunnel | `cloudflared` inside the VM, pointed at the web server | `dhis2-stack expose` |

---

## 14. Repository layout

```text
dhis2-proxmox/
├── vm/
│   └── dhis2-vm.sh              # host: creates a DHIS2 VM (engine wizard, cloud image, first boot)
├── tools/
│   └── dhis2-lab.sh             # host: list, info, snapshot/reset, clone, templates, update, destroy, prune
├── firstboot/
│   ├── dhis2-firstboot.sh       # VM, first boot: toolkit checkout, inventory, deploy.sh, data, database access
│   └── dhis2-reidentify.sh      # VM, every boot: detects clones, re-creates the port forward, turns tunnels off
├── overlay/                     # installed in the VM at /opt/dhis2-stack
│   ├── bin/dhis2-stack
│   ├── dhis2_stack/             # Python: cli, renderer, sizing, seed, db access, info, expose
│   └── extras/                  # wrapper-owned steps run after dhis2.yml (database access, lab certificate)
├── compat/
│   └── versions.env             # TESTED_TOOLKIT_TAG, MIN_TOOLKIT_TAG, ENGINE_REF, TESTED_PVE
├── spike/                       # Phase 0 kit: phase0.sh, its in-VM helpers, the engine probe and RESULTS.md
├── tests/                       # unit, golden inventories, scenarios
├── docs/                        # usage, testing workflow, external access, troubleshooting
└── .github/workflows/           # lint, unit, contract, canary, integration
```

The scripts fetch this repo's files from its raw GitHub URL themselves. They never use the engine's path resolver, which maps folders such as `vm/` and `lib/` to the engine's own repository.

---

## 15. References

**dhis2-server-tools (v1.15.1)**

- [Repository](https://github.com/dhis2/dhis2-server-tools) and [release v1.15.1](https://github.com/dhis2/dhis2-server-tools/releases/tag/v1.15.1)
- [`deploy/deploy.sh`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/deploy.sh) and [`deploy/dhis2.yml`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/dhis2.yml)
- [`deploy/inventory/hosts.template`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/inventory/hosts.template)
- [`roles/pre-install/tasks/firewall.yml`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/roles/pre-install/tasks/firewall.yml) (LXD port forward and the `NAT configuration` marker)
- [`filter_plugins/custom_filters.py`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/filter_plugins/custom_filters.py) (version matrix)
- [`templates/nginx/site.j2`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/roles/create-instance/templates/nginx/site.j2) and [`templates/dhis.conf.j2`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/deploy/roles/create-instance/templates/dhis.conf.j2) (FQDN behaviour and `server_base_url`)
- How-tos: [exposing a container port](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/docs/how-to/expose-container-port.md) and [backup and restore](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/docs/how-to/db-backup-and-restore.md)
- [`.gitignore`](https://github.com/dhis2/dhis2-server-tools/blob/v1.15.1/.gitignore) and upstream's procedures in [`.agents/skills/`](https://github.com/dhis2/dhis2-server-tools/tree/v1.15.1/.agents/skills)

**community-scripts**

- Engine docs: [`loading.md`](https://github.com/community-scripts/core/blob/main/docs/loading.md), [`vm.md`](https://github.com/community-scripts/core/blob/main/docs/vm.md), [`backends.md`](https://github.com/community-scripts/core/blob/main/docs/backends.md) and [`updates.md`](https://github.com/community-scripts/core/blob/main/docs/updates.md)
- [`pve/vm-core.func`](https://github.com/community-scripts/core/blob/main/pve/vm-core.func) (VM helpers, unattended overrides and `pve_check`)
- Appliance VM template: [`vm/netbird-server.sh`](https://github.com/community-scripts/ProxmoxVE/blob/main/vm/netbird-server.sh)
- [ProxmoxVE CONTRIBUTING](https://github.com/community-scripts/ProxmoxVE/blob/main/CONTRIBUTING.md) and [DevScripts AGENTS.md](https://github.com/community-scripts/DevScripts/blob/main/AGENTS.md) (coding rules)

**Proxmox VE**

- [Roadmap and release history](https://pve.proxmox.com/wiki/Roadmap) (9.3 release notes)
- [`qm` manual](https://pve.proxmox.com/pve-docs/qm.1.html) (clone, snapshot, rollback, destroy and cloud-init options)

**DHIS2 and Cloudflare**

- [DHIS2 releases API](https://releases.dhis2.org/v1/versions/stable.json)
- [DHIS2 demo databases](https://databases.dhis2.org/) and their [index](https://databases.dhis2.org/static-list.json)
- [Cloudflare Tunnel configuration file](https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/configuration-file/) (ingress and path rules)

---

## Appendix A: example `stack.yml`

```yaml
# /etc/dhis2-stack/stack.yml (inside the VM): written by dhis2-vm.sh, edited with `dhis2-stack config edit`
profile: lab                     # lab | production
toolkit:
  channel: tested                # tested | latest | pinned
  version: v1.15.1               # current checkout (set by dhis2-stack)
vm:
  vmid: 8101
  name: dhis2-43-01
  ip: dhcp                       # or a static address, such as 192.168.10.201/24
  gateway: ""                    # static addresses only; defaults to the host's
  lan_cidr: 192.168.10.0/24      # who may reach PostgreSQL when database access is on
  memory_mb: 12288
lxd_network: 172.19.2.1/24       # upstream default; moved automatically if it overlaps your LAN
global:                          # mapped onto upstream [all:vars]; omitted keys keep upstream defaults
  timezone: Europe/London
  proxy: nginx
  server_monitoring: munin
  app_monitoring: glowroot
  postgresql_version: 16
  fqdn: ""
  email: ""
instances:
  - name: dhis
    dhis2_version: "2.43"
    seed: sierra-leone           # none | sierra-leone | climate | <url> | <path>
    analytics: false
    server_base_url: ""          # set by `dhis2-stack expose` when a tunnel publishes this instance
    vars: { proxy_rewrite: true } # any upstream per-instance variable
db_access:
  enabled: true
  role: integration
  mode: owner                    # owner | write | read
tls:
  mode: self-signed              # self-signed | lab-ca
tunnel:
  method: none                   # none | cloudflare | cloudflare-quick (cloudflared runs inside this VM)
extra_vars: {}                   # pass-through for any other upstream [all:vars] variable
```

## Appendix B: example rendered inventory

```ini
# Managed by dhis2-stack. Generated from dhis2-server-tools v1.15.1 hosts.template.
# Put manual overrides in host_vars/<host>/90-local.yml or group_vars/all/90-local.yml.
127.0.0.1

[web]
proxy  ansible_host=172.19.2.2  wireguard_ip=10.0.0.2

[databases]
postgres  ansible_host=172.19.2.20  wireguard_ip=10.0.0.3

[instances]
dhis  ansible_host=172.19.2.11  database_host=postgres  dhis2_version=2.43  proxy_rewrite=True

[apache_doris]

[monitoring]
monitor   ansible_host=172.19.2.30  wireguard_ip=10.0.0.5

[wireguard_hub]
wireguard  ansible_host=172.19.2.200  wireguard_ip=10.0.0.1

[backup_servers]
backup  ansible_host=172.19.2.100

[integration]

[all:vars]
fqdn=
email=
timezone=Europe/London
ansible_connection=lxd
postgresql_version=16
server_monitoring=munin
app_monitoring=glowroot
wireguard_enabled=false
lxd_network=172.19.2.1/24
# ...upstream's other LXD defaults (bridge, storage driver, guest OS) and all comments, unchanged...
proxy=nginx
TLS_TYPE=letsencrypt
crowdsec_enabled=false

[instances:vars]
database_host=postgres
create_db=yes
java_version=17
dhis2_version=2.43
dhis2_auto_upgrade=false
unattended_upgrades=yes
```

Notes on the rendered inventory:

- **TLS.** `TLS_TYPE=letsencrypt` is upstream's default. With `fqdn` empty, upstream uses a self-signed certificate instead.
- **Unused hosts.** The `wireguard` and `backup` hosts are upstream defaults. They're only created when WireGuard is turned on, or when upstream's separate `backup.yml` playbook runs.
- **Files written alongside** (for the Lab size):
  - `host_vars/dhis/10-dhis2-stack.yml`: `heap_memory_size: 3G`
  - `host_vars/postgres/10-dhis2-stack.yml`: `pg_shared_buffers: 2GB`, `pg_effective_cache_size: 4608MB`, `pg_maintenance_work_mem: 614MB`, `pg_work_mem: 16MB` and `pg_max_connections: "200"`
  - `host_vars/proxy/10-dhis2-stack.yml`: `munin_users` with a generated password

## Appendix C: deferred native LXC design

Revision 1 proposed this as the primary design ("Mode A"). It stays documented here in case production needs it later.

- **Design.** A controller container plus one unprivileged Ubuntu 24.04 container for each component: proxy, PostgreSQL, monitoring and each DHIS2 instance. Upstream runs against them in its SSH mode.
- **Advantages.** Each component gets its own Proxmox CPU, RAM, disk, backups and snapshots.
- **Gaps.** About 90% of upstream's features:
  - CrowdSec, upstream's `integration` role (unrelated to this plan's `integration` database role) and proxy protocol aren't available, because upstream only supports them in LXD mode.
  - OS rebuilds for 2.42+ upgrades, the LXD helper scripts, WireGuard and Apache Doris need workarounds.
- **Extra work.**
  - Memory sizing matters more, because inside Proxmox containers the JVM sizes itself from the host's RAM.
  - Upstream's SSH mode has no end-to-end CI, and every role enables ufw inside the unprivileged containers, which needs testing.
- **When to revisit.** If production needs separate resources, backups or HA for each component, or if upstream adds SSH-mode support for the missing features.
- **Effort if revisited.** About 3 to 4 weeks on top of this plan, reusing the renderer, CLI and CI.

