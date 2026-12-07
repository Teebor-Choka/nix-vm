# modules/microvms/lib.nix
# Pure helpers for the host-side microvms module: no pkgs, no config, so they unit-test
# through the option defaults and assertions they feed (see the flake's derived-defaults and
# share-assertion checks).
{ lib }:
with lib;
rec {
  # Launch-time trust tokens the `vm` helper can grant. Single source of truth: feeds both the
  # `trust.default` option enum (Nix) and the baked `VALID_TRUST_TOKENS` (bash).
  trustTokens = [
    "secrets"
    "agent"
    "shares"
  ];

  # Per-VM virtiofs tags the Linux helper serves read-only (name → space list).
  shareTag = s: if s.tag != "" then s.tag else baseNameOf s.mountPoint;
  # Tags and guest mount points the module claims for its own shares (guest.nix): /nix/store, the
  # injected-secrets staging area and the launch-mount slot, plus /home (tmpfs or home.img).
  reservedTags = [
    "ro-store"
    "injected-secrets"
    "launchmount"
  ];
  reservedMounts =
    spec:
    [
      "/home"
      "/nix/.ro-store"
      "/run/injected-secrets"
    ]
    ++ optional spec.launchMount spec.launchMountPoint;
  # The virtio-fs config space holds a 36-byte tag.
  maxShareTag = 36;
  shareMount = s: removeSuffix "/" s.mountPoint;
  # extraShares checks for one VM: every share's tag and mount point must be usable and must not
  # collide with another share or with the module's own. A clash fails at eval time with a clear
  # message instead of a module-system conflict or a guest that mounts the wrong share.
  shareAssertions =
    name: spec:
    let
      pre = "microVM '${name}': extraShares";
      tags = map shareTag spec.extraShares;
      mounts = map shareMount spec.extraShares;
      dups = xs: unique (filter (x: count (y: y == x) xs > 1) xs);
    in
    concatLists (
      imap0 (
        i: s:
        let
          t = shareTag s;
        in
        [
          {
            assertion = t != "";
            message = "${pre}[${toString i}] has an empty virtiofs tag (mountPoint '${s.mountPoint}' has no basename); set 'tag'.";
          }
          {
            assertion = stringLength t <= maxShareTag;
            message = "${pre}[${toString i}] tag '${t}' is longer than ${toString maxShareTag} bytes, the virtio-fs limit; set a shorter 'tag'.";
          }
          {
            assertion = !(elem t reservedTags);
            message = "${pre}[${toString i}] tag '${t}' is a reserved virtiofs tag (${concatStringsSep ", " reservedTags}); set a different 'tag'.";
          }
          {
            assertion = !(elem (shareMount s) (reservedMounts spec));
            message = "${pre}[${toString i}] mount point '${s.mountPoint}' is used by the module itself (${concatStringsSep ", " (reservedMounts spec)}); mount the share elsewhere.";
          }
        ]
      ) spec.extraShares
    )
    ++ [
      {
        assertion = dups tags == [ ];
        message = "${pre} have duplicate virtiofs tag(s): ${concatStringsSep ", " (dups tags)}. Tags default to the mountPoint basename; set a distinct 'tag' on each share.";
      }
      {
        assertion = dups mounts == [ ];
        message = "${pre} use one mount point twice: ${concatStringsSep ", " (dups mounts)}.";
      }
    ];

  # Stable, deterministic locally-administered MAC from the VM name
  nameMac =
    name:
    let
      h = builtins.hashString "sha256" name;
      o = i: substring (i * 2) 2 h;
    in
    "02:${o 1}:${o 2}:${o 3}:${o 4}:${o 5}";

  # Deterministic host-side vsock port / CID for a VM, derived from its name so the consumer
  # needn't hand-assign (and hand-deconflict) ports. Range 20000–29999 clears privileged and
  # common service ports plus the macOS ephemeral range (49152+); a per-host assertion (see
  # config below) catches the rare hash collision. Setting vsockPort explicitly overrides this.
  hexToInt = fromHexString;
  autoVsockPort =
    name:
    let
      n = hexToInt (substring 0 6 (builtins.hashString "sha256" name));
    in
    20000 + (n - (n / 10000) * 10000); # 20000 + (n mod 10000)
}
