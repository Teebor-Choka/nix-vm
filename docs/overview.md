---
title: nix-vm overview
kind: overview
project: nix-vm
updated: 2026-12-07
---

# nix-vm

Reusable nix-darwin, NixOS and home-manager modules. Their main use is dev microVMs (vfkit on macOS,
QEMU on Linux), a vfkit `linux-builder` for aarch64-linux builds, and a shared shell base. Personal
values (username, Homebrew lists, host registry) live in the consuming repo.

## Layout

| Path | Role |
|------|------|
| `flake.nix` | Module outputs, `lib.mkMicrovmFleet`, and every check |
| `modules/microvms/default.nix` | Host module: options, `vm` helper, secret staging, launch hooks |
| `modules/microvms/vm-options.nix` | Option schema of one `custom.microvms.<name>` VM |
| `modules/microvms/lib.nix` | Pure helpers: trust tokens, share assertions, name-derived MAC and port |
| `modules/microvms/guest.nix`, `secrets.nix` | Guest NixOS module and the guest-side secret placer |
| `modules/microvms/*.sh`, `*.py` | Runtime helpers baked into the `vm` wrapper |
| `modules/builder/guest.nix` | Guest for the linux-builder |
| `modules/{darwin,nixos,shared}`, `native-nix.nix`, `options.nix` | Host and cross-platform bases |
| `home-manager/` | Generic home-manager base, `gitClone`, `gitRefresh` |
| `tests/*-suite.sh` | Shell suites; the sandbox-safe ones run as flake checks |

## Context

```mermaid
flowchart LR
  consumer[consumer flake] -->|inputs, specialArgs| nixvm[nix-vm modules]
  nixvm -->|nixosModules.microvms| host[host: darwin or NixOS]
  host -->|vm up / run| hv[vfkit or QEMU]
  hv --> guest[microVM guest]
  host -->|virtiofs: store, secrets, mounts| guest
  host -->|vsock: SSH agent| guest
```

## Build and verify

- `nix flake check` evaluates every guest and runs the sandbox-safe suites. Expected: about 3 min.
- `nix fmt` must leave no diff; CI enforces it.
- The live suites (`vm-smoke-suite.sh`, `linux-host-suite.sh`) need a hypervisor. They run by hand,
  and `nix flake check` only syntax-checks them.

## Pointers

- Behavior and tests: [spec.md](spec.md)
- Decisions: [decisions/README.md](decisions/README.md)
- Option reference and `vm` usage: [`modules/microvms/README.md`](../modules/microvms/README.md)
