---
title: Launches are isolated by default
status: accepted
project: nix-vm
updated: 2026-12-07
---

**Context.** A dev sandbox can reach credentials, the host SSH agent and host directories. Granting
all of them always makes every VM as trusted as the host.

**Decision.** `trust.default` is `[]`. A launch grants `secrets`, `agent` or `shares` with `--trust`,
`--trusted`, or the VM's own default. `--isolated` overrides any default.

**Consequences.** Long-lived VMs that clone over SSH at first boot must list `agent` in
`trust.default`. The grant of a running VM is persisted so `vm doctor` never revives a bridge the
launch did not grant.
