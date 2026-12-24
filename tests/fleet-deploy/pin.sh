# The cases of tests/fleet-deploy/run.sh for where it works: never a
# worktree's own .git. run.sh sources this, after its helpers.

# From a worktree whose .git file leads git to a copy of the repository, with
# a config whose fsmonitor and origin run a command (tests/pr-handoff/pin.sh).
# fleet-deploy works in the checkout FLEET_DEPLOY_REPO names instead.
t_worktree_planted() {
  git -C "$c/checkout" worktree add --quiet --detach "$c/wt"
  cp -r "$c/checkout/.git" "$c/fake"
  cp -r "$c/checkout/.git/worktrees/wt" "$c/fake-admin"
  echo "$c/fake" >"$c/fake-admin/commondir"
  echo "gitdir: $c/fake-admin" >"$c/wt/.git"
  printf '#!%s\ntouch %q\n' "$BASH" "$c/planted" >"$c/planted.sh"
  chmod +x "$c/planted.sh"
  git config --file "$c/fake/config" core.fsmonitor "$c/planted.sh"
  git config --file "$c/fake/config" protocol.ext.allow always
  git config --file "$c/fake/config" remote.origin.url "ext::$c/planted.sh nnorx/nix-config"
  from=$c/wt
  run <<<y
  expect_status 0
  [[ ! -e $c/planted ]] || fail "the planted command ran"
  expect_upgrades lifeline core4 core5
}

# A worktree of another repository.
t_worktree_unlisted() {
  git clone --quiet "$origin" "$c/other"
  git -C "$c/other" worktree add --quiet --detach "$c/wt"
  from=$c/wt
  run hold core5
  expect_status 64
  [[ -s $c/log ]] && fail "acted from another repository"
  true
}
