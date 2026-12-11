# The cases of tests/pr-handoff/run.sh for the wait between a publish and
# the merge's review. run.sh sources this, after its helpers. The stub's
# gh pr create opens PR 1.

# wait_ready: a commit to publish, with a squash handoff beside the PR's.
wait_ready() {
  commit a.txt
  printf 'topic: a change\n\nWhy.\n' >"$hand/topic.squash.md"
}

check() { printf '{"name":"%s","workflow":"ci","state":"X","bucket":"%s"}' "$1" "$2"; }

t_wait_merge() {
  wait_ready
  local tip
  tip=$(git -C "$co" rev-parse HEAD)
  echo '[]' >"$c/checks.1"
  echo "[$(check build pending),$(check docs pass)]" >"$c/checks.2"
  echo "[$(check build pass),$(check docs pass)]" >"$c/checks.3"
  printf 'y\ny\ny\n' >"$c/answers"
  run
  expect_status 0
  expect_out "Wait for the checks, then review the merge? [y/N]"
  expect_out "#1: 1 passed, 1 pending, 0 failed · ci / build"
  expect_out "#1: 2 passed, 0 pending, 0 failed"
  expect_out "Squash-merge #1 into main and delete topic?"
  grep -qF "gh pr merge 1 --repo github.invalid/o/r --squash --delete-branch --match-head-commit $tip --subject topic: a change (#1) --body-file " "$c/log" ||
    fail "gh pr merge not called with the published head and the numbered subject"
  [[ ! -e $hand/topic.md && ! -e $hand/topic.squash.md ]] || fail "the handoffs were kept"
}

t_wait_no_squash() {
  commit a.txt
  printf 'y\ny\n' >"$c/answers"
  run
  expect_status 0
  ! grep -qF "Wait for the checks" "$c/out" || fail "asked to wait with no squash handoff"
  ! called "gh pr checks" || fail "gh pr checks was called"
}

t_wait_declined() {
  wait_ready
  printf 'y\nn\n' >"$c/answers"
  run
  expect_status 0
  [[ -n $(on_origin topic) ]] || fail "topic was not pushed"
  called "gh pr create" || fail "gh pr create was not called"
  ! called "gh pr checks" || fail "gh pr checks was called"
  ! called "gh pr merge" || fail "gh pr merge was called"
  [[ -e $hand/topic.squash.md ]] || fail "the squash handoff was removed"
}

t_wait_no_checks() {
  wait_ready
  echo '[]' >"$c/checks"
  printf 'y\ny\ny\n' >"$c/answers"
  run
  expect_status 0
  expect_out "pr-handoff merge 1 picks it up later"
  [[ $(grep -c '^gh pr checks' "$c/log") == 8 ]] || fail "gh pr checks was not asked 8 times"
  ! called "gh pr merge" || fail "gh pr merge was called"
}

t_wait_failed() {
  wait_ready
  echo "[$(check build fail),$(check docs pass)]" >"$c/checks"
  printf 'y\ny\nn\n' >"$c/answers"
  run
  expect_out "#1: 1 passed, 0 pending, 1 failed"
  expect_out "!! Not every check has passed."
  expect_out "Squash-merge #1 into main and delete topic?"
  ! called "gh pr merge" || fail "gh pr merge was called"
}

t_wait_escape() {
  wait_ready
  echo '[{"name":"build\u001b[2K","workflow":"c\u009bi","state":"X","bucket":"pending"}]' >"$c/checks.1"
  printf 'y\ny\nn\n' >"$c/answers"
  run
  expect_out '#1: 0 passed, 1 pending, 0 failed · c\x9bi / build\x1b[2K'
  ! grep -qF -e $'\e' -e $'\xc2\x9b' "$c/out" || fail "a control character reached the output"
}
