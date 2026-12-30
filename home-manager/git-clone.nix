# home-manager/git-clone.nix
# Declaratively clone mutable git repositories into the home directory.
# Each entry is cloned once if its target is absent, then left untouched —
# home-manager does not manage the working copy afterwards.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
{
  options.home.gitClone = mkOption {
    default = { };
    description = ''
      Git repositories to clone, keyed by path relative to $HOME.
      Cloned on activation only when the target does not already exist.
    '';
    example = literalExpression ''
      {
        "Developer/main-repo".url = "git@github.com:yourorg/main-repo.git";
        "Developer/secondary-repo".url = "git@github.com:yourorg/secondary-repo.git";
      }
    '';
    type = types.attrsOf (
      types.submodule {
        options.url = mkOption {
          type = types.str;
          description = "Git remote URL to clone from.";
        };
        options.depth = mkOption {
          type = types.nullOr types.int;
          default = null;
          description = "Shallow-clone depth. When set, clones with --depth <n> --single-branch.";
        };
        options.readOnly = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Treat as a read-only mirror you never edit locally. On activation, gitRefresh
            hard-resets it to the upstream tip (discarding local commits and tracked edits;
            untracked files are kept) instead of the safe fast-forward used for normal repos.
            This lands on the remote tip even across force-pushes and shallow clones.
          '';
        };
      }
    );
  };

  config = mkIf (config.home.gitClone != { }) {
    # After linkGeneration, so the home.file links (.zshrc and similar) are in place before any
    # clone starts. A slow or failed clone then cannot keep the dotfiles from activation.
    home.activation.gitClone =
      hm.dag.entryAfter
        [
          "writeBoundary"
          "linkGeneration"
        ]
        (
          ''
            # BatchMode/ConnectTimeout/ServerAlive so a slow or unreachable SSH endpoint fails fast
            # instead of hanging activation (and, in a microVM guest, the whole boot) — see the timeout
            # wrapper below for the agent-hang backstop.
            export GIT_SSH_COMMAND="${
              if pkgs.stdenv.isDarwin then "/usr/bin/ssh" else "${pkgs.openssh}/bin/ssh"
            } -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3"
            ${optionalString pkgs.stdenv.isDarwin ''
              if [ -z "''${SSH_AUTH_SOCK:-}" ]; then
                SSH_AUTH_SOCK=$(/bin/launchctl asuser "$(id -u)" /bin/launchctl getenv SSH_AUTH_SOCK 2>/dev/null || true)
                export SSH_AUTH_SOCK
              fi
            ''}
            if [ -z "''${SSH_AUTH_SOCK:-}" ]; then
              echo "gitClone: WARNING SSH_AUTH_SOCK not set — SSH URL clones will fail."
            fi
          ''
          + concatStringsSep "\n" (
            mapAttrsToList (relPath: repo: ''
              target="$HOME/${relPath}"
              if [ ! -e "$target/.git" ]; then
                $VERBOSE_ECHO "gitClone: ${repo.url} -> ${relPath}"
                # Hard wall-clock cap: a hung SSH agent (a not-yet-live forwarded-agent relay) makes
                # `git clone` block indefinitely with no ssh-level timeout. Bounding it here guarantees
                # activation — and a microVM boot — can never stall on a clone; it just warns and moves on.
                $DRY_RUN_CMD ${pkgs.coreutils}/bin/timeout 120 ${pkgs.git}/bin/git clone --recurse-submodules ${
                  optionalString (repo.depth != null) "--depth ${toString repo.depth} --single-branch"
                } ${escapeShellArg repo.url} "$target" \
                  || echo "gitClone: WARNING failed to clone ${relPath} (timed out or errored)"
              fi
            '') config.home.gitClone
          )
        );
  };
}
