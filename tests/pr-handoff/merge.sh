# The cases of tests/pr-handoff/run.sh for `pr-handoff merge`, its review
# of the checks among them. run.sh sources this, after its helpers.

# merge_ready: PR 7 open from topic at its tip, with a squash handoff.
merge_ready() {
  commit a.txt
  echo "OPEN topic main $(git -C "$co" rev-parse HEAD)" >"$c/pr"
  printf 'topic: a change\n\nWhy.\n' >"$hand/topic.squash.md"
}

t_merge_link() {
  merge_ready
  mv "$hand/topic.squash.md" "$c/hidden.md"
  ln -s "$c/hidden.md" "$hand/topic.squash.md"
  run merge 7
  [[ $status != 0 ]] || fail "exit 0, wanted a refusal"
  ! called "gh pr merge" || fail "gh pr merge was called"
}

t_merge() {
  merge_ready
  local tip
  tip=$(git -C "$co" rev-parse HEAD)
  run merge 7
  expect_status 0
  expect_out "✓ ci / preflight"
  expect_out "- ci / docs"
  expect_out "✓ nothing flagged"
  grep -qF "gh pr merge 7 --squash --delete-branch --match-head-commit $tip --subject topic: a change (#7) --body-file " "$c/log" ||
    fail "gh pr merge not called with the reviewed head and the numbered subject"
  [[ ! -e $hand/topic.md && ! -e $hand/topic.squash.md ]] || fail "the handoffs were kept"
}

t_merge_ff() {
  merge_ready
  git -C "$co" worktree add --quiet "$c/main" main
  local squash hooks
  squash=$(git -C "$co" commit-tree -p "$base" -m "topic: a change (#7)" "HEAD^{tree}")
  git -C "$co" push --quiet origin "$squash:refs/heads/main"
  hooks=$(git -C "$co" rev-parse --path-format=absolute --git-common-dir)/hooks
  mkdir -p "$hooks"
  printf '#!/bin/sh\ntouch %q\n' "$c/hook-ran" >"$hooks/post-merge"
  chmod +x "$hooks/post-merge"
  run merge 7
  expect_status 0
  [[ $(git -C "$c/main" rev-parse HEAD) == "$squash" ]] || fail "main was not fast-forwarded to the merge"
  expect_out "is now"
  [[ ! -e $c/hook-ran ]] || fail "a hook ran"
}

# Whether checks passed is their bucket, whatever gh exits with: 0 for any,
# asked for JSON, but 8 for a pending check without.
t_checks_unpassed() {
  merge_ready
  echo n >"$c/answers"
  local bucket
  for bucket in fail pending; do
    printf '[{"name":"build","workflow":"ci","state":"X","bucket":"%s"}]\n' "$bucket" >"$c/checks"
    run merge 7
    expect_out "!! Not every check has passed."
  done
  echo 8 >"$c/checks-exit"
  run merge 7
  expect_out "• ci / build"
  grep -qF "gh listed no checks" "$c/out" && fail "the checks were dropped on gh's exit status"
  true
}

t_checks_escape() {
  merge_ready
  echo n >"$c/answers"
  echo '[{"name":"build\u001b[2K","workflow":"c\u009bi","state":"SUCCESS","bucket":"pass"}]' >"$c/checks"
  run merge 7
  expect_out 'c\x9bi / build\x1b[2K'
  expect_out "!! A check name has a control character"
  ! grep -qF -e $'\e' -e $'\xc2\x9b' "$c/out" || fail "a control character reached the output"
}
