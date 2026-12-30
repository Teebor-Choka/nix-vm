# git-refresh-lib.sh — per-repo update step for `home.gitRefresh` (git-refresh.nix).
#
# Factored out of the activation script so it is unit-testable against throwaway git repos — see
# tests/git-refresh-suite.sh. Sourced by the activation script and by the test; function
# definitions only, no side effects at source time.
#
# Honours GIT (git binary, default `git`), GH (gh binary, default `gh`),
# GIT_SUBREPO (git-subrepo binary, default `git-subrepo`), TIMEOUT (timeout binary, default `timeout`),
# TIMEOUT_SECS (wall-clock cap for network operations, default 120), and DRY_RUN_CMD (home-manager's dry-run prefix).

# _git_refresh_default_branch <target> — print the remote's default branch name, or nothing.
#   Reads the local origin/HEAD pointer (no network); falls back to origin/main, origin/master.
_git_refresh_default_branch() {
  local git=${GIT:-git} target=$1 ref b
  ref=$("$git" -C "$target" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null) || ref=""
  if [ -n "$ref" ]; then printf '%s\n' "${ref#origin/}"; return 0; fi
  for b in main master; do
    if "$git" -C "$target" show-ref -q --verify "refs/remotes/origin/$b"; then
      printf '%s\n' "$b"; return 0
    fi
  done
  return 0
}

# _git_refresh_landed <target> <default> — succeed when HEAD's work is already on origin/<default>:
#   HEAD is an ancestor of it (merge or fast-forward), or a merged PR on GitHub had this exact commit
#   as its head (squash or rebase merge, which leave no ancestry). The PR lookup needs `gh` (GH,
#   default `gh`) and fails closed: no gh, no auth, or no network means "not landed".
_git_refresh_landed() {
  local git=${GIT:-git} gh=${GH:-gh} target=$1 up="refs/remotes/origin/$2" head branch
  "$git" -C "$target" merge-base --is-ancestor HEAD "$up" 2>/dev/null && return 0
  command -v "$gh" >/dev/null 2>&1 || return 1
  head=$("$git" -C "$target" rev-parse HEAD 2>/dev/null) || return 1
  branch=$("$git" -C "$target" symbolic-ref -q --short HEAD 2>/dev/null) || return 1
  (cd "$target" && "$gh" pr list --head "$branch" --state merged --json headRefOid --jq '.[].headRefOid' 2>/dev/null) \
    | grep -qx "$head"
}

# _git_refresh_submodules <target> <label> — initialize and sync git submodules when .gitmodules exists.
#   Only call on a clean working tree so local edits inside submodules are never overwritten.
_git_refresh_submodules() {
  local git=${GIT:-git} timeout_bin=${TIMEOUT:-timeout} timeout_secs=${TIMEOUT_SECS:-120}
  local target=$1 label=$2
  [ -f "$target/.gitmodules" ] || return 0
  if ! ${DRY_RUN_CMD:-} "$timeout_bin" "$timeout_secs" "$git" -C "$target" submodule update --init --recursive --quiet 2>/dev/null; then
    echo "gitRefresh: WARNING $label: submodule update failed" >&2
  fi
}

# _git_refresh_subrepos <target> <label> <can_pull> — check tracked .gitrepo subrepos against upstream.
#   When can_pull=1 (clean tree on default branch), non-dry-run, and git-subrepo is available,
#   pulls behind subrepos automatically (cleaning up temp state on conflict). Otherwise emits a
#   read-only behind warning without modifying the repo.
_git_refresh_subrepos() {
  local git=${GIT:-git} git_subrepo=${GIT_SUBREPO:-git-subrepo}
  local timeout_bin=${TIMEOUT:-timeout} timeout_secs=${TIMEOUT_SECS:-120}
  local target=$1 label=$2 can_pull=$3
  local gitrepos gitrepo subdir remote branch recorded remote_line remote_commit old_short new_short

  gitrepos=$("$git" -C "$target" -c core.quotePath=false ls-files -- '*/.gitrepo' 2>/dev/null || true)
  [ -n "$gitrepos" ] || return 0

  printf '%s\n' "$gitrepos" | while IFS= read -r gitrepo; do
    [ -n "$gitrepo" ] || continue
    subdir=${gitrepo%/.gitrepo}
    remote=$("$git" config -f "$target/$gitrepo" --get subrepo.remote 2>/dev/null || true)
    branch=$("$git" config -f "$target/$gitrepo" --get subrepo.branch 2>/dev/null || true)
    recorded=$("$git" config -f "$target/$gitrepo" --get subrepo.commit 2>/dev/null || true)
    [ -n "$remote" ] && [ -n "$branch" ] && [ -n "$recorded" ] || continue

    case $remote in
      -*)
        echo "gitRefresh: WARNING $label: ignoring unsafe subrepo remote in $subdir" >&2
        continue
        ;;
    esac

    remote_line=$("$timeout_bin" "$timeout_secs" "$git" -C "$target" ls-remote --heads -- "$remote" "refs/heads/$branch" 2>/dev/null || true)
    remote_commit=${remote_line%%[[:space:]]*}
    if [ -z "$remote_commit" ]; then
      echo "gitRefresh: WARNING $label: could not check subrepo $subdir ($branch)" >&2
      continue
    fi
    [ "$remote_commit" = "$recorded" ] && continue

    old_short=$(printf '%.7s' "$recorded")
    new_short=$(printf '%.7s' "$remote_commit")
    if [ "$can_pull" = 1 ] && [ -z "${DRY_RUN_CMD:-}" ] && command -v "$git_subrepo" >/dev/null 2>&1; then
      if (cd "$target" && "$timeout_bin" "$timeout_secs" "$git_subrepo" pull "$subdir" >/dev/null 2>&1); then
        echo "gitRefresh: $label subrepo $subdir pulled $old_short -> $new_short"
      else
        (cd "$target" && "$git_subrepo" clean -f "$subdir" >/dev/null 2>&1) || true
        echo "gitRefresh: WARNING $label: subrepo $subdir pull failed - left untouched" >&2
      fi
    else
      echo "gitRefresh: WARNING $label: subrepo $subdir is behind $branch ($old_short -> $new_short)" >&2
    fi
  done
}

# git_refresh_update <target> <label>
#   Run AFTER `git fetch origin`. Never discards local work, never merges non-fast-forward, never
#   rebases.
#   - Default branch not checked out (feature branch or detached HEAD, clean or dirty): advance the
#     local default ref via `fetch origin <b>:<b>` (fast-forward-only; the working tree is not
#     touched). A diverged default is left alone and reported. A local default ahead of origin
#     (unpushed work) is left alone silently.
#   - Feature branch checked out, clean tree, and landed on origin/<default> (merged, or its PR
#     merged at this exact commit; see _git_refresh_landed): check out the default branch. The feature branch ref is kept. A branch
#     with work not on the default stays checked out, with a one-line note.
#   - Checked-out branch with a clean tree: fast-forward to its upstream and sync any git submodules.
#   - Default branch checked out and dirty: nothing can move; warn with how far behind it is.
#   - Tracked git subrepos (.gitrepo): pull automatically when clean on the default branch, or warn
#     read-only when dirty, on another branch, dry-run, or missing git-subrepo.
git_refresh_update() {
  local git=${GIT:-git} target=$1 label=$2
  local default current before after behind clean_default

  default=$(_git_refresh_default_branch "$target")
  current=$("$git" -C "$target" symbolic-ref -q --short HEAD 2>/dev/null || true)
  before=$("$git" -C "$target" rev-parse --short HEAD 2>/dev/null || true)
  clean_default=0

  if [ -n "$default" ] && [ "$current" != "$default" ] \
    && "$git" -C "$target" show-ref -q --verify "refs/heads/$default"; then
    if "$git" -C "$target" merge-base --is-ancestor "refs/heads/$default" "refs/remotes/origin/$default" 2>/dev/null; then
      # Already equal is a no-op; strictly behind fast-forwards.
      ${DRY_RUN_CMD:-} "$git" -C "$target" fetch --quiet origin "$default:$default" 2>/dev/null \
        || echo "gitRefresh: WARNING $label: could not fast-forward $default" >&2
    elif ! "$git" -C "$target" merge-base --is-ancestor "refs/remotes/origin/$default" "refs/heads/$default" 2>/dev/null; then
      echo "gitRefresh: WARNING $label: $default has diverged from origin/$default - not updated" >&2
    fi
  fi

  if [ -z "$("$git" -C "$target" status --porcelain 2>/dev/null)" ]; then
    if [ -n "$default" ] && [ -n "$current" ] && [ "$current" != "$default" ] \
      && "$git" -C "$target" show-ref -q --verify "refs/heads/$default"; then
      if _git_refresh_landed "$target" "$default"; then
        if ${DRY_RUN_CMD:-} "$git" -C "$target" checkout --quiet "$default" 2>/dev/null; then
          echo "gitRefresh: $label retargeted $current -> $default ($current already on origin/$default)"
          before=$("$git" -C "$target" rev-parse --short HEAD 2>/dev/null || true)
        else
          echo "gitRefresh: WARNING $label: could not check out $default" >&2
        fi
      else
        echo "gitRefresh: $label: $current has commits not on origin/$default - staying"
      fi
    fi
    if ${DRY_RUN_CMD:-} "$git" -C "$target" merge --ff-only --quiet '@{u}' 2>/dev/null; then
      after=$("$git" -C "$target" rev-parse --short HEAD 2>/dev/null || true)
      if [ "$before" = "$after" ]; then
        echo "gitRefresh: $label up to date ($after)"
      else
        echo "gitRefresh: $label fast-forward $before -> $after"
      fi
    else
      echo "gitRefresh: $label not fast-forwardable — left as-is"
    fi
    _git_refresh_submodules "$target" "$label"
    current=$("$git" -C "$target" symbolic-ref -q --short HEAD 2>/dev/null || true)
    if [ -n "$default" ] && [ "$current" = "$default" ] \
      && [ -z "$("$git" -C "$target" status --porcelain 2>/dev/null)" ]; then
      clean_default=1
    fi
  else
    echo "gitRefresh: $label has local changes — fetched only"
    if [ -n "$default" ] && [ "$current" = "$default" ]; then
      behind=$("$git" -C "$target" rev-list --count "HEAD..refs/remotes/origin/$default" 2>/dev/null || echo 0)
      if [ "$behind" -gt 0 ]; then
        echo "gitRefresh: WARNING $label: $default is $behind commits behind origin" >&2
      fi
    fi
  fi
  _git_refresh_subrepos "$target" "$label" "$clean_default"
  return 0
}
