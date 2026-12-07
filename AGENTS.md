# AGENTS.md

Start at [docs/overview.md](docs/overview.md). Decisions in force: [docs/decisions/](docs/decisions/).

- Verify: `nix flake check` (about 3 min) and `nix fmt` with no diff.
- A refactor must leave `nix eval --raw .#checks.<sys>.<name>.drvPath` unchanged for every check.
- Live suites (`tests/vm-smoke-suite.sh`, `tests/linux-host-suite.sh`) need a hypervisor and run by hand.
