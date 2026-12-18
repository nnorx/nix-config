# The cases of tests/pr-handoff/run.sh for a worktree whose own files point
# git at a config an agent wrote, with core.fsmonitor set to a command. git
# runs that command on the next status, so pr-handoff must never read it.
# run.sh sources this, after its helpers.

# from_wt: topic out in the linked worktree $c/wt, run from there.
from_wt() {
  git -C "$co" switch --quiet main
  git -C "$co" worktree add --quiet "$c/wt" topic
  from=$c/wt
}

# plant <gitfile|commondir>: $c/fake, a copy of the repository's .git whose
# config runs $c/planted.sh, made what $c/wt's git finds through its .git
# file or its admin directory's commondir.
plant() {
  cp -r "$co/.git" "$c/fake"
  printf '#!%s\ntouch %q\n' "$BASH" "$c/planted" >"$c/planted.sh"
  chmod +x "$c/planted.sh"
  git config --file "$c/fake/config" core.fsmonitor "$c/planted.sh"
  if [[ $1 == gitfile ]]; then
    cp -r "$co/.git/worktrees/wt" "$c/fake-admin"
    echo "$c/fake" >"$c/fake-admin/commondir"
    echo "gitdir: $c/fake-admin" >"$c/wt/.git"
  else
    echo "$c/fake" >"$co/.git/worktrees/wt/commondir"
  fi
  # The plant works: git there reads the copy.
  [[ $(git -C "$c/wt" rev-parse --path-format=absolute --git-common-dir) == "$c/fake" ]] ||
    fail "the plant did not take"
}

expect_not_planted() { [[ ! -e $c/planted ]] || fail "the planted fsmonitor ran"; }

t_pin_publish() {
  commit a.txt
  local tip
  tip=$(git -C "$co" rev-parse HEAD)
  from_wt
  plant "$1"
  run
  expect_status 0
  expect_not_planted
  [[ $(on_origin topic) == "$tip" ]] || fail "origin's topic is not the reviewed tip"
}
t_pin_publish_gitfile() { t_pin_publish gitfile; }
t_pin_publish_commondir() { t_pin_publish commondir; }

# git itself keeps a worktree whose .git file does not point back to it, and
# the merge goes on.
t_pin_merge() {
  merge_from_wt
  plant gitfile
  run merge 7
  expect_status 0
  expect_not_planted
  called "gh pr merge 7" || fail "gh pr merge was not called"
  expect_out "$c/wt was not removed, so topic stays."
  [[ $(git -C "$co" rev-parse HEAD) == "$squash" ]] || fail "main was not fast-forwarded to the merge"
}

# A worktree of a repository PR_HANDOFF_REPOS does not name.
t_pin_unlisted() {
  commit a.txt
  from_wt
  repos=$c/elsewhere
  run
  expect_unpublished
  expect_out "is not a checkout or worktree of $c/elsewhere"
  ! called "git push" || fail "git push was called"
}
