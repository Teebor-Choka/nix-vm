---
title: Secrets travel over virtiofs
status: accepted
project: nix-vm
updated: 2026-12-07
---

**Context.** vfkit (Apple Virtualization.framework) allows one virtio-vsock device, and the SSH
agent bridge already uses it.

**Decision.** The host stages each secret as `secrets/secret-<i>` in the per-launch directory. That
directory is shared into the guest at `/run/injected-secrets`. The guest places each secret at its
target, then deletes the host copy.

**Consequences.** Plaintext sits on host disk only until the guest reads it. An ephemeral launch removes
its whole directory on exit. A persistent VM, or a launcher killed with SIGKILL, leaves it there. A failed fetch skips the secret instead of failing the launch.
