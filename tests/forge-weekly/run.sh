#!/usr/bin/env bash
# Runs scripts/forge-weekly.sh's ratchets job in a stand-in home, against a
# local origin, to check when a week counts as finished: not after a failed or
# interrupted run, and only once. curl, sleep, date's week and git's network
# are stubbed. scripts/preflight-tests.sh runs it.
set -euo pipefail

root=$(realpath -- "$(dirname -- "$0")/../..")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export HOME=$work/home W=$work FORGE_WEEKLY_NTFY_FILE=$work/ntfy
export GIT_CONFIG_GLOBAL=$work/gitconfig GIT_CONFIG_NOSYSTEM=1
unset XDG_STATE_HOME XDG_CACHE_HOME
checkout=$HOME/projects/nix-config
branch=forge-weekly-ratchets
state=$HOME/.local/state/forge-weekly/ratchets
mkdir -p "$HOME/projects" "$work/bin"
echo https://ntfy.invalid/topic >"$work/ntfy"
cat >"$GIT_CONFIG_GLOBAL" <<END
[user]
  name = test
  email = test@example.invalid
[url "$work/origin.git"]
  insteadOf = https://github.com/nnorx/nix-config.git
END

real_git=$(command -v git) real_date=$(command -v date)
stub() { { echo "#!$BASH" && cat; } >"$work/bin/$1" && chmod +x "$work/bin/$1"; }
stub curl <<'END'
echo "${*: -1}" >>"$W/pushed"
END
stub sleep <<'END'
echo "$1" >>"$W/slept"
END
stub date <<END
if [[ \$* == +%G-W%V ]]; then cat "\$W/week"; else exec "$real_date" "\$@"; fi
END
# The clone's fetches, as many as net-down says, fail as a dropped link does.
stub git <<END
if [[ \$* == *".cache/forge-weekly"*" fetch "* && \$(cat "\$W/net-down") -gt 0 ]]; then
  echo \$((\$(<"\$W/net-down") - 1)) >"\$W/net-down"
  echo "fatal: Connection reset by peer" >&2
  exit 128
fi
exec "$real_git" "\$@"
END
export PATH=$work/bin:$PATH

# origin's main, whose ratchets.sh lowers its one cap, or is cut short.
git init --quiet -b main "$work/seed"
mkdir "$work/seed/scripts"
printf '{\n  "prose": 9\n}\n' >"$work/seed/scripts/ratchets.json"
cat >"$work/seed/scripts/ratchets.sh" <<'END'
if [[ -e $W/cut ]]; then kill -TERM "$PPID"; fi
sed -i 's/9/8/' scripts/ratchets.json
END
git -C "$work/seed" add scripts
git -C "$work/seed" commit --quiet -m seed
git clone --quiet --bare "$work/seed" "$work/origin.git"
git clone --quiet "$work/origin.git" "$checkout"
mkdir -p "$checkout/.claude/worktrees"

# day <week> [net-down]: a new day, its logs empty.
day() {
  echo "$1" >"$work/week"
  echo "${2:-0}" >"$work/net-down"
  : >"$work/pushed"
  : >"$work/slept"
}
run() {
  status=0
  "$BASH" -euo pipefail "$root/scripts/forge-weekly.sh" "$@" >"$work/out" 2>&1 || status=$?
}
fail() {
  echo "FAIL $case: $1" >&2
  cat "$work/out" "$work/pushed" >&2
  exit 1
}
landed() { [[ $status == 0 ]] && grep -q 'handoff ready' "$work/pushed"; }
quiet() { [[ $status == 0 && ! -s $work/pushed ]]; }

case="a dropped connection is tried again"
day 2026-W51 2
run ratchets
landed || fail "nothing landed"
[[ $(wc -l <"$work/slept") == 2 ]] || fail "not two waits"
[[ $(git -C "$checkout" show "$branch:scripts/ratchets.json") == *8* ]] || fail "the cap was not lowered"
echo "ok   $case"

case="a finished week runs once"
day 2026-W51
run ratchets
quiet && grep -q "already" "$work/out" || fail "ran again"
echo "ok   $case"

case="an unreachable origin fails, and the next day makes the week up"
day 2026-W52 99
run ratchets
[[ $status != 0 ]] || fail "passed"
SERVICE_RESULT=exit-code run _after ratchets
grep -q 'tried again daily' "$work/pushed" || fail "no push for the failure"
day 2026-W52
run ratchets
landed || fail "the week was not made up"
echo "ok   $case"

case="a run cut short does not finish its week"
day 2026-W53
touch "$work/cut"
run ratchets
[[ $status != 0 ]] || fail "passed"
rm "$work/cut"
run ratchets
landed || fail "the week was not made up"
echo "ok   $case"

case="a branch with commits is kept, and said once"
git -C "$checkout/.claude/worktrees/$branch" commit --quiet --allow-empty -m mine
mine=$(git -C "$checkout" rev-parse "$branch")
day 2027-W01
run ratchets
[[ $status == 0 ]] && grep -q 'left as it is' "$work/pushed" || fail "not said"
[[ $(git -C "$checkout" rev-parse "$branch") == "$mine" && $(<"$state") != "$mine" ]] || fail "not kept"
day 2027-W01
run ratchets
quiet || fail "said again"
echo "ok   $case"
