# Phase 0 results

**Verdict: go.** Upstream's unmodified LXD deployment runs well inside a Proxmox VM, and everything the plan depends on works:

- seeded DHIS2 on a static LAN address
- `psql` from the LAN with owner rights
- snapshot and database resets
- clones that re-identify themselves
- the community-scripts engine run from this repository

Builds, resets and clones were all faster than the plan assumed.

The main run was on 22 December 2026, with follow-up runs on 23 December:

- **Host:** Proxmox VE 9.3.1 (kernel 7.0.14), i9-12900H with 20 threads, 32 GB RAM, LVM-thin storage
- **VM:** Ubuntu 24.04.5 cloud image 20261215, q35 with OVMF, 4 vCPU, 12 GB RAM, 80 GB disk
- **Upstream:** dhis2-server-tools v1.15.1; DHIS2 2.43.3, plus 2.41.11 as a second instance
- **Engine:** community-scripts core at `1f3cda418c0d`
- **Kit:** [`phase0.sh`](README.md) at `86cba01`; `4fa102e` for the first follow-up run and `d6829ab` for the clock fix

The first report counted 86 PASS, 5 FAIL, 3 WARN, 36 INFO and 3 SKIP. The kit's own checks caused all five FAILs and one WARN ([below](#checks-that-were-wrong)).

The final report, after the follow-up runs, counted 99 PASS, 2 FAIL, 3 WARN, 41 INFO and 3 SKIP:

- **Left over from the first run:** the two FAILs and one WARN. They come from checks that have since been corrected but whose steps weren't run again.
- **Real findings:** the other two WARNs. One is the duplicated DNAT jump ([Database access](#database-access)). The other is the guest clock right after a RAM rollback with Proxmox's clock sync off, its default ([below](#guest-clock-after-a-ram-rollback)).

## Exit criteria

| Criterion ([PLAN.md §9](../PLAN.md#phase-0-prove-the-appliance-vm-on-pve-93-3-to-4-days)) | Met |
|---|---|
| A seeded DHIS2 answers on the LAN at a static IP | Yes |
| `psql` from the LAN works with the `integration` role | Yes |
| A reset has been demonstrated | Yes: snapshot without RAM, snapshot with RAM, and database baseline |
| A clone has been demonstrated | Yes: full copy, linked clone of a template, and full clone from a snapshot |
| No upstream files were modified | Yes, checked after every step |

## Timings

| What | The plan assumed | Measured |
|---|---|---|
| New VM, up to SSH | About 2 minutes | 21 to 27 s (create 4 to 7 s, boot 14 to 23 s), plus 1m43s to download the cloud image the first time. Cloud-init and the guest agent were done 58 s after start. |
| First `deploy.sh` run | | 9m29s to 9m36s, no failures. Slowest roles: create-instance 2m49s, proxy 1m48s, postgres 1m47s, monitoring 1m23s. |
| Fresh build until DHIS2 answers | 25 to 45 minutes | About 11 minutes: the create step (about 1 minute), then 9m41s from the toolkit checkout to DHIS2 answering |
| Demo data | | 1.5 minutes: download 27 s, `dhis2-restoredb` 33 s, DHIS2 answering 24 s later |
| Analytics tables | | 4m18s (131 tables) |
| `deploy.sh` re-run | | 2m05s to 2m10s with one instance, and 2m20s to 3m01s with two, with changed=0 on every host |
| Adding a second instance | 10 to 20 minutes | 5m21s |
| Reset: snapshot without RAM | "About one DHIS2 start (minutes)" | Snapshot 1 s; DHIS2 answered 56 s to 1m14s after the rollback started |
| Reset: snapshot with RAM | "Seconds to a minute" | Snapshot 8 to 28 s; DHIS2 answered 7 to 12 s after the rollback started |
| Reset: database baseline | "Grows with the database" | Save 5 to 11 s (1.8 GB); reset 4 to 6 s, DHIS2 answered after 36 to 37 s |
| Linked clone of a template | "A few minutes" | Created in 3 s; DHIS2 answered 57 s after start |
| Full copy of a stopped VM | Linked clone plus the disk copy | Copied in 49 s; DHIS2 answered 55 s after start |
| Full clone from a snapshot | | Copied in 1m09s; DHIS2 answered 59 s after start |
| Converting to a template | | 2 s |
| Engine probe VM, unattended | | 3m25s, including its first boot |

The toolkit checkout itself took 5 s. Upstream's `deploy.sh` installs Ansible itself, so that time is part of the `deploy.sh` run. DHIS2 answered 1 s after `deploy.sh` ended, and Tomcat reported a 53 s start-up.

Memory and disk use:

- After the first build, the VM used 3979 of 11893 MiB of RAM and 11 GB of disk.
- With two instances it used 5695 MiB, with 6198 MiB still available.
- The memory settings for 12 GB were a 3G heap, `shared_buffers` 2GB and `effective_cache_size` 4608MB, as [PLAN.md §4.3](../PLAN.md#43-memory-inside-the-vm) predicts.

## What Phase 0 had to confirm

| Question ([PLAN.md §1](../PLAN.md#1-summary)) | Answer |
|---|---|
| How long a fresh build and a clone take | See [Timings](#timings): about 11 minutes for a fresh build, 12 with demo data, and about a minute for a clone. |
| Whether the PostgreSQL access rule survives upstream re-runs | Yes, for both ways of opening the port: the DNAT block, and an extra port on upstream's LXD forward ([Database access](#database-access)). Each was intact after a `deploy.sh` run (changed=0). |
| Whether clones re-identify cleanly | Yes, for all three kinds of clone. Each got a new SMBIOS UUID, machine ID and SSH host keys, its LXD forward moved to the new address, its containers ran, and `psql` worked. |
| Whether tables created through the LAN role belong to DHIS2's user | Yes. Sessions act as `dhis`, and a table created by `integration` is owned by `dhis`. Connections without SSL are refused. |
| The `.filestore` format | A tar.gz of DHIS2's file store folder, with `apps/` (installed apps) and `jobData/` at the top: 8286 files for Sierra Leone 2.43.3. Unpack it into `/opt/dhis2/files` in the instance container, owned by `tomcat`. |
| Whether `server_base_url` works without an FQDN | Yes. With `fqdn` empty, upstream writes `server.base.url` to `dhis.conf`, LAN logins by IP still end on the IP, and clearing it removes it again. |

## Findings that change later phases

### Guest clock after a RAM rollback

Right after a rollback with RAM, the clock was 6 to 11.5 s behind. A minute later it was 0.5 s off, because `systemd-timesyncd` had corrected it.

Proxmox can set the guest clock itself after such a rollback, through the guest agent (`agent: …,sync-time-on-resume=1`). This is off by default. In the first follow-up run, turning it on made no difference: the clock was still 9.7 s behind.

The cause is in the guest. Proxmox sends the guest agent's `guest-set-time` command. The agent in Ubuntu 24.04 (QEMU 8.2) refuses that command unless `/sbin/hwclock` exists, and leaves the clock alone. Ubuntu ships `hwclock` in `util-linux-extra`, which the cloud image doesn't include. Newer QEMU agents set the time before calling `hwclock`, so this applies to Ubuntu 24.04's agent.

**Confirmed fix:** in a fresh VM with `util-linux-extra` installed, the clock was 0.2 s from the host right after the rollback. `qm rollback` reported "synced guest clock via guest agent".

**Change:**

- Every VM gets `util-linux-extra` along with the guest agent, and `sync-time-on-resume=1` (Phase 2.1).
- `dhis2-lab reset` checks the clock after a RAM rollback, in case the sync fails (Phase 3.1).
- Phase 2's lab-cycle test (S2) checks the clock after a RAM rollback.

### Database access

Two ways of opening port 5432 to the LAN both worked, and neither changes upstream's files.

| | DNAT block in `/etc/ufw/before.rules` (upstream's how-to) | Extra port on upstream's LXD forward, limited by ufw route rules |
|---|---|---|
| Survives `deploy.sh` | Yes | Yes: port 5432 was still on the forward after a run with changed=0 |
| After an address change | Nothing to do, because the rule isn't tied to the VM's address | Re-identification copies every port of the old forward to the new address |
| Side effects | Each `ufw reload` adds another jump to the chain (harmless; the next `deploy.sh` run removes them) | None found |

**Change:** Phase 2.4 uses the LXD forward port. It uses the mechanism upstream already uses for ports 80 and 443, and it leaves `before.rules` alone. Upstream's DNAT recipe remains a proven fallback.

### Owner-rights setting

The `integration` role acts as `dhis` through `ALTER ROLE … IN DATABASE … SET role`. That setting is dropped with the database, so it's lost on every restore and baseline reset.

**Change:** loading data (Phase 2.3) and baseline resets (Phase 3.2) re-apply it.

### Demo data

Use the files for the exact patch version. The major-version aliases on databases.dhis2.org are small placeholder files.

### Community-scripts engine

Everything the plan needs from the engine worked from this repository:

- the version gate replacement (9.3 and 9.99 accepted, 10.0 refused)
- unattended size overrides
- DHCP addressing
- `vm_firstboot_unit`
- following progress through the guest agent

**Two workarounds, both verified:** the engine turns `ciupgrade` back on, so the script sets it to 0 after `vm_provision`. Extra tags are only applied by `set_description`, so the script calls `_vm_apply_tags`.

### Lessons from running the kit (for Phase 2)

- **SSH rate limit.** Upstream's recommended `ufw limit 22/tcp` refuses a sixth new SSH connection within 30 seconds, which breaks host-side tools. The first-boot script lets the Proxmox host's address through ahead of it.
- **Tomcat start.** Upstream restarts Tomcat without waiting for DHIS2. In Phase 0, DHIS2 answered within a second of `deploy.sh` ending, but nothing guarantees that, so wait for the API before reporting success.
- **DNS.** The VM gets the host's DNS servers unless you set others. Check the gateway and DNS from the host before creating the VM, and again from inside it.
- **Waiting for apt.** To tell whether apt is busy, look at the `apt-daily` services and at `apt`, `apt-get` and `dpkg` processes. The `unattended-upgrades` shutdown helper is always running, so it isn't a sign of activity.
- **Linked clones on LVM-thin.** The clone's volume name doesn't show its base; `lvs` shows the origin.
- **Teardown checks.** `pvesm list --vmid` also lists files that belong to no VM, such as snippets. Count only disk images named for the VMID.
- **Guest packages.** The guest agent needs `hwclock` (`util-linux-extra`) to set the clock ([above](#guest-clock-after-a-ram-rollback)).
- **Host RAM.** The test host had 7 to 9 GB of free RAM and 8 GB in swap, which limits how many 12 GB lab VMs can run at once. One instance used about 4 GB of its 12 GB before demo data. The 12 GB default stays, and smaller sizes are an Advanced choice.

## Checks that were wrong

| Check | What the first report said | Cause | Correction | Follow-up run |
|---|---|---|---|---|
| SSL in use | FAIL, empty | `pg_stat_ssl` hides a connection's details from roles without its privileges. The `integration` session runs as `dhis`, which can't see the `integration` login's row. | Asks `psql` about its own connection (`\conninfo`) | PASS, TLSv1.3 |
| Quick tunnel reaches the API, and login page through the tunnel | FAIL, FAIL | The new `trycloudflare.com` name was looked up before it existed, and the "no such name" answer was cached. The same tunnel returned the login page later in the run. | Reaches the tunnel through a Cloudflare edge address (`curl --resolve`), falling back to DNS, after cloudflared reports a registered connection | PASS after 10 s, and the login page returned 200 |
| VM 8191 destroyed, VM 8192 destroyed | FAIL, "left behind: vmstorage:snippets/docker-108-user-data.yaml" | `pvesm list --vmid` listed an unrelated snippet file | Counts only disk images named for the VMID | PASS for VMs 8190 and 8195, "no volumes left" (the 8191 and 8192 rows remain from the first run) |
| File resources found in the file store | WARN, 0 of 0 | The Sierra Leone database stores no file resources, so there was nothing to compare | Recorded as INFO, with the number of installed apps | Not run again (`seed`) |
| Toolkit checked out and inventory written | PASS, 15m04s | About 15 minutes of this was a kit bug that waited for apt to go idle. That bug was fixed in `5277712`. | None needed; the time isn't representative | 5 s in the fresh build on 23 December |

## Not tested yet

| What | How to test it |
|---|---|
| A full clone and a database baseline on storage without snapshots | Set `STORAGE_NOSNAP` in `phase0.env`, then run `./phase0.sh clone-test nosnap` |
| A named Cloudflare tunnel | Set `CF_TUNNEL_TOKEN` and `CF_PUBLIC_HOSTNAME`, then run `./phase0.sh tunnel-test` |
| The unofficial-source notice when the script runs from GitHub | Set `REPO_RAW_URL=https://raw.githubusercontent.com/prcleary/dhis2-proxmox/main`, then run `./phase0.sh engine-probe` |
| The engine's interactive wizard | `./phase0.sh engine-probe interactive` |
| ZFS snapshots | Needs ZFS storage |
| The main VM on DHCP | Covered by the Phase 2 test matrix (S10); the engine probe already used DHCP |

## Follow-up runs

### Corrected checks and the open questions

On 23 December, `db-access`, `reset-test`, `tunnel-test` and `cleanup` ran again on the existing VM with kit `4fa102e`:

- **SSL check:** passes (TLSv1.3).
- **LXD forward port:** survives a `deploy.sh` run, which settles how Phase 2.4 opens the database.
- **Quick tunnel:** reached through a Cloudflare edge address in 10 s.
- **Teardown:** left nothing behind for VMs 8190 and 8195.
- **Clock sync:** made no difference, which led to the `hwclock` finding above.

The other results matched the first run, and `integration` still worked after a baseline reset.

### The clock fix

Later on 23 December, `create`, `deploy`, `reset-test` and `cleanup` built and removed a fresh VM with kit `d6829ab`:

- **Clock sync:** with `hwclock` in the guest, the clock was 0.2 s from the host right after the RAM rollback, and `qm rollback` reported the sync. Without the sync it was 6.3 s behind, as expected.
- **Fresh build:** about 11 minutes, measured cleanly for the first time. The toolkit step took 5 s, `deploy.sh` 9m29s, and DHIS2 answered 1 s later.
- **Resets:** matched the earlier runs. The empty database's baseline was 44 MB: saving it took 3 s, and DHIS2 answered 32 s after the reset started.
- **Teardown:** left nothing behind for VM 8190.
