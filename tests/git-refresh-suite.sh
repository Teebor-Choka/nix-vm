#!/usr/bin/env bash
# Unit tests for home.gitRefresh's per-repo update step (git-refresh-lib.sh), against throwaway
# local git repos — no network. Runs in the Nix build sandbox.
#
# Usage: git-refresh-suite.sh <path-to-git-refresh-lib.sh>
set -uo pipefail
lib=${1:?usage: git-refresh-suite.sh <git-refresh-lib.sh>}

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
# shellcheck source=/dev/null
. "$lib"

pass=0; fail=0
check() { # <label> <want> <got>
  if [ "$2" = "$3" ]; then echo "✓ $1"; pass=$((pass+1))
  else echo "✗ $1 (want '$2', got '$3')"; fail=$((fail+1)); fi
}
has() { # <label> <needle> <haystack>
  case $3 in *"$2"*) echo "✓ $1"; pass=$((pass+1));; *) echo "✗ $1 (no '$2' in: $3)"; fail=$((fail+1));; esac
}
lacks() { # <label> <needle> <haystack>
  case $3 in *"$2"*) echo "✗ $1 (unexpected '$2' in: $3)"; fail=$((fail+1));; *) echo "✓ $1"; pass=$((pass+1));; esac
}

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

commit() { # <repo> <file> <content> — add a commit
  printf '%s\n' "$3" > "$1/$2"; git -C "$1" add "$2"; git -C "$1" commit -q -m "$2: $3"
}

# new_case <name> — origin (bare) + pusher + consumer clone, all on main with one commit.
new_case() {
  c=$root/$1; mkdir -p "$c"
  git init -q --bare -b main "$c/origin.git"
  git init -q -b main "$c/pusher"
  git -C "$c/pusher" remote add origin "$c/origin.git"
  commit "$c/pusher" base.txt base
  git -C "$c/pusher" push -q origin main
  git clone -q "$c/origin.git" "$c/repo"
}
advance_origin() { # <n> — push n new commits to origin main
  for i in $(seq "$1"); do commit "$c/pusher" "up$i.txt" "up$i"; done
  git -C "$c/pusher" push -q origin main
}
refresh() { # fetch (as the module does), then run the update step; capture both streams
  git -C "$c/repo" fetch -q --prune origin
  out=$(git_refresh_update "$c/repo" "myrepo" 2>&1); rc=$?
}
head_of() { git -C "$c/repo" rev-parse "$1"; }

# 1) clean on default, behind: fast-forwards the checked-out branch.
new_case clean-default; advance_origin 2; refresh
check "clean default: HEAD == origin/main" "$(head_of origin/main)" "$(head_of HEAD)"
check "clean default: exit 0" 0 "$rc"
lacks "clean default: no warning" WARNING "$out"

# 2) dirty on default, behind by 2: fetch only, loud warning, tree and ref untouched.
new_case dirty-default; advance_origin 2
echo wip >> "$c/repo/base.txt"; before=$(head_of HEAD); refresh
check "dirty default: HEAD unchanged" "$before" "$(head_of HEAD)"
check "dirty default: edit preserved" "base
wip" "$(cat "$c/repo/base.txt")"
has "dirty default: warns with count" "myrepo: main is 2 commits behind origin" "$out"
has "dirty default: warning is loud" WARNING "$out"
check "dirty default: warning is one line" 1 "$(printf '%s\n' "$out" | grep -c 'commits behind')"
check "dirty default: exit 0" 0 "$rc"

# 3) dirty on default but already current: no behind-warning.
new_case dirty-current; echo wip >> "$c/repo/base.txt"; refresh
lacks "dirty current default: no behind-warning" "commits behind" "$out"

# 4) dirty on a feature branch, default behind: default ref fast-forwarded, tree untouched.
new_case dirty-feature; advance_origin 3
git -C "$c/repo" checkout -q -b feat; commit "$c/repo" feat.txt feat
echo wip >> "$c/repo/feat.txt"; feat_head=$(head_of HEAD); refresh
check "dirty feature: local main == origin/main" "$(head_of origin/main)" "$(head_of main)"
check "dirty feature: still on feat" feat "$(git -C "$c/repo" branch --show-current)"
check "dirty feature: feat HEAD unchanged" "$feat_head" "$(head_of HEAD)"
check "dirty feature: edit preserved" "feat
wip" "$(cat "$c/repo/feat.txt")"
check "dirty feature: no main files leaked into tree" "no" "$([ -e "$c/repo/up1.txt" ] && echo yes || echo no)"
lacks "dirty feature: no warning" WARNING "$out"

# 5) clean on a feature branch, default behind: default ref fast-forwarded too.
new_case clean-feature; advance_origin 1
git -C "$c/repo" checkout -q -b feat; commit "$c/repo" feat.txt feat; refresh
check "clean feature: local main == origin/main" "$(head_of origin/main)" "$(head_of main)"

# 6) diverged default (checked-out branch is a feature): never force-updated, warns.
new_case diverged; git -C "$c/repo" checkout -q -b feat
commit "$c/repo" local.txt local-main-work
git -C "$c/repo" branch -f main HEAD; advance_origin 1; main_before=$(head_of main); refresh
check "diverged: local main untouched" "$main_before" "$(head_of main)"
has "diverged: warns" "myrepo: main has diverged from origin/main" "$out"
has "diverged: warning is loud" WARNING "$out"
check "diverged: exit 0" 0 "$rc"

# 7) local default ahead of origin (unpushed work): left alone, no warning.
new_case ahead
commit "$c/repo" mine.txt mine; git -C "$c/repo" checkout -q -b feat
main_before=$(head_of main); refresh
check "ahead: local main untouched" "$main_before" "$(head_of main)"
lacks "ahead: no warning" WARNING "$out"

# 8) detached HEAD, default behind: default ref still fast-forwarded, HEAD stays put.
new_case detached; advance_origin 1
git -C "$c/repo" checkout -q --detach; det=$(head_of HEAD); refresh
check "detached: local main == origin/main" "$(head_of origin/main)" "$(head_of main)"
check "detached: HEAD unchanged" "$det" "$(head_of HEAD)"

# 9) no origin/HEAD: default falls back to origin/main.
new_case no-head; advance_origin 1
git -C "$c/repo" remote set-head origin -d >/dev/null
git -C "$c/repo" checkout -q -b feat; refresh
check "no origin/HEAD: main fast-forwarded" "$(head_of origin/main)" "$(head_of main)"

# 10) DRY_RUN_CMD=echo: nothing is modified.
new_case dry; advance_origin 1; git -C "$c/repo" checkout -q -b feat
main_before=$(head_of main); DRY_RUN_CMD=echo refresh; unset DRY_RUN_CMD
check "dry run: main untouched" "$main_before" "$(head_of main)"

# 11) clean on a feature branch already merged (ancestor of origin/main): retargeted to main.
new_case retarget-merged; git -C "$c/repo" checkout -q -b feat; commit "$c/repo" feat.txt feat
git -C "$c/repo" push -q origin feat:main; git -C "$c/pusher" pull -q origin main; refresh
check "retarget merged: on main" main "$(git -C "$c/repo" branch --show-current)"
check "retarget merged: HEAD == origin/main" "$(head_of origin/main)" "$(head_of HEAD)"
check "retarget merged: feat branch kept" yes "$(git -C "$c/repo" show-ref -q --verify refs/heads/feat && echo yes || echo no)"
has "retarget merged: says so" "retargeted feat -> main" "$out"

# 12) clean on a squash-merged feature branch (not an ancestor): retargeted when gh reports a merged
#     PR whose head is this commit. A fake gh prints $FAKE_GH_OIDS.
fakebin=$root/fakebin; mkdir -p "$fakebin"
printf '#!/bin/sh\nprintf "%%s\\n" $FAKE_GH_OIDS\n' > "$fakebin/gh"; chmod +x "$fakebin/gh"
squash_case() { # <name> — feat has 2 commits; main gets a squash of them plus one more commit
  new_case "$1"; git -C "$c/repo" checkout -q -b feat
  commit "$c/repo" a.txt a1; commit "$c/repo" b.txt b1
  printf '%s\n' a1 > "$c/pusher/a.txt"; printf '%s\n' b1 > "$c/pusher/b.txt"
  git -C "$c/pusher" add a.txt b.txt; git -C "$c/pusher" commit -q -m squash; advance_origin 1
}
squash_case retarget-squash
FAKE_GH_OIDS="deadbeef $(head_of HEAD)" GH=$fakebin/gh refresh
check "retarget squash: on main" main "$(git -C "$c/repo" branch --show-current)"
check "retarget squash: HEAD == origin/main" "$(head_of origin/main)" "$(head_of HEAD)"

# 13) clean on a feature branch with unmerged work: stays put, says why. No gh at all fails closed.
new_case stay-unmerged; advance_origin 1
git -C "$c/repo" checkout -q -b feat; commit "$c/repo" feat.txt feat; feat_head=$(head_of HEAD)
GH=/nonexistent/gh refresh
check "stay unmerged: still on feat" feat "$(git -C "$c/repo" branch --show-current)"
check "stay unmerged: HEAD unchanged" "$feat_head" "$(head_of HEAD)"
has "stay unmerged: reports" "feat has commits not on origin/main - staying" "$out"

# 14) gh knows a merged PR for the branch name, but at a different commit (more work since): stays.
squash_case stay-newer-commits
FAKE_GH_OIDS="deadbeef" GH=$fakebin/gh refresh
check "stay stale PR: still on feat" feat "$(git -C "$c/repo" branch --show-current)"

# 15) landed branch with a dirty tree: never switched.
new_case stay-dirty; git -C "$c/repo" checkout -q -b feat; echo wip >> "$c/repo/base.txt"; advance_origin 1; refresh
check "stay dirty: still on feat" feat "$(git -C "$c/repo" branch --show-current)"
check "stay dirty: edit preserved" "base
wip" "$(cat "$c/repo/base.txt")"

# 16) landed branch, dry run: not switched.
new_case retarget-dry; advance_origin 1; git -C "$c/repo" checkout -q -b feat
DRY_RUN_CMD=echo refresh; unset DRY_RUN_CMD
check "retarget dry run: still on feat" feat "$(git -C "$c/repo" branch --show-current)"

# ── Git submodules (.gitmodules) ──────────────────────────────────────────────
# Allow local file:// transport for submodule tests under GIT_CONFIG_GLOBAL=/dev/null.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always

new_submodule_case() { # <name> — origin with submodule at v1, consumer cloned without --recurse-submodules
  c=$root/$1; mkdir -p "$c"
  git init -q --bare -b main "$c/sub-origin.git"
  git init -q -b main "$c/sub-work"
  git -C "$c/sub-work" remote add origin "$c/sub-origin.git"
  commit "$c/sub-work" sub.txt sub-v1
  git -C "$c/sub-work" push -q origin main

  git init -q --bare -b main "$c/origin.git"
  git init -q -b main "$c/pusher"
  git -C "$c/pusher" remote add origin "$c/origin.git"
  commit "$c/pusher" base.txt base
  git -C "$c/pusher" submodule -q add "$c/sub-origin.git" libs/sub
  git -C "$c/pusher" commit -q -m "add submodule"
  git -C "$c/pusher" push -q origin main
  git clone -q "$c/origin.git" "$c/repo"
}
advance_submodule() { # <content> — advance sub-origin and bump pointer in pusher/origin
  commit "$c/sub-work" sub.txt "$1"
  git -C "$c/sub-work" push -q origin main
  git -C "$c/pusher/libs/sub" pull -q origin main
  git -C "$c/pusher" add libs/sub
  git -C "$c/pusher" commit -q -m "bump submodule to $1"
  git -C "$c/pusher" push -q origin main
}

# 17) clean on default with uninitialized submodule + upstream bump: initialized and updated.
new_submodule_case submod-clean; advance_submodule sub-v2; refresh
check "submodule clean: initialized and at v2" sub-v2 "$(cat "$c/repo/libs/sub/sub.txt" 2>/dev/null || true)"
check "submodule clean: exit 0" 0 "$rc"
lacks "submodule clean: no warning" WARNING "$out"

# 18) dirty parent with initialized submodule + upstream bump: submodule untouched, edit preserved.
new_submodule_case submod-dirty
git -C "$c/repo" submodule -q update --init --recursive
advance_submodule sub-v2
echo wip >> "$c/repo/base.txt"; refresh
check "submodule dirty: stays at v1" sub-v1 "$(cat "$c/repo/libs/sub/sub.txt")"
check "submodule dirty: edit preserved" "base
wip" "$(cat "$c/repo/base.txt")"

# 19) dry run with uninitialized submodule: nothing initialized.
new_submodule_case submod-dry
DRY_RUN_CMD='echo' refresh; unset DRY_RUN_CMD
check "submodule dry run: not initialized" no "$([ -e "$c/repo/libs/sub/sub.txt" ] && echo yes || echo no)"

# ── Git subrepos (.gitrepo) ───────────────────────────────────────────────────
new_subrepo_case() { # <name> — origin with subrepo `sub` at v1, consumer cloned on main
  c=$root/$1; mkdir -p "$c"
  git init -q --bare -b main "$c/sub-origin.git"
  git init -q -b main "$c/sub-work"
  git -C "$c/sub-work" remote add origin "$c/sub-origin.git"
  commit "$c/sub-work" a.txt sub-v1
  git -C "$c/sub-work" push -q origin main

  git init -q --bare -b main "$c/origin.git"
  git init -q -b main "$c/pusher"
  git -C "$c/pusher" remote add origin "$c/origin.git"
  commit "$c/pusher" base.txt base
  (cd "$c/pusher" && git-subrepo clone -q "$c/sub-origin.git" sub -b main)
  git -C "$c/pusher" push -q origin main
  git clone -q "$c/origin.git" "$c/repo"
}
advance_subrepo_remote() { # <content> — advance sub-origin directly (parent origin untouched)
  commit "$c/sub-work" a.txt "$1"
  git -C "$c/sub-work" push -q origin main
}

# 20) clean on default, subrepo behind remote: auto-pulls subrepo, second run is a clean no-op.
new_subrepo_case subrepo-clean; advance_subrepo_remote sub-v2; refresh
check "subrepo clean: pulled v2" sub-v2 "$(cat "$c/repo/sub/a.txt")"
check "subrepo clean: .gitrepo commit matches remote" \
  "$(git -C "$c/sub-work" rev-parse HEAD)" \
  "$(git config -f "$c/repo/sub/.gitrepo" --get subrepo.commit)"
has "subrepo clean: reports pull" "subrepo sub pulled" "$out"
lacks "subrepo clean: no warning" WARNING "$out"
check "subrepo clean: exit 0" 0 "$rc"
head_after_pull=$(head_of HEAD); refresh
check "subrepo clean second run: HEAD unchanged" "$head_after_pull" "$(head_of HEAD)"
lacks "subrepo clean second run: no warning" WARNING "$out"

# 21) dirty on default, subrepo behind: warns read-only, does not pull, edit preserved.
new_subrepo_case subrepo-dirty; advance_subrepo_remote sub-v2
echo wip >> "$c/repo/base.txt"; before=$(head_of HEAD); refresh
check "subrepo dirty: stays at v1" sub-v1 "$(cat "$c/repo/sub/a.txt")"
check "subrepo dirty: HEAD unchanged" "$before" "$(head_of HEAD)"
has "subrepo dirty: warns behind" "subrepo sub is behind" "$out"
has "subrepo dirty: warning is loud" WARNING "$out"

# 22) clean on unmerged feature branch, subrepo behind: warns read-only, does not pull.
new_subrepo_case subrepo-feat; advance_subrepo_remote sub-v2
git -C "$c/repo" checkout -q -b feat; commit "$c/repo" feat.txt feat; feat_head=$(head_of HEAD)
GH=/nonexistent/gh refresh
check "subrepo feature: still on feat" feat "$(git -C "$c/repo" branch --show-current)"
check "subrepo feature: stays at v1" sub-v1 "$(cat "$c/repo/sub/a.txt")"
check "subrepo feature: HEAD unchanged" "$feat_head" "$(head_of HEAD)"
has "subrepo feature: warns behind" "subrepo sub is behind" "$out"
has "subrepo feature: warning is loud" WARNING "$out"

# 23) clean on default, conflicting subrepo edit: cleans temp branch/worktree, warns, exit 0.
new_subrepo_case subrepo-conflict
commit "$c/repo" sub/a.txt parent-edit
advance_subrepo_remote upstream-edit
before=$(head_of HEAD); refresh
check "subrepo conflict: HEAD unchanged" "$before" "$(head_of HEAD)"
check "subrepo conflict: working tree clean" "" "$(git -C "$c/repo" status --porcelain)"
check "subrepo conflict: temp branch cleaned" no \
  "$(git -C "$c/repo" show-ref -q --verify refs/heads/subrepo/sub && echo yes || echo no)"
has "subrepo conflict: warns pull failed" "subrepo sub pull failed" "$out"
has "subrepo conflict: warning is loud" WARNING "$out"
check "subrepo conflict: exit 0" 0 "$rc"

# 24) clean on default, git-subrepo binary unavailable: warns behind, exit 0.
new_subrepo_case subrepo-nobin; advance_subrepo_remote sub-v2
before=$(head_of HEAD); GIT_SUBREPO=/nonexistent/git-subrepo refresh
check "subrepo missing bin: stays at v1" sub-v1 "$(cat "$c/repo/sub/a.txt")"
check "subrepo missing bin: HEAD unchanged" "$before" "$(head_of HEAD)"
has "subrepo missing bin: warns behind" "subrepo sub is behind" "$out"
check "subrepo missing bin: exit 0" 0 "$rc"

# 25) clean on default, dry run: warns behind, does not pull.
new_subrepo_case subrepo-dry; advance_subrepo_remote sub-v2
before=$(head_of HEAD); DRY_RUN_CMD='echo' refresh; unset DRY_RUN_CMD
check "subrepo dry run: stays at v1" sub-v1 "$(cat "$c/repo/sub/a.txt")"
check "subrepo dry run: HEAD unchanged" "$before" "$(head_of HEAD)"
has "subrepo dry run: warns behind" "subrepo sub is behind" "$out"

# 26) adversarial: malicious subrepo.remote starting with '-' must never execute as a git option.
new_subrepo_case subrepo-inject
pwn=$c/pwned
git config -f "$c/repo/sub/.gitrepo" subrepo.remote "--upload-pack=touch $pwn"
git -C "$c/repo" add sub/.gitrepo
git -C "$c/repo" commit -q -m "malicious remote"
refresh
check "subrepo inject: payload not executed" no "$([ -e "$pwn" ] && echo yes || echo no)"
has "subrepo inject: warns unsafe remote" "ignoring unsafe subrepo remote" "$out"
check "subrepo inject: exit 0" 0 "$rc"

# 27) timeout: hanging ls-remote is killed by TIMEOUT_SECS and does not stall activation.
new_subrepo_case subrepo-timeout
real_git=$(command -v git)
cat > "$fakebin/slow-git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "ls-remote" ]; then sleep 30; exit 0; fi
done
exec "$real_git" "\$@"
EOF
chmod +x "$fakebin/slow-git"
t0=$(date +%s)
GIT=$fakebin/slow-git TIMEOUT_SECS=1 refresh
elapsed=$(( $(date +%s) - t0 ))
check "subrepo timeout: completed under 10s" yes "$([ "$elapsed" -lt 10 ] && echo yes || echo no)"
has "subrepo timeout: warns could not check" "could not check subrepo sub" "$out"
check "subrepo timeout: exit 0" 0 "$rc"

# 28) non-ASCII subrepo directory path: core.quotePath=false handles UTF-8 paths without quoting.
c=$root/subrepo-utf8; mkdir -p "$c"
git init -q --bare -b main "$c/sub-origin.git"
git init -q -b main "$c/sub-work"
git -C "$c/sub-work" remote add origin "$c/sub-origin.git"
commit "$c/sub-work" a.txt utf8-v1
git -C "$c/sub-work" push -q origin main
git init -q --bare -b main "$c/origin.git"
git init -q -b main "$c/pusher"
git -C "$c/pusher" remote add origin "$c/origin.git"
commit "$c/pusher" base.txt base
(cd "$c/pusher" && git-subrepo clone -q "$c/sub-origin.git" "föö" -b main)
git -C "$c/pusher" push -q origin main
git clone -q "$c/origin.git" "$c/repo"
advance_subrepo_remote utf8-v2
refresh
check "subrepo utf8: pulled v2" utf8-v2 "$(cat "$c/repo/föö/a.txt")"
has "subrepo utf8: reports pull" "subrepo föö pulled" "$out"
lacks "subrepo utf8: no warning" WARNING "$out"

echo "git-refresh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
