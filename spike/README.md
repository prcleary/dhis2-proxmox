# Phase 0 spike kit

This kit carries out Phase 0 of [PLAN.md](../PLAN.md#phase-0-prove-the-appliance-vm-on-pve-93-3-to-4-days) on your Proxmox VE host. It does the following:

1. Builds the appliance VM by hand.
2. Runs dhis2-server-tools `deploy.sh` unmodified.
3. Measures everything the plan needs measuring.
4. Writes a report for the go/no-go decision.

It's prototype code. Whatever Phase 0 proves becomes `vm/dhis2-vm.sh`, `dhis2-stack` and `dhis2-lab` in later phases.

| File | Runs on | What it does |
|---|---|---|
| `phase0.sh` | Proxmox host, as root | One command per Phase 0 task. It records results and writes the report. |
| `phase0.env.example` | | The settings to copy to `phase0.env` |
| `vm/dhis2-spike-vm.sh` | Inside the VM | Helper that `phase0.sh` copies in and calls over SSH |
| `vm/dhis2-reidentify.sh` | Inside the VM, at every boot | Prototype of clone re-identification ([PLAN.md §5.2](../PLAN.md#52-creating-environments)) |
| `engine-probe-vm.sh` | Proxmox host | A minimal community-scripts style VM script for task 0.8 |

## What you need

- **Proxmox VE 9.x** and a root shell on the host. Use the web shell, `tmux` or `screen`, because some steps take a while.
- **Internet access** from the host and the VMs. They reach Ubuntu's cloud images, GitHub, Launchpad (Ansible), the LXD image server, `releases.dhis2.org`, `databases.dhis2.org` and Cloudflare.
- **Free static addresses** on your LAN, outside your DHCP range:
  - one for the main VM
  - two for clones
  - optionally one for the engine probe, which uses DHCP by default
- **RAM.** The main VM needs 12 GB of free host RAM. During `clone-test` a second 12 GB VM runs alongside it; with less RAM, add `--stop-main` to shut the main VM down during that step. The engine probe briefly runs a 3 GB VM. Short of RAM, the host swaps and steps slow to a crawl, so preflight warns when free RAM looks too low.
- **Disk.** Allow about 100 GB free on the VM storage. The main VM uses about 40 GB at its peak (the demo database, a baseline copy of it, analytics tables and, briefly, a RAM snapshot). The template is a full copy of about 30 GB that stays until `cleanup`, and each full clone adds about 30 GB while it exists. A thin pool that fills up makes VMs hang, so preflight warns below 100 GB.
- **Optional:**
  - a storage without snapshot support (`STORAGE_NOSNAP`), to test a full clone and a database baseline there
  - a Cloudflare named tunnel's token and hostname, for the named-tunnel test

## Get the kit onto the host

Push this repository to GitHub, then on the Proxmox host:

```bash
curl -fsSL https://github.com/<you>/dhis2-proxmox/archive/refs/heads/main.tar.gz | tar -xz -C /root
cd /root/dhis2-proxmox-main/spike
chmod +x phase0.sh
```

Use `git clone` instead if you've installed git on the host. If you copy the folder with `scp` instead, make sure the scripts keep LF line endings. They do in this repository, and `.gitattributes` keeps them that way.

Commits from Windows don't record that a file is executable. To avoid the `chmod`, run this once before you commit:

```bash
git update-index --add --chmod=+x spike/phase0.sh spike/engine-probe-vm.sh spike/vm/dhis2-spike-vm.sh spike/vm/dhis2-reidentify.sh
```

## Configure and run

```bash
cp phase0.env.example phase0.env
nano phase0.env            # VMIDs, storage, bridge, addresses, gateway
./phase0.sh preflight      # checks only; fix anything it reports
./phase0.sh all            # or run the steps one by one, as below
```

Each command can be run on its own and again later. Results accumulate in `/root/dhis2-spike/results.tsv`. If your session drops, jobs inside the VM keep running, and running the same command again re-attaches to them. `./phase0.sh status` shows what's done.

Leave `DNS` empty to give the VMs this host's DNS servers. Preflight checks the gateway and DNS servers from the host, and `create` checks them again from inside the VM. If the VM can't resolve names, `create` says whether the gateway, the internet connection or the DNS servers are at fault. Fix `phase0.env` and run the same command again: it applies the new settings to the existing VM and carries on.

| Command | Task | What it does | Time on the test host |
|---|---|---|---|
| `create` | 0.1 | Downloads and verifies the Ubuntu 24.04 image, then creates the VM with q35, OVMF, host CPU, 4 vCPU, 12 GB and 80 GB, a static IP and `--ciupgrade 0`. It then installs the guest agent, plus `util-linux-extra` for `hwclock`, which the agent needs to set the guest clock. | 3 min (2 min of it downloading the image, which is cached afterwards) |
| `deploy` | 0.1 | Enables ufw, checks out the toolkit tag and writes the inventory and memory settings. It then runs `deploy.sh` unmodified, records per-role timings and waits for DHIS2 to answer. | About 10 min (`deploy.sh` itself took 9m29s to 9m36s) |
| `check` | 0.2 | Checks the login page, API, Glowroot and Munin from the LAN, and that PostgreSQL is closed by default | 1 min |
| `redeploy` | 0.2 | Runs `deploy.sh` again to check idempotence | 2 to 3 min |
| `db-access` | 0.3 | Opens PostgreSQL to the LAN for the `integration` role, then runs `psql` checks. It compares two ways of forwarding the port, and reruns `deploy.sh` with each to check access survives. | 6 to 8 min |
| `seed` | 0.4 | Restores the Sierra Leone demo database with `dhis2-restoredb` and identifies the `.filestore` format. It then installs the file store and times an analytics run. | 6 to 8 min, 4 of them analytics |
| `reset-test` | 0.5 | Snapshot resets without RAM and with RAM, the second time with Proxmox's guest clock sync (`sync-time-on-resume`) on, plus a database baseline reset. Turning the clock sync on can reboot the VM once. On a VM made by an older version of the kit, it first installs `util-linux-extra`. | 5 to 8 min |
| `clone-test` | 0.6 | Makes a full copy of the VM (like Proxmox's Clone), seals it and converts it to a template. It then makes a linked clone, a full clone on storage without snapshots, and a clone from a snapshot. | 6 to 10 min |
| `tunnel-test` | 0.7 | Runs a `cloudflared` quick tunnel in the VM, with `server_base_url` set and cleared, plus the named tunnel if configured. It reaches the new tunnel through a Cloudflare edge address, because a brand-new name looked up too early is cached as missing. | 6 to 10 min |
| `engine-probe` | 0.8 | Runs `engine-probe-vm.sh` unattended, checks the small VM it creates, then removes that VM (unless `KEEP_CLONES=yes`). It also tests the version gate with simulated 9.99 and 10.0 releases. | 4 to 6 min |
| `add-instance` | 0.2 | Adds a 2.41 instance next to 2.43. It runs last because it needs the most RAM inside the VM. | 6 to 8 min |
| `report` / `bundle` | | Writes `report.md`, or packs the report, results and logs into a `.tar.gz` | |

The times were measured on the Phase 0 test host (a 20-thread i9-12900H with LVM-thin storage). Allow more on slower hosts or connections. Together, the steps of `all` add up to about an hour.

Other commands:

- `./phase0.sh engine-probe interactive` lets you try the engine's wizard yourself, including the Advanced size prompts.
- `./phase0.sh clone-test <part>` repeats one part: `full-copy`, `template`, `linked`, `nosnap` or `from-snapshot`.
- `./phase0.sh ssh [main|clone|clone2]` opens a shell in a VM.
- In the VM, job logs are in `/var/log/dhis2-spike/`.

## What it changes

- **VMs.** It only creates, changes or destroys VMs it tags `dhis2-spike` or `dhis2-probe`, at the VMIDs in `phase0.env`. It also recognises its main VM by the SMBIOS UUID it recorded when it created it, and puts the tag back if it has been removed.
- **Host packages.** It installs `jq` if it's missing. It installs `postgresql-client` for the `psql` tests, after asking. The engine probe, like any community-scripts VM script, installs `libguestfs-tools` if it's missing.
- **Host files.** It writes only to `SPIKE_HOME` (default `/root/dhis2-spike`): state, logs, the image cache, its SSH key and the database password. The engine probe also uses the engine's usual image cache in `/var/lib/vz/template/cache`.
- **Inside the VM.** It never edits files tracked by dhis2-server-tools; the report confirms this. It writes:
  - the inventory and `host_vars` files
  - its own marked blocks in `/etc/ufw/before.rules` and `pg_hba.conf`
  - ufw rules with `dhis2-stack:` comments. One lets this Proxmox host reach SSH without upstream's recommended rate limit (`ufw limit 22/tcp`), which refuses a sixth new connection within 30 seconds.
  - files under `/etc/dhis2-stack`, `/var/lib/dhis2-stack` and `/var/lib/dhis2-spike`

## Send back

```bash
./phase0.sh bundle
```

This creates `/root/dhis2-spike/phase0-bundle-<date>.tar.gz` with the report, results and logs. It leaves out the `secrets` folder, which holds the SSH key and the database password. Have a quick look through it before sharing. `report.md` on its own is enough for a first read.

## Clean up

```bash
./phase0.sh cleanup        # destroys the spike VMs and times the teardown; asks first
rm -rf /root/dhis2-spike   # removes results, logs, the image cache and the kit's key
```

If you created a Cloudflare tunnel for the test, delete it and its DNS record in Cloudflare.
