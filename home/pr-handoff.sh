# ph and phm: pr-handoff, and its merge. A merge can remove the worktree the
# shell is in, which pr-handoff cannot move the shell out of, so these return
# to the main checkout when $PWD is gone. Sourced by both zsh and bash
# (home/pr-handoff.nix), so it sticks to what the two share.

_ph() {
  # Not "status": zsh keeps that name read-only.
  local main rc
  main=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
    main=${main%/.git}
  command pr-handoff "$@"
  rc=$?
  if [ ! -d "$PWD" ] && [ -n "$main" ]; then
    cd -- "$main" && printf 'pr-handoff: now in %s\n' "$main"
  fi
  return "$rc"
}

ph() { _ph "$@"; }
phm() { _ph merge "$@"; }
