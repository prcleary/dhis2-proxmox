# dhis2-proxmox

Create DHIS2 environments on Proxmox VE the way [community-scripts](https://community-scripts.org/) creates other services. Each environment is one VM, and it gets everything [dhis2-server-tools](https://github.com/dhis2/dhis2-server-tools) offers, including that project's updates. The VMs suit repeated integration testing against the DHIS2 API and database, and later production.

**Status: Phase 0 is done, and the approach works ([results](spike/RESULTS.md)). Phase 1 (foundations) is next.** Nothing here is ready for everyday use yet.

| Path | What it is |
|---|---|
| [PLAN.md](PLAN.md) | Feasibility study and implementation plan |
| [spike/](spike/README.md) | Phase 0 spike kit: builds and measures the appliance VM on your Proxmox host, then writes a report. [RESULTS.md](spike/RESULTS.md) has the findings. |
| [compat/versions.env](compat/versions.env) | The dhis2-server-tools release, community-scripts engine commit and Proxmox VE version this repository is tested against |
