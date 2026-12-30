{
  description = "Reusable nix-darwin + NixOS + home-manager modules (microVMs, linux-builder, shared tooling)";

  # These inputs are TEST-ONLY: used solely by `checks` to instantiate a sample microVM guest so
  # `nix flake check` validates the modules standalone. Consumers still declare their OWN inputs and
  # pass them to these modules via `specialArgs = { inherit inputs; }` — they do not depend on these.
  # (Consumers should add `nix-vm.inputs.<name>.follows = "<name>"` to dedupe their lock.)
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    home-manager.url = "github:nix-community/home-manager/release-26.11";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    microvm.url = "github:microvm-nix/microvm.nix";
    microvm.inputs.nixpkgs.follows = "nixpkgs";
    nixneovimplugins.url = "github:NixNeovim/nixpkgs-vim-extra-plugins";
    nixneovimplugins.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      home-manager,
      microvm,
      nixneovimplugins,
    }:
    let
      lib = nixpkgs.lib;

      # ── module outputs (raw paths — consumers import these) ─────────────────────
      # All modules live under the recognized `nixosModules` / `darwinModules` / `homeModules`
      # outputs (so `nix flake check` stays warning-free). The cross-platform ones (options, nativeNix,
      # shared, microvms) use only options common to nix-darwin and NixOS, so they import cleanly on
      # both — the `nixosModules` label is a namespace, not a platform restriction.
      moduleOutputs = {
        homeModules.default = ./home-manager/home.nix;
        darwinModules.default = ./modules/darwin/core.nix;
        nixosModules = {
          core = ./modules/nixos/core.nix;
          gnome = ./modules/nixos/desktop/gnome.nix;
          microvmGuest = ./modules/microvms/guest.nix;
          builderGuest = ./modules/builder/guest.nix;
          # Cross-platform (darwin + nixos):
          options = ./modules/options.nix;
          nativeNix = ./modules/native-nix.nix;
          shared = ./modules/shared;
          microvms = ./modules/microvms/default.nix;
        };
      };

      # ── microVM fleet builder (consumer-facing lib helper) ──────────────────────
      # Turns a consumer's host registry into the microVM flake outputs it would otherwise
      # hand-roll: per-VM guest configs, `nix run`-able runner packages, and eval/helper
      # checks. The consumer passes its OWN inputs (must provide nixpkgs + microvm); the
      # nix-vm guest/builder modules are closed over from this flake.
      #
      #   hosts      : the raw host registry ({ <name> = { system; class; …; }; })
      #   builtHosts : the evaluated systems (darwinSystem / nixosSystem) keyed by the same names
      #   includeBuilder : also build the vfkit linux-builder (aarch64-linux) — default true
      #
      # Returns { guestConfigs; builderVm; packages; checks; }.
      mkMicrovmFleet =
        {
          inputs,
          hosts,
          builtHosts,
          includeBuilder ? true,
        }:
        let
          hostNames = lib.attrNames hosts;
          # Darwin hosts cross-build to their NixOS guest system; Linux hosts build natively.
          guestSystemFor = hostSystem: builtins.replaceStrings [ "-darwin" ] [ "-linux" ] hostSystem;

          mkGuest' =
            guestSystem: name: spec:
            inputs.nixpkgs.lib.nixosSystem {
              system = guestSystem;
              specialArgs = {
                inherit inputs;
                vmName = name;
                vmSpec = spec;
              };
              modules = [
                inputs.microvm.nixosModules.microvm
                moduleOutputs.nixosModules.microvmGuest
              ]
              ++ spec.extraModules;
            };

          builderVm = inputs.nixpkgs.lib.nixosSystem {
            system = "aarch64-linux";
            specialArgs = { inherit inputs; };
            modules = [
              inputs.microvm.nixosModules.microvm
              moduleOutputs.nixosModules.builderGuest
            ];
          };

          # All guest configs across every host (VM names must be globally unique).
          guestConfigs = builtins.foldl' (
            acc: hn:
            let
              guestSys = guestSystemFor hosts.${hn}.system;
              vmSpecs = builtHosts.${hn}.config.custom.microvms;
            in
            acc // lib.mapAttrs (vmName: vmSpec: mkGuest' guestSys vmName vmSpec) vmSpecs
          ) { } hostNames;

          # Runner packages grouped per host system so `nix run .#microvm-<name>` works.
          basePackages = builtins.foldl' (
            acc: hn:
            let
              sys = hosts.${hn}.system;
              vmPkgs = lib.mapAttrs' (
                vmName: _:
                lib.nameValuePair "microvm-${vmName}" guestConfigs.${vmName}.config.microvm.declaredRunner
              ) builtHosts.${hn}.config.custom.microvms;
              # Exposed so a non-NixOS host (mkStandaloneHost) can `nix run .#nix-vm`.
              helper = lib.findFirst (
                p: (p.name or "") == "nix-vm"
              ) null builtHosts.${hn}.config.environment.systemPackages;
            in
            acc
            // {
              ${sys} = (acc.${sys} or { }) // vmPkgs // lib.optionalAttrs (helper != null) { nix-vm = helper; };
            }
          ) { } hostNames;

          packages =
            if includeBuilder then
              lib.recursiveUpdate basePackages {
                aarch64-darwin.microvm-linux-builder = builderVm.config.microvm.declaredRunner;
              }
            else
              basePackages;

          # Force full eval + instantiation of every guest toplevel (string context discarded so
          # the check builds on the host without building the aarch64-linux closures).
          mkEvalCheck =
            sys: drvPaths:
            let
              pkgs = inputs.nixpkgs.legacyPackages.${sys};
              lines = lib.concatStringsSep "\n" (map builtins.unsafeDiscardStringContext drvPaths);
            in
            pkgs.runCommand "microvms-eval-check" { } ''
              printf '%s\n' "${lines}" > "$out"
            '';

          evalChecks = builtins.foldl' (
            acc: hn:
            let
              sys = hosts.${hn}.system;
              vmNames = lib.attrNames builtHosts.${hn}.config.custom.microvms;
              guestDrvs' = map (n: guestConfigs.${n}.config.system.build.toplevel.drvPath) vmNames;
              # The vfkit builder is hosted on the darwin control node.
              extraDrvs = lib.optional (
                includeBuilder && sys == "aarch64-darwin"
              ) builderVm.config.system.build.toplevel.drvPath;
              drvPaths = guestDrvs' ++ extraDrvs;
            in
            if drvPaths == [ ] then
              acc
            else
              acc
              // {
                ${sys} = (acc.${sys} or { }) // {
                  microvms-eval = mkEvalCheck sys drvPaths;
                };
              }
          ) { } hostNames;

          # Build the `vm` helper (writeShellScriptBin runs `bash -n`) so a syntax error in the
          # generated wrapper fails `nix flake check` — the guest eval-check can't catch it.
          helperChecks = builtins.foldl' (
            acc: hn:
            let
              sys = hosts.${hn}.system;
              pkgs' = builtHosts.${hn}.config.environment.systemPackages or [ ];
              helper = lib.findFirst (p: (p.name or "") == "nix-vm") null pkgs';
            in
            if hosts.${hn}.class == "darwin" && helper != null then
              acc
              // {
                ${sys} = (acc.${sys} or { }) // {
                  vm-helper = helper;
                };
              }
            else
              acc
          ) { } hostNames;
        in
        {
          inherit guestConfigs builderVm packages;
          checks = lib.recursiveUpdate evalChecks helperChecks;
        };

      # Eval-only host for a non-NixOS Linux control node: never built or activated, it only
      # carries custom.microvms so mkMicrovmFleet can emit runners + `nix-vm`.
      mkStandaloneHost =
        {
          inputs,
          system ? "x86_64-linux",
          modules,
        }:
        inputs.nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            inherit inputs;
            hostname = "standalone";
          };
          modules = [
            moduleOutputs.nixosModules.options
            moduleOutputs.nixosModules.microvms
            inputs.home-manager.nixosModules.home-manager
            { system.stateVersion = inputs.nixpkgs.lib.trivial.release; }
          ]
          ++ modules;
        };

      # ── microVM guest self-check ────────────────────────────────────────────────
      # A minimal, hand-built vmSpec (mirrors the custom.microvms.<name> submodule fields the guest
      # reads). Instantiating the guest against it forces full evaluation of guest.nix + the runner,
      # catching option/type/wiring regressions without a consumer flake.
      mkSpec =
        overrides:
        {
          hypervisor = "qemu";
          vcpu = 2;
          mem = 4096;
          homeSize = 2048;
          storeSize = 2048;
          storeOverlayBacking = "tmpfs";
          user = "tester";
          timeZone = "UTC";
          locale = "en_US.UTF-8";
          autologin = true;
          mac = "02:00:00:00:00:01";
          hmModules = [ ./home-manager/home.nix ];
          extraHmModules = [ ];
          sshConfig = "";
          sshPubKeys = { };
          guestSSH = {
            enable = false;
            authorizedKeys = [ ];
          };
          forwardSshAgent = true;
          vsockPort = 9999;
          extraShares = [ ];
          launchMount = true;
          launchMountPoint = "/mnt/host";
          defaultMount = null;
          secrets = [ ];
          vfkitExtraArgs = [ ];
          extraModules = [ ];
          homeBacking = "auto";
          persistent = false;
          storeBacking = "host";
          overlays = [ ];
          allowUnfree = false;
          extraPackages = _: [ ];
          ntpServers = [ "pool.ntp.org" ];
          nameservers = [
            "1.1.1.1"
            "8.8.8.8"
          ];
          substituters = [ "https://cache.nixos.org/" ];
          trustedPublicKeys = [ "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=" ];
        }
        // overrides;

      mkGuest =
        guestSystem: spec:
        nixpkgs.lib.nixosSystem {
          system = guestSystem;
          specialArgs = {
            inherit inputs;
            vmName = "smoke";
            vmSpec = spec;
          };
          modules = [
            microvm.nixosModules.microvm
            self.nixosModules.microvmGuest
          ];
        };

      # Force both the system closure and the hypervisor runner to evaluate; discard context so the
      # check builds on the host without building the aarch64-linux closure.
      guestDrvs =
        g:
        map builtins.unsafeDiscardStringContext [
          g.config.system.build.toplevel.drvPath
          g.config.microvm.declaredRunner.drvPath
        ];

      # Coverage: host-store + ephemeral (default), per-VM EROFS + persistent, tmpfs home, and the
      # vfkit runner (needs matching aarch64 guest + darwin vmHostPackages, set inside guest.nix).
      variants = [
        (mkGuest "aarch64-linux" (mkSpec { }))
        (mkGuest "aarch64-linux" (mkSpec {
          storeBacking = "image";
          persistent = true;
        }))
        (mkGuest "aarch64-linux" (mkSpec {
          homeBacking = "tmpfs";
        }))
        (mkGuest "aarch64-linux" (mkSpec {
          hypervisor = "vfkit";
        }))
        diskOverlayGuest # ephemeral + disk-backed writable store overlay (store.img, wiped on exit)
        secretsGuest # secret injection wired (inject-secrets service + injected-secrets share)
        secretsEnvGuest # envName secret target (environment.d + injected-env.sh)
        guestSSHGuest # guest sshd enabled + authorized key placed
      ];

      # ── New-functionality test guests + wiring assertions ───────────────────────
      # Secret injection: a file-target secret exercises the guest inject-secrets service and
      # the auto-added /run/injected-secrets share (host-side staging is checked via `vm-helper`).
      secretsGuest = mkGuest "aarch64-linux" (mkSpec {
        secrets = [
          {
            db = "/tmp/test.kdbx";
            keychainDbPass = "test-svc";
            entry = "Test/Entry";
            attribute = "password";
            target = {
              filePath = ".claude/.credentials.json";
              envName = null;
            };
          }
        ];
      });
      # envName target: exercises the shellInit/environment.d side of inject-secrets, and is the
      # fixture the inject-secrets-before-multi-user-target ordering check below runs against —
      # vm-run's boot-ready signal is "multi-user.target reached" on the console, so if
      # inject-secrets can still be running after that point, a command injected right at
      # boot-ready can see the secret's env var unset (confirmed in practice: identical launches
      # of the same VM, no sleep, read $VAR as present on one boot and empty on the next).
      secretsEnvGuest = mkGuest "aarch64-linux" (mkSpec {
        secrets = [
          {
            db = "/tmp/test.kdbx";
            keychainDbPass = "test-svc";
            entry = "Test/Entry";
            attribute = "password";
            target = {
              filePath = null;
              envName = "TEST_TOKEN";
            };
          }
        ];
      });
      # forwardSshAgent = false ⇒ the ssh-agent-bridge-ready gate must NOT be created.
      noSshGuest = mkGuest "aarch64-linux" (mkSpec {
        forwardSshAgent = false;
      });
      baseGuest = mkGuest "aarch64-linux" (mkSpec { }); # forwardSshAgent = true (default)
      # storeOverlayBacking = "disk" on an ephemeral VM ⇒ a store.img volume backs the overlay.
      diskOverlayGuest = mkGuest "aarch64-linux" (mkSpec {
        storeOverlayBacking = "disk";
      });
      # persistent ⇒ store.img regardless of storeOverlayBacking (boot-surviving cache).
      persistentGuest = mkGuest "aarch64-linux" (mkSpec {
        persistent = true;
      });
      # guestSSH.enable ⇒ sshd runs and the authorized key is placed on the guest user.
      guestSSHTestKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5TESTKEY tester@host";
      guestSSHGuest = mkGuest "aarch64-linux" (mkSpec {
        guestSSH = {
          enable = true;
          authorizedKeys = [ guestSSHTestKey ];
        };
      });

      # Throws (failing the check) if any wiring invariant regresses.
      microvmWiringOk =
        let
          conditions = {
            "inject-secrets service present when secrets set" =
              secretsGuest.config.systemd.services ? inject-secrets;
            "injected-secrets share added when secrets set" = lib.any (
              s: s.tag == "injected-secrets"
            ) secretsGuest.config.microvm.shares;
            # vm-run's boot-ready signal is "multi-user.target reached" on the console — if
            # inject-secrets isn't ordered before that target, a command injected right at
            # boot-ready can race it and see an envName secret's env var still unset.
            "inject-secrets orders before multi-user.target (boot-ready race)" =
              lib.elem "multi-user.target" secretsEnvGuest.config.systemd.services.inject-secrets.before;
            "ssh-agent-bridge-ready present when forwarding" =
              baseGuest.config.systemd.services ? ssh-agent-bridge-ready;
            "ssh-agent-bridge-ready absent when not forwarding" =
              !(noSshGuest.config.systemd.services ? ssh-agent-bridge-ready);
            "github.com knownHost pre-trusted" = baseGuest.config.programs.ssh.knownHosts ? "github.com";
            "guest sshd enabled when guestSSH.enable" = guestSSHGuest.config.services.openssh.enable;
            "guest authorized key placed when guestSSH.enable" =
              lib.elem guestSSHTestKey guestSSHGuest.config.users.users.tester.openssh.authorizedKeys.keys;
            "guest sshd absent by default" = !baseGuest.config.services.openssh.enable;
            "writable store overlay on tmpfs by default (no store.img)" =
              !(lib.any (v: v.image == "store.img") baseGuest.config.microvm.volumes);
            "store.img backs overlay when ephemeral + storeOverlayBacking=disk" = lib.any (
              v: v.image == "store.img" && v.mountPoint == "/nix/.rw-store"
            ) diskOverlayGuest.config.microvm.volumes;
            "persistent VM still gets store.img" = lib.any (
              v: v.image == "store.img"
            ) persistentGuest.config.microvm.volumes;
            # Disk-backed store overlay ⇒ build scratch is disk-backed too (root is a RAM tmpfs).
            "scratch (/tmp, /var/tmp, build-dir) on store.img when overlay on disk" =
              let
                c = diskOverlayGuest.config;
              in
              c.fileSystems."/tmp".device == "/nix/.rw-store/tmp"
              && c.fileSystems."/var/tmp".device == "/nix/.rw-store/var-tmp"
              && c.nix.settings.build-dir == "/nix/.rw-store/builds";
            "scratch on store.img for a persistent VM" =
              persistentGuest.config.fileSystems."/tmp".device == "/nix/.rw-store/tmp";
            # Ordered before tmp.mount (a local-fs member), a unit with default dependencies
            # (After=sysinit.target) closes a loop: local-fs -> tmp.mount -> unit -> sysinit -> local-fs.
            "scratch-on-disk-prepare opts out of default deps (ordering cycle)" =
              (diskOverlayGuest.config.systemd.services.scratch-on-disk-prepare.unitConfig.DefaultDependencies
                or true
              ) == false;
            "scratch stays on the root tmpfs when overlay is tmpfs" =
              !(baseGuest.config.fileSystems ? "/tmp") && !(baseGuest.config.nix.settings ? build-dir);
          };
          failures = lib.attrNames (lib.filterAttrs (_: ok: !ok) conditions);
        in
        if failures == [ ] then
          true
        else
          throw "microvm wiring regressed: ${lib.concatStringsSep "; " failures}";

      # ── mkMicrovmFleet lib helper check ─────────────────────────────────────────
      # Build a sample host with two VMs, run the helper, and assert its outputs.
      fleetHost = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          home-manager.nixosModules.home-manager
          self.nixosModules.options
          self.nixosModules.microvms
          {
            custom.username = "tester";
            custom.microvms.alpha.vsockPort = 1024;
            custom.microvms.beta.vsockPort = 1025;
          }
        ];
      };
      # Two VMs that omit vsockPort → each gets a deterministic auto-derived port; used to
      # regress the auto-allocation default (in range, distinct) without hand-assigned ports.
      autoVsockHost = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = { inherit inputs; };
        modules = [
          home-manager.nixosModules.home-manager
          self.nixosModules.options
          self.nixosModules.microvms
          {
            custom.username = "tester";
            custom.microvms.one = { };
            custom.microvms.two = { };
          }
        ];
      };
      fleet = mkMicrovmFleet {
        inherit inputs;
        hosts = {
          testhost = {
            system = "x86_64-linux";
            class = "nixos";
          };
        };
        builtHosts = {
          testhost = fleetHost;
        };
        includeBuilder = false;
      };
      fleetOk =
        let
          autoVms = autoVsockHost.config.custom.microvms;
          inVsockRange = p: p != null && p >= 20000 && p <= 29999;
          conditions = {
            "guestConfigs has alpha" = fleet.guestConfigs ? alpha;
            "guestConfigs has beta" = fleet.guestConfigs ? beta;
            "packages has microvm-alpha" = fleet.packages.x86_64-linux ? "microvm-alpha";
            "packages has microvm-beta" = fleet.packages.x86_64-linux ? "microvm-beta";
            "checks has microvms-eval" = fleet.checks.x86_64-linux ? microvms-eval;
            "vsock auto-derived in range (one)" = inVsockRange autoVms.one.vsockPort;
            "vsock auto-derived in range (two)" = inVsockRange autoVms.two.vsockPort;
            "vsock auto ports distinct" = autoVms.one.vsockPort != autoVms.two.vsockPort;
          };
          failures = lib.attrNames (lib.filterAttrs (_: ok: !ok) conditions);
        in
        if failures == [ ] then
          true
        else
          throw "mkMicrovmFleet regressed: ${lib.concatStringsSep "; " failures}";

      # Host-side assertions on extraShares (virtiofs tags, guest mount points). Each case builds a
      # standalone host and keeps only OUR failed assertions (message starts "microVM '"), since a
      # bare host fails unrelated NixOS ones (no root fs). `expect` = null means no assertion fires.
      shareAssertionFailures =
        let
          share =
            mp: extra:
            {
              source = "/srv/x";
              mountPoint = mp;
            }
            // extra;
          tag36 = lib.concatStrings (lib.replicate 36 "a");
          cases = [
            {
              name = "distinct shares";
              shares = [
                (share "/mnt/a" { })
                (share "/mnt/b" { })
              ];
              expect = null;
            }
            {
              name = "read-only share";
              shares = [ (share "/mnt/a" { readOnly = true; }) ];
              expect = null;
            }
            {
              name = "tag of exactly 36";
              shares = [ (share "/mnt/a" { tag = tag36; }) ];
              expect = null;
            }
            {
              name = "same basename";
              shares = [
                (share "/home/a/src" { })
                (share "/home/b/src" { })
              ];
              expect = "duplicate virtiofs tag";
            }
            {
              name = "same explicit tag";
              shares = [
                (share "/mnt/a" { tag = "t"; })
                (share "/mnt/b" { tag = "t"; })
              ];
              expect = "duplicate virtiofs tag";
            }
            {
              name = "tag of launchmount";
              shares = [ (share "/mnt/a" { tag = "launchmount"; }) ];
              expect = "reserved virtiofs tag";
            }
            {
              name = "tag of ro-store";
              shares = [ (share "/mnt/a" { tag = "ro-store"; }) ];
              expect = "reserved virtiofs tag";
            }
            {
              name = "basename of injected-secrets";
              shares = [ (share "/x/injected-secrets" { }) ];
              expect = "reserved virtiofs tag";
            }
            {
              name = "tag of 37";
              shares = [ (share "/mnt/a" { tag = tag36 + "a"; }) ];
              expect = "longer than 36";
            }
            {
              name = "empty tag";
              shares = [ (share "/" { }) ];
              expect = "empty virtiofs tag";
            }
            {
              name = "mounted on /home";
              shares = [ (share "/home" { }) ];
              expect = "mount point";
            }
            {
              name = "mounted on launch slot";
              shares = [ (share "/mnt/host" { }) ];
              expect = "mount point";
            }
            {
              name = "mounted on ro-store";
              shares = [ (share "/nix/.ro-store" { }) ];
              expect = "mount point";
            }
            {
              name = "same mount point twice";
              shares = [
                (share "/mnt/a" { })
                (share "/mnt/a" { tag = "other"; })
              ];
              expect = "mount point";
            }
          ];
          failed =
            shares:
            map (a: a.message) (
              lib.filter (a: !a.assertion && lib.hasPrefix "microVM '" a.message)
                (mkStandaloneHost {
                  inherit inputs;
                  modules = [
                    {
                      custom.username = "tester";
                      custom.microvms.t.extraShares = shares;
                    }
                  ];
                }).config.assertions
            );
          verdict =
            c:
            let
              got = failed c.shares;
            in
            if c.expect == null then
              lib.optional (got != [ ]) "${c.name}: unexpected: ${lib.concatStringsSep " | " got}"
            else
              lib.optional (
                !(lib.any (lib.hasInfix c.expect) got)
              ) "${c.name}: no assertion containing '${c.expect}' (got: ${toString got})";
        in
        lib.concatMap verdict cases;

      # Name-derived option defaults (MAC, vsock port). Expected values come from an independent
      # computation (python hashlib: sha256(name); MAC = "02:" + hex bytes 1..5; port = 20000 +
      # int(first 6 hex digits) mod 10000), so a change to the derivation or a refactor of its
      # helpers fails here. Explicit overrides must win over the derived value.
      derivedDefaultFailures =
        let
          # Port collisions: only VMs that forward the agent count against each other.
          collides =
            vms:
            lib.any (a: !a.assertion && lib.hasInfix "colliding vsockPorts" a.message) (
              (mkStandaloneHost {
                inherit inputs;
                modules = [
                  {
                    custom.username = "tester";
                    custom.microvms = vms;
                  }
                ];
              }).config.assertions
            );
          collisionFailures =
            lib.optional (
              !collides {
                a.vsockPort = 5000;
                b.vsockPort = 5000;
              }
            ) "two forwarding VMs on one port must fail the collision assertion"
            ++ lib.optional (collides {
              a.vsockPort = 5000;
              b = {
                vsockPort = 5000;
                forwardSshAgent = false;
              };
            }) "a non-forwarding VM must not count toward a port collision";
          host = mkStandaloneHost {
            inherit inputs;
            modules = [
              {
                custom.username = "tester";
                custom.microvms.claude = { };
                custom.microvms.smoke = { };
                custom.microvms.t = { };
                custom.microvms.pinned = {
                  vsockPort = 4242;
                  mac = "02:00:00:00:00:01";
                };
                custom.microvms.noagent.forwardSshAgent = false;
              }
            ];
          };
          vms = host.config.custom.microvms;
          cases = [
            {
              n = "claude";
              mac = "02:57:d0:9d:b2:3e";
              port = 29680;
            }
            {
              n = "smoke";
              mac = "02:d5:88:cb:41:b8";
              port = 26808;
            }
            {
              n = "t";
              mac = "02:b9:8a:4d:a3:1a";
              port = 24170;
            }
          ];
          verdict =
            c:
            lib.optional (vms.${c.n}.mac != c.mac) "${c.n}: mac ${vms.${c.n}.mac} != ${c.mac}"
            ++ lib.optional (
              vms.${c.n}.vsockPort != c.port
            ) "${c.n}: vsockPort ${toString vms.${c.n}.vsockPort} != ${toString c.port}";
        in
        lib.concatMap verdict cases
        ++ lib.optional (vms.pinned.vsockPort != 4242) "pinned: explicit vsockPort was overridden"
        ++ lib.optional (vms.pinned.mac != "02:00:00:00:00:01") "pinned: explicit mac was overridden"
        ++ lib.optional (
          vms.noagent.vsockPort != null
        ) "noagent: vsockPort must be null without forwardSshAgent"
        ++ collisionFailures;

      # Instantiate a minimal NixOS host that includes the microvms module, to extract the
      # host-side `vm` helper (nix-vm) for black-box CLI tests without a consumer flake.
      # Linux-only (nixosSystem); on Linux the darwin-only builder helper is absent, so the
      # `vm builder` macOS-only gate is exercised too.
      vmHelperFor =
        hostSys:
        let
          host = nixpkgs.lib.nixosSystem {
            system = hostSys;
            specialArgs = { inherit inputs; };
            modules = [
              home-manager.nixosModules.home-manager
              self.nixosModules.options
              self.nixosModules.microvms
              {
                custom.username = "tester";
                custom.microvms.smoke.vsockPort = 9999;
                # Grants secrets + agent + shares by default so the CLI suite can assert default
                # trust resolution (= "secrets agent shares") and that --isolated overrides it.
                custom.microvms.smoke.trust.default = [
                  "secrets"
                  "agent"
                  "shares"
                ];
                # A defaultMount lets the suite assert the shares token pulls it in (and --isolated
                # / a non-shares grant withholds it, while --mount overrides it).
                custom.microvms.smoke.defaultMount = "/tmp";
                # A secret forces the host-side staging into the baked `nix-vm` wrapper. On a
                # Linux host this exercises the secret-tool branch (bash -n via writeShellScriptBin).
                custom.microvms.smoke.secrets = [
                  {
                    db = "/tmp/test.kdbx";
                    keychainDbPass = "test-svc";
                    entry = "Test/Entry";
                    target.filePath = ".secret";
                  }
                  {
                    # An envName secret gives `vm doctor --secrets` a variable name to check.
                    command = "echo unused";
                    target.envName = "SMOKE_TOKEN";
                  }
                ];
              }
            ];
          };
        in
        lib.findFirst (p: (p.name or "") == "nix-vm")
          (throw "nix-vm helper not found in environment.systemPackages")
          host.config.environment.systemPackages;

      checkSystems = [
        "aarch64-darwin"
        "x86_64-linux"
      ];
      selfChecks = lib.genAttrs checkSystems (
        hostSys:
        let
          pkgs = nixpkgs.legacyPackages.${hostSys};
          drvs = lib.concatMap guestDrvs variants;
        in
        {
          microvm-guest-eval = pkgs.runCommand "microvm-guest-eval" { } ''
            printf '%s\n' ${lib.escapeShellArgs drvs} > "$out"
          '';

          # Assert the secret-injection + ssh-agent-race wiring invariants (eval-only).
          microvm-wiring = pkgs.runCommand "microvm-wiring" { } (
            assert microvmWiringOk;
            ''
              echo "microvm secret-injection + ssh-agent wiring OK" > "$out"
            ''
          );

          # The live smoke suite can't run in the sandbox (needs a real hypervisor + network),
          # so it isn't a runnable check — but syntax-check it so a broken edit fails CI.
          microvm-share-assertions = pkgs.runCommand "microvm-share-assertions" { } ''
            ${lib.optionalString (shareAssertionFailures != [ ]) ''
              printf '%s\n' ${lib.escapeShellArgs shareAssertionFailures} >&2
              exit 1
            ''}
            touch "$out"
          '';

          microvm-derived-defaults = pkgs.runCommand "microvm-derived-defaults" { } ''
            ${lib.optionalString (derivedDefaultFailures != [ ]) ''
              printf '%s\n' ${lib.escapeShellArgs derivedDefaultFailures} >&2
              exit 1
            ''}
            touch "$out"
          '';

          vm-smoke-syntax = pkgs.runCommand "vm-smoke-syntax" { nativeBuildInputs = [ pkgs.bash ]; } ''
            bash -n ${./tests/vm-smoke-suite.sh}
            bash -n ${./tests/linux-host-suite.sh}
            touch "$out"
          '';

          # Unit regression for the SSH-agent relay staleness decision (agent-bridge-lib.sh):
          # a live relay pointing at a rotated-away host agent socket must be restarted, not
          # reused. Pure filesystem + a throwaway unix socket — no VM. See tests/agent-bridge-suite.sh.
          agent-bridge =
            pkgs.runCommand "agent-bridge"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.python3
                  pkgs.socat
                  pkgs.procps # ps, used by _agent_relay_kill
                ];
                # The relay test binds a loopback TCP port.
                __darwinAllowLocalNetworking = true;
              }
              ''
                bash ${./tests/agent-bridge-suite.sh} ${./modules/microvms/agent-bridge-lib.sh}
                touch "$out"
              '';

          # Unit regression for the sandy box-registry helpers (sandy-lib.sh): id generation,
          # box-record round-trip, resolve-by-id/name, and dead-pid prune. Pure filesystem + a
          # scratch SANDY_HOME — no VM. See tests/sandy-suite.sh.
          sandy =
            pkgs.runCommand "sandy"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.gnused
                  pkgs.procps # pgrep, for the _sandy_guest_alive liveness check
                ];
              }
              ''
                bash ${./tests/sandy-suite.sh} ${./modules/microvms/sandy-lib.sh}
                touch "$out"
              '';

          # Unit regression for home.gitRefresh's per-repo update step (git-refresh-lib.sh): the
          # default branch must advance even when a dirty feature branch is checked out, a dirty
          # checked-out default warns, a diverged default is never force-updated, submodules stay
          # synced on clean trees, and subrepos pull on clean default or warn when behind. Throwaway
          # local git repos, no network. See tests/git-refresh-suite.sh.
          git-refresh =
            pkgs.runCommand "git-refresh"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.git
                  pkgs.git-subrepo
                ];
              }
              ''
                bash ${./tests/git-refresh-suite.sh} ${./home-manager/git-refresh-lib.sh}
                touch "$out"
              '';

          # Eval check for home.gitClone and home.gitRefresh module wiring: gitClone passes
          # --recurse-submodules, and gitRefresh wires git-subrepo and readOnly submodule updates.
          git-clone-wiring =
            let
              hmCfg =
                (home-manager.lib.homeManagerConfiguration {
                  inherit pkgs;
                  modules = [
                    self.homeModules.default
                    {
                      home.username = "tester";
                      home.homeDirectory = "/home/tester";
                      home.enableNixpkgsReleaseCheck = false;
                      home.gitClone = {
                        "work/normal".url = "git@github.com:example/normal.git";
                        "work/mirror" = {
                          url = "git@github.com:example/mirror.git";
                          readOnly = true;
                        };
                      };
                      home.gitRefresh.enable = true;
                    }
                  ];
                }).config;
              cloneScript = hmCfg.home.activation.gitClone.data;
              refreshScript = hmCfg.home.activation.gitRefresh.data;
              cases = {
                clone-has-recurse-submodules = lib.hasInfix "--recurse-submodules" cloneScript;
                refresh-wires-git-subrepo = lib.hasInfix "GIT_SUBREPO=" refreshScript;
                refresh-wires-timeout = lib.hasInfix "TIMEOUT=" refreshScript;
                refresh-readonly-updates-submodules = lib.hasInfix "submodule update --init --recursive" refreshScript;
              };
              failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) cases);
            in
            pkgs.runCommand "git-clone-wiring" { } ''
              ${lib.optionalString (failed != [ ]) ''
                echo "failed: ${lib.concatStringsSep ", " failed}" >&2
                exit 1
              ''}
              touch "$out"
            '';

          # Regression for modules/shared/default.nix: programs.zsh.shellInit lands in /etc/zshenv
          # on nix-darwin (non-interactive subshells with stripped PATH), so it must not run a bare
          # `direnv hook zsh`. programs.direnv.enable already wires the store-path hook into zshrc.
          shared-zsh-direnv =
            let
              evalShared =
                enableDirenv:
                (nixpkgs.lib.nixosSystem {
                  system = "x86_64-linux";
                  specialArgs = { inherit inputs; };
                  modules = [
                    home-manager.nixosModules.home-manager
                    self.nixosModules.options
                    self.nixosModules.shared
                    {
                      custom.username = "tester";
                      custom.enableDirenv = enableDirenv;
                    }
                  ];
                }).config;
              enabled = evalShared true;
              disabled = evalShared false;
              cases = {
                no-bare-direnv-in-shellInit = !(lib.hasInfix "direnv" enabled.programs.zsh.shellInit);
                keeps-local-bin-path = lib.hasInfix "$HOME/.local/bin" enabled.programs.zsh.shellInit;
                direnv-module-enabled = enabled.programs.direnv.enable && enabled.programs.direnv.nix-direnv.enable;
                direnv-module-opt-out =
                  !disabled.programs.direnv.enable && !disabled.programs.direnv.nix-direnv.enable;
              };
              failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) cases);
            in
            pkgs.runCommand "shared-zsh-direnv" { } ''
              ${lib.optionalString (failed != [ ]) ''
                echo "failed: ${lib.concatStringsSep ", " failed}" >&2
                exit 1
              ''}
              touch "$out"
            '';
        }
        # The PTY-driven console suite and the host-eval CLI suite are Linux-only: they need a
        # working /dev/ptmx and process tools inside the build sandbox. The GitHub macOS runner's
        # Nix sandbox denies PTY allocation (the suite hangs there), while Linux provides it — and
        # the console driver logic is OS-agnostic, so Linux coverage guards it fully.
        // lib.optionalAttrs (hostSys == "x86_64-linux") {
          # Behavioral regression suite for the `vm run` console driver (echo race, teardown,
          # exit-code propagation, stdout/stderr merge, fatal-boot detection) — drives the real
          # driver against fake PTY runners, no VM needed. See tests/console-run-suite.sh.
          vm-console-run =
            pkgs.runCommand "vm-console-run"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                ];
              }
              ''
                bash ${./tests/console-run-suite.sh} ${./modules/microvms/vm-console-run.py}
                touch "$out"
              '';

          # Behavioral regression suite for the `vm up` interactive console driver: exit-code
          # propagation, Ctrl-C forwarded to the guest as a byte (not a host signal that would kill
          # the sandbox), and stdin-EOF not killing a live guest. Drives the real driver against
          # fake PTY runners, no VM needed. See tests/console-up-suite.sh.
          vm-console-up =
            pkgs.runCommand "vm-console-up"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                ];
              }
              ''
                bash ${./tests/console-up-suite.sh} ${./modules/microvms/vm-console-up.py}
                touch "$out"
              '';

          # Black-box CLI dispatch tests for the `vm` helper (usage, unknown cmd, list,
          # doctor-skips-not-running, builder macOS-only gate). See tests/nix-vm-cli-suite.sh.
          vm-cli =
            pkgs.runCommand "vm-cli"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gnugrep
                  pkgs.procps
                ];
              }
              ''
                bash ${./tests/nix-vm-cli-suite.sh} ${vmHelperFor "x86_64-linux"}/bin/nix-vm ${./modules/microvms/doctor-secrets-check.sh}
                touch "$out"
              '';

          # mkMicrovmFleet: assert helper outputs, then build its own eval-check derivation
          # (an x86_64-linux derivation, hence Linux-only here to avoid a cross-system build).
          microvm-fleet-lib =
            assert fleetOk;
            fleet.checks.x86_64-linux.microvms-eval;
        }
      );
    in
    moduleOutputs
    // {
      # Consumer-facing helpers (input-free; callers pass their own inputs).
      lib = {
        inherit mkMicrovmFleet mkStandaloneHost;
      };

      checks = selfChecks;

      # `nix fmt` — format all .nix files (nixfmt itself doesn't recurse; wrap it with find).
      formatter = lib.genAttrs checkSystems (
        s:
        let
          pkgs = nixpkgs.legacyPackages.${s};
        in
        pkgs.writeShellScriptBin "fmt" ''
          set -eu
          [ "$#" -eq 0 ] && set -- .
          ${pkgs.findutils}/bin/find "$@" -name '*.nix' -not -path '*/.git/*' \
            -exec ${pkgs.nixfmt}/bin/nixfmt {} +
        ''
      );
    };
}
