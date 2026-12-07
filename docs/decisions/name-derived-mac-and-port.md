---
title: MAC and vsock port derive from the VM name
status: accepted
project: nix-vm
updated: 2026-12-07
---

**Context.** Consumers hand-assigned vsock ports and MACs per VM and had to avoid clashes.

**Decision.** Both default from `sha256(name)`: a locally administered MAC and a port in
20000 to 29999, which clears privileged ports and the macOS ephemeral range. Explicit values win as the option value. Ephemeral launches still boot with a random MAC.

**Consequences.** Renaming a VM changes its port and, for a persistent VM, its MAC. A hash collision between two VMs on one
host fails an eval-time assertion, and the fix is to pin one port. `microvm-derived-defaults` pins
the exact outputs, so a change to the derivation is a visible break.
