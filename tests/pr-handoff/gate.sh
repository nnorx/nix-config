# The cases of tests/pr-handoff/run.sh for the merge gate
# (pkgs/pr-handoff/src/gate.ts), which the stub nix passes or fails as
# $PH/gate says. run.sh sources this, after merge.sh.

# gate_ready <status>: merge_ready with the head on origin, and the checkout
# then moved on, so a gate run there shows.
gate_ready() {
  merge_ready
  git -C "$co" push --quiet origin topic
  echo "$1" >"$c/gate"
  commit b.txt
  mkdir "$c/tmp"
}

run_gated() {
  TMPDIR=$c/tmp PR_HANDOFF_GATED="github.invalid/x/y github.invalid/o/r" run "$@"
}

expect_gate_ran() {
  local tip
  tip=$(git -C "$origin" rev-parse topic)
  grep -q "^gate ran at $tip in $c/tmp/" "$c/log" || fail "the gate did not run on origin's head, in a clone of its own"
  grep -qF "nix run .#merge-gate -- --base $base" "$c/log" || fail "the gate was not given the base"
  ! called "gh pr checks" || fail "GitHub's checks were asked for"
  [[ -z $(ls -A "$c/tmp") ]] || fail "the clone was left behind"
}

t_gate_pass() {
  gate_ready 0
  run_gated merge 7
  expect_status 0
  expect_out "merge-gate runs on"
  expect_out "Run merge-gate, then squash-merge #7 into main and delete topic if it passes?"
  expect_out "merge-gate passed on"
  ! grep -qF "since this branch left it" "$c/out" || fail "a base that had not moved was flagged"
  expect_gate_ran
  called "gh pr merge" || fail "gh pr merge was not called"
}

t_gate_fail() {
  gate_ready 1
  run_gated merge 7
  expect_status 1
  expect_out "merge-gate failed on"
  expect_out "pr-handoff: nothing merged"
  expect_gate_ran
  ! called "gh pr merge" || fail "gh pr merge was called"
  [[ -e $hand/topic.squash.md ]] || fail "the squash handoff was removed"
}

# The gate is the PR's own code: not run before a yes.
t_gate_declined() {
  gate_ready 0
  echo n >"$c/answers"
  run_gated merge 7
  expect_status 1
  ! called "nix" || fail "the gate ran"
  [[ -z $(ls -A "$c/tmp") ]] || fail "the clone was left behind"
}

# The base moved on since the branch left it: flagged before the question,
# and the gate still runs on a yes.
t_gate_behind() {
  gate_ready 0
  git -C "$origin" update-ref refs/heads/main "$(git -C "$origin" commit-tree -p main -m moved 'main^{tree}')"
  run_gated merge 7
  expect_out "main has 1 commit since this branch left it"
  expect_gate_ran
}
