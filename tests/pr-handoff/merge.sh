# The cases of tests/pr-handoff/run.sh for `pr-handoff merge`, its review
# of the checks among them. run.sh sources this, after its helpers.

# merge_ready: PR 7 open from topic at its tip, with a squash handoff.
merge_ready() {
  commit a.txt
  echo "OPEN topic main $(git -C "$co" rev-parse HEAD) https://github.invalid/o/r/pull/7" >"$c/pr"
  printf 'topic: a change\n\nWhy.\n' >"$hand/topic.squash.md"
}

# merge_from_wt: as merge_ready, with topic out in the linked worktree
# $c/wt, run from there, and main in the checkout, behind origin's squash.
squash=""
merge_from_wt() {
  merge_ready
  git -C "$co" config branch.topic.merge refs/heads/topic
  git -C "$co" switch --quiet main
  git -C "$co" worktree add --quiet "$c/wt" topic
  squash=$(git -C "$co" commit-tree -p "$base" -m "topic: a change (#7)" "topic^{tree}")
  git -C "$co" push --quiet origin "$squash:refs/heads/main"
  from=$c/wt
}

expect_no_skip() {
  ! grep -qF "skipping local delete" "$c/out" || fail "gh's local delete ran"
}

expect_removed() {
  expect_status 0
  expect_no_skip
  expect_out "Squash-merge #7 into main, delete topic and remove $c/wt?"
  [[ ! -e $c/wt ]] || fail "the worktree is still there"
  ! git -C "$co" rev-parse --quiet --verify refs/heads/topic >/dev/null || fail "topic was not deleted"
  [[ -z $(git -C "$co" config --get-regexp '^branch\.topic\.') ]] || fail "topic's config section was kept"
  [[ $(git -C "$co" rev-parse HEAD) == "$squash" ]] || fail "main was not fast-forwarded to the merge"
}

expect_kept() {
  expect_status 0
  expect_no_skip
  expect_out "Kept $c/wt, since $1"
  expect_out "git worktree remove $c/wt && git branch -D topic"
  [[ -d $c/wt ]] || fail "the worktree was removed"
  git -C "$co" rev-parse --quiet --verify refs/heads/topic >/dev/null || fail "topic was deleted"
}

t_merge_wt() {
  merge_from_wt
  run merge 7
  expect_removed
  expect_out "Removed $c/wt"
}

# What the sandbox leaves: untracked, empty, and nobody may write it.
t_merge_wt_placeholders() {
  merge_from_wt
  : >"$c/wt/.bashrc"
  : >"$c/wt/.mcp.json"
  chmod a-w "$c/wt/.bashrc" "$c/wt/.mcp.json"
  run merge 7
  expect_removed
}

t_merge_wt_moved() {
  merge_from_wt
  echo b >"$c/wt/b.txt"
  git -C "$c/wt" add b.txt
  git -C "$c/wt" commit --quiet -m b
  run merge 7
  expect_kept "it is at"
}

# Committed to while the merge was under review, after the prompt named it.
t_merge_wt_moves() {
  merge_from_wt
  printf 'cd %q\necho b >b.txt\ngit add b.txt\ngit commit --quiet -m b\n' "$c/wt" >"$c/on-less"
  printf 'd\ny\n' >"$c/answers"
  run merge 7
  expect_out "and remove $c/wt?"
  expect_kept "it is at"
}

t_merge_wt_tracked() {
  merge_from_wt
  echo more >>"$c/wt/a.txt"
  run merge 7
  expect_kept "it has changes not committed: a.txt"
}

t_merge_wt_untracked() {
  merge_from_wt
  : >"$c/wt/notes.md"
  run merge 7
  expect_kept "it has changes not committed: notes.md"
}

# ph and phm, as zsh and bash source them, from a worktree the merge removes.
t_phm() {
  local sh
  for sh in bash zsh; do
    if ! command -v "$sh" >/dev/null; then
      fail "no $sh to source pr-handoff.sh with"
      continue
    fi
    begin "phm-$sh"
    merge_from_wt
    mkdir "$c/bin"
    printf '#!%s\nexec node %q "$@"\n' "$BASH" "$script" >"$c/bin/pr-handoff"
    chmod +x "$c/bin/pr-handoff"
    # zsh -f: none of the startup files that could define ph first.
    local flags=()
    [[ $sh != zsh ]] || flags=(-f)
    # shellcheck disable=SC2016
    (cd "$c/wt" && PH=$c PR_HANDOFF_REPOS=$co PR_HANDOFF_TTY=$c/answers PATH=$c/bin:$bin:$PATH \
      "$sh" "${flags[@]}" -c '. "$1"; phm 7; rc=$?; printf "pwd=%s rc=%s\n" "$PWD" "$rc"' _ "$root/home/pr-handoff.sh") \
      >"$c/out" 2>&1 || true
    expect_out "pwd=$co rc=0"
    [[ ! -e $c/wt ]] || fail "$sh: the worktree is still there"
  done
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
  expect_out "Kept topic, since it is checked out in the main checkout."
  expect_no_skip
  git -C "$co" rev-parse --quiet --verify refs/heads/topic >/dev/null || fail "topic was deleted"
  grep -qF "gh pr merge 7 --repo github.invalid/o/r --squash --delete-branch --match-head-commit $tip --subject topic: a change (#7) --body-file " "$c/log" ||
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
