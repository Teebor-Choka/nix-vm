---
title: Pure helpers live in lib.nix
status: accepted
project: nix-vm
updated: 2026-12-07
---

**Context.** `modules/microvms/default.nix` held the option schema, pure helpers and the shell
generation in 1.8k lines.

**Decision.** Pure functions (no `pkgs`, no `config`) go to `lib.nix`, and the per-VM option schema
goes to `vm-options.nix`. `default.nix` keeps host wiring and shell generation.

**Consequences.** Helpers are tested through the defaults and assertions they feed, because their
outputs are reachable from a standalone host. Moves must keep every check derivation byte-identical;
compare `nix eval --raw .#checks.<sys>.<name>.drvPath` before and after.
