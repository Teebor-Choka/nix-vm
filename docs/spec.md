---
title: nix-vm spec
kind: spec
project: nix-vm
updated: 2026-12-07
---

# Spec

## Derived defaults

A VM that sets no `mac` or `vsockPort` gets both from `sha256(name)`.

- MAC: `02:` plus hex bytes 1 to 5 of the hash (locally administered).
- Port: `20000 + (first 6 hex digits as an integer) mod 10000`, only when `forwardSshAgent` is on.
- An explicit value always wins as the option value. Only persistent VMs boot with that MAC: an
  ephemeral launch swaps in a random MAC (`_rand_mac`) so concurrent instances do not share one.
- Two VMs with `forwardSshAgent` on and the same port fail the `colliding vsockPorts` assertion.

```mermaid
flowchart LR
  name --> sha[sha256] --> mac[MAC 02:xx..]
  sha --> port[vsock port 20000-29999]
  port -->|forwardSshAgent off| null[null]
```

Tests:

- Positive: `microvm-derived-defaults` pins exact values from an independent computation, and checks
  that explicit values override, that `forwardSshAgent = false` gives `null`, and that a port
  collision trips the assertion only between VMs that forward the agent.
- Adversarial: mutate one expected value and the check must fail (done once when written).

## extraShares

Each share needs a usable virtiofs tag and guest mount point. Eval fails when a tag is empty, longer
than 36 bytes or reserved (`ro-store`, `injected-secrets`, `launchmount`), when a mount point is
`/home`, `/nix/.ro-store`, `/run/injected-secrets` or the launch slot (when `launchMount` is on), or when two shares repeat a
tag or mount point.

Tests: `microvm-share-assertions` runs both the accepted and the rejected cases, each rejected case matched
by a substring of the message it must produce.

## Launch-time trust

`vm up` and `vm run` grant `secrets`, `agent` and `shares` only on request. Resolution order: CLI
flag, then the VM's `trust.default`, then nothing. `--isolated` grants nothing even when the VM
defaults say otherwise.

```mermaid
flowchart LR
  flag[--trust / --trusted / --isolated] -->|set| grant
  flag -->|unset| def[trust.default] --> grant
  grant -->|secrets| stage[stage secrets]
  grant -->|agent| bridge[SSH agent bridge]
  grant -->|shares| mount[defaultMount]
```

Tests: `vm-cli` (Linux) drives the baked helper black-box; `vm-smoke-suite.sh` checks the live path.

## Secret injection

The host fetches each secret from a command or KeePassXC, stages it under `secrets/` in the launch
directory, and the guest places it and deletes the host copy. A failed fetch skips that secret and
prints a warning. Each secret must set exactly one source and exactly one target.

Tests: `microvm-wiring` asserts the guest wiring; `doctor-secrets-check.sh` prints names and
lengths only, never values.

## Check inventory

| Check | Systems | Covers |
|-------|---------|--------|
| `microvm-guest-eval` | both | every guest variant evaluates |
| `microvm-wiring` | both | secret injection and agent-race wiring |
| `microvm-share-assertions` | both | share rules |
| `microvm-derived-defaults` | both | MAC and vsock port derivation |
| `agent-bridge`, `git-refresh`, `sandy` | both | shell suites |
| `git-clone-wiring` | both | `gitClone` `--recurse-submodules` and `gitRefresh` submodule/subrepo wiring |
| `vm-cli`, `vm-console-run`, `vm-console-up`, `microvm-fleet-lib` | x86_64-linux | helper and fleet output |
| `vm-smoke-syntax` | both | `bash -n` on the live suites |
