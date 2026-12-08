# modules/microvms/vm-options.nix
# Option schema of one `custom.microvms.<name>` VM. Imported by default.nix, which passes the
# host `config` (for username/timezone/locale defaults) and the pure helpers from lib.nix.
{
  pkgs,
  lib,
  hostConfig,
  vlib,
}:
with lib;
let
  inherit (vlib) trustTokens nameMac autoVsockPort;
in
{ name, config, ... }: {
  options = {
    hypervisor = mkOption {
      type = types.str;
      default = if pkgs.stdenv.isDarwin then "vfkit" else "qemu";
      description = "microvm.nix hypervisor backend (vfkit on macOS, qemu on Linux)";
    };
    vcpu = mkOption {
      type = types.int;
      default = 12;
    };
    mem = mkOption {
      type = types.int;
      default = 10240;
    };
    homeSize = mkOption {
      type = types.int;
      default = 10240;
    };
    storeSize = mkOption {
      type = types.int;
      default = 20480;
    };
    user = mkOption {
      type = types.str;
      default = hostConfig.custom.username;
    };
    timeZone = mkOption {
      type = types.str;
      default = hostConfig.custom.microvmDefaults.timeZone;
    };
    locale = mkOption {
      type = types.str;
      default = hostConfig.custom.microvmDefaults.locale;
    };
    autologin = mkOption {
      type = types.bool;
      default = true;
    };
    mac = mkOption {
      type = types.str;
      default = nameMac name;
      description = "Guest NIC MAC address (auto-derived; override if needed)";
    };
    hmModules = mkOption {
      type = types.listOf types.path;
      default = [ ../../home-manager/home.nix ];
      description = ''
        Base home-manager modules imported into every guest (generic, user-agnostic).
        Defaults to the shared base (home-manager/home.nix).
        Per-user layers (scripts, dotfiles, git identity, etc.) are added via extraHmModules.
      '';
    };
    extraHmModules = mkOption {
      type = types.listOf types.path;
      default = [ ];
    };

    # ── Guest nixpkgs / networking knobs (defaults are the generic library defaults) ──────
    overlays = mkOption {
      type = types.listOf (mkOptionType {
        name = "nixpkgs-overlay";
        check = lib.isFunction;
        merge = lib.mergeOneOption;
      });
      default = [ ];
      description = "nixpkgs overlays applied inside this guest (e.g. a plugins overlay). Empty by default.";
    };
    allowUnfree = mkOption {
      type = types.bool;
      default = false;
      description = "allowUnfree inside this guest.";
    };
    extraPackages = mkOption {
      type = types.functionTo (types.listOf types.package);
      default = _: [ ];
      description = "Extra guest system packages, as a function of the guest pkgs: `pkgs: [ pkgs.foo ]`.";
      example = literalExpression "pkgs: [ pkgs.gh pkgs.htop ]";
    };
    ntpServers = mkOption {
      type = types.listOf types.str;
      default = [ "pool.ntp.org" ];
      description = "chrony NTP servers.";
    };
    nameservers = mkOption {
      type = types.listOf types.str;
      default = [
        "1.1.1.1"
        "8.8.8.8"
      ];
    };
    substituters = mkOption {
      type = types.listOf types.str;
      default = [
        "https://cache.nixos.org/"
        "https://nix-community.cachix.org"
      ];
    };
    trustedPublicKeys = mkOption {
      type = types.listOf types.str;
      default = [
        "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCUSids="
      ];
    };
    sshConfig = mkOption {
      type = types.lines;
      default = "";
      description = "Extra ~/.ssh/config content (Host alias blocks for key selection)";
    };
    sshPubKeys = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Public key files to place in ~/.ssh/ (filename → content)";
      example = literalExpression ''{ "work.pub" = "ssh-ed25519 AAAA…"; }'';
    };
    guestSSH = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run sshd inside the guest for host→guest access (debugging / verification). Networking
          is usermode NAT, so reach it via a host port-forward to the guest IP. Password auth is
          disabled; authorize access via guestSSH.authorizedKeys.
        '';
      };
      authorizedKeys = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Public keys authorized for the guest user's sshd (used when guestSSH.enable).";
        example = literalExpression ''[ "ssh-ed25519 AAAA… user@host" ]'';
      };
    };
    forwardSshAgent = mkOption {
      type = types.bool;
      default = true;
      description = "Forward the host's SSH agent ($SSH_AUTH_SOCK) into the guest over virtio-vsock.";
    };
    vsockPort = mkOption {
      type = types.nullOr types.int;
      default = if config.forwardSshAgent then autoVsockPort name else null;
      defaultText = literalExpression "auto-derived from the VM name (20000–29999) when forwardSshAgent, else null";
      description = ''
        Host-side virtio-vsock port (also the guest CID under qemu) for the forwarded SSH agent.
        Defaults to a deterministic per-name port so ports need not be hand-assigned; set it
        explicitly to pin a port. Must be unique among the VMs on a single host.
      '';
    };
    extraShares = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            source = mkOption {
              type = types.str;
              description = "Absolute host path to share";
            };
            mountPoint = mkOption {
              type = types.str;
              description = "Absolute guest mount path";
            };
            tag = mkOption {
              type = types.str;
              default = "";
              description = "virtiofs tag (auto-derived from basename(mountPoint) when empty)";
            };
            readOnly = mkOption {
              type = types.bool;
              default = false;
              description = "Mount the share ro in the guest; on qemu the host also serves it with virtiofsd --readonly. vfkit has no host-side equivalent, so there guest root can remount it rw.";
            };
          };
        }
      );
      default = [ ];
      description = "Extra host directories to share into this VM (virtiofs, read-write unless readOnly). Opt-in per VM.";
      example = literalExpression ''
        [{ source = "/Users/alice/Projects"; mountPoint = "/home/alice/Projects"; }]
      '';
    };
    vfkitExtraArgs = mkOption {
      type = types.listOf types.str;
      default = [ ];
    };
    extraModules = mkOption {
      type = types.listOf types.unspecified;
      default = [ ];
    };

    # ── Non-persistent /home backing ──────────────────────────────────────────
    homeBacking = mkOption {
      type = types.enum [
        "tmpfs"
        "disk"
        "auto"
      ];
      default = "auto";
      description = ''
        Backing for the per-instance, non-persistent /home. "tmpfs" = guest RAM; "disk" = a
        per-instance ext4 image in the launch's working dir, wiped on exit; "auto" = tmpfs when
        mem > 2*homeSize, else disk. Each `vm up` runs in its own working dir, so multiple
        instances of the same VM can run concurrently.
      '';
    };

    # ── Persistence ───────────────────────────────────────────────────────────
    persistent = mkOption {
      type = types.bool;
      default = false;
      description = ''
        false (default): per-instance ephemeral state (home + store overlay in the launch's
        working dir / RAM), concurrent instances, wiped on exit.
        true: home.img and a writable store.img live at the VM's fixed base dir and survive
        across boots (package cache persists); single-instance (a lock refuses a second
        concurrent launch, since a shared rw image would corrupt). Forces homeBacking=disk.
      '';
    };

    # ── Read-only store base ──────────────────────────────────────────────────
    storeBacking = mkOption {
      type = types.enum [
        "host"
        "image"
      ];
      default = "host";
      description = ''
        Read-only Nix store base (shared safely across concurrent instances — it is immutable).
        "host" shares the host /nix/store via virtiofs (no per-VM store image → faster `vm up`;
        native on Linux; exposes the whole host store read-only). "image" builds a per-VM EROFS
        image containing only this VM's closure (less exposure, slower rebuilds). The backing of
        the *writable* store overlay is a separate axis — see storeOverlayBacking.
      '';
    };

    # ── Writable store overlay backing (ephemeral VMs) ─────────────────────────
    storeOverlayBacking = mkOption {
      type = types.enum [
        "tmpfs"
        "disk"
      ];
      default = "tmpfs";
      description = ''
        Backing for the writable store overlay (/nix/.rw-store) on ephemeral VMs. "tmpfs"
        (default): the overlay upperdir lives on the root tmpfs, i.e. guest RAM capped at 50% of
        `mem` — a large `nix develop` closure can exhaust it with ENOSPC. "disk": a per-instance
        store.img of `storeSize` in the launch's working dir backs the overlay, wiped on exit like
        an ephemeral home.img, so closures land on disk instead of RAM. A disk-backed overlay also
        puts /tmp, /var/tmp and nix's build-dir on that image (root is a RAM tmpfs). Ignored when persistent
        (those VMs always get a disk-backed, boot-surviving store.img at the fixed base dir).
      '';
    };

    # ── Generic host-side launch hook ─────────────────────────────────────────
    # Mechanism-agnostic escape hatch: shell run by the `vm` helper just before the VM
    # starts. Higher-level concerns (credential agents, RAM-disk mounts, secret fetching)
    # live in the CONSUMER, not this library. In scope: $name, $state_dir, $OS, and
    # $MICROVM_HOME_IMG (disk mode). Contract: background helpers should write their PID to
    # "$state_dir/<x>.pid" and listen on "$state_dir/<x>.sock"; the helper's trap kills every
    # "$state_dir/*.pid" and removes every "$state_dir/*.sock" on exit.
    hostPreLaunch = mkOption {
      type = types.lines;
      default = "";
      description = ''
        Shell executed on the host by the `vm` helper immediately before launching this VM.
        Use it to wire secret/mount mechanisms (e.g. a vsock credential agent) without this
        library knowing about them. Guest-side pieces go through extraModules.
      '';
    };

    # ── Launch-time trust ─────────────────────────────────────────────────────
    # What this VM is granted when `vm up/run` is invoked with no trust flag. Sandboxes are
    # isolated by default ([] = grant nothing); a launch flag (--trusted/--isolated/--trust)
    # overrides this. Long-term / pre-configured VMs set a default so common workflows need no
    # flag. Tokens: `secrets` (inject declared secrets) and `agent` (forward the host SSH agent).
    # `extraShares` forwarding stays build-time for now.
    trust.default = mkOption {
      type = types.listOf (types.enum trustTokens);
      default = [ ];
      description = ''
        Capabilities granted to this VM when launched without a trust flag. `[]` (default) grants
        nothing — secrets withheld, host SSH agent not forwarded, and defaultMount not mounted —
        unless the launch grants them (`vm run --trust secrets,agent,shares`, or `--trusted`). Set
        e.g. `[ "secrets" "agent" "shares" ]` on a VM that should inject secrets, reach the host
        agent, and mount its defaultMount by default. A VM that clones over SSH at first boot
        (home.gitClone) needs `agent` here.
      '';
      example = literalExpression ''[ "secrets" "agent" "shares" ]'';
    };

    # ── Launch mount slot ────────────────────────────────────────────────────────
    # Build the guest with a per-instance virtiofs slot (guest path = launchMountPoint). Empty
    # (isolated) by default; a launch points its source at a host dir — either `vm run --mount
    # <dir>` (explicit, this launch) or the VM's `defaultMount` when the `shares` trust token is
    # granted. No source → the slot stays an empty per-instance dir, so nothing host-side leaks.
    launchMount = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Give this VM a launch-mount slot (at launchMountPoint), so a host directory can be shared
        into the guest — via `vm run --mount <hostdir>` or the VM's defaultMount under `shares`
        trust. Nothing is mounted unless one of those applies. Set false to omit the slot entirely
        (then --mount is rejected and defaultMount is unusable).
      '';
    };
    launchMountPoint = mkOption {
      type = types.str;
      default = "/mnt/host";
      description = "Guest path where the launch-mount slot is mounted (RW).";
    };
    defaultMount = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Absolute host directory mounted into the guest (at launchMountPoint) when a launch grants
        the `shares` trust token (via `trust.default`, `--trust shares`, or `--trusted`). `vm run
        --mount <dir>` overrides it for a single launch; `--isolated` withholds it. Requires
        launchMount = true.
      '';
      example = literalExpression ''"/Users/alice/Projects"'';
    };

    # ── Secret injection (KeePassXC → virtiofs → guest) ───────────────────────
    # When non-empty, the host stages each secret before launch and the guest places it
    # at its target then wipes the host copy (see secrets.nix). The /run/injected-secrets
    # share is added automatically. Works from a macOS or Linux control node: the KDBX
    # passphrase is read from the macOS Keychain (`security`) or the Linux Secret Service
    # (`secret-tool`), and keepassxcCli defaults per platform.
    secrets = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            command = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = ''
                Host shell command whose stdout is the secret value (e.g. "gh auth token"). Set
                this OR the KeePassXC triple (db/keychainDbPass/entry), not both.
              '';
            };
            db = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Path to the KDBX file (host shell expands $HOME). KeePassXC source.";
            };
            keychainDbPass = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Host secret-store key holding the KDBX passphrase: macOS Keychain service name, or Linux secret-tool `service` attribute.";
            };
            entry = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = ''KeePassXC entry path; UI '>' group separator becomes '/' (e.g. "Network/Services/ClaudeCode").'';
            };
            attribute = mkOption {
              type = types.str;
              default = "password";
              description = "KeePassXC attribute to read (default: the entry password).";
            };
            target = mkOption {
              description = "Where the fetched secret is placed in the guest — set exactly one of filePath / envName.";
              type = types.submodule {
                options = {
                  filePath = mkOption {
                    type = types.nullOr types.str;
                    default = null;
                    description = "Path relative to the guest home to write the secret to.";
                  };
                  envName = mkOption {
                    type = types.nullOr types.str;
                    default = null;
                    description = "Environment variable name to expose the secret as (login shells + systemd).";
                  };
                };
              };
            };
          };
        }
      );
      default = [ ];
      description = "Secrets fetched from KeePassXC at launch and injected into the guest.";
      example = literalExpression ''
        [{ db = "$HOME/work.kdbx"; keychainDbPass = "keepassxc-work";
           entry = "Network/Services/ClaudeCode"; target.filePath = ".claude/.credentials.json"; }]
      '';
    };
    keepassxcCli = mkOption {
      type = types.str;
      default =
        if pkgs.stdenv.isDarwin then
          "/Applications/KeePassXC.app/Contents/MacOS/keepassxc-cli"
        else
          "keepassxc-cli";
      description = "Path to the keepassxc-cli binary used to fetch secrets on the host (macOS app bundle path / `keepassxc-cli` on PATH for Linux).";
    };
  };
}
