# forge's weekly jobs on main, run by hosts/forge/weekly.nix. Each works in a
# clone of its own under ~/.cache, which Claude's sandbox cannot write, so
# nothing an agent wrote runs here. Only the result goes to Nick's checkout:
# a branch in a worktree with its .git/pr-handoff file, or a Linear draft.
#
#   forge-weekly flake          flake.lock updated, preflight's verdict in the handoff
#   forge-weekly images         a draft while a pinned image is behind
#   forge-weekly ratchets       the caps lowered to main's measure, when one falls
#   forge-weekly _after <job>   the unit's ExecStopPost: a push when the run failed
#
# The timers fire daily from each job's weekday to Sunday, and a job that has
# finished this week stops at once. So a run that failed, or that forge slept
# or shut down through, is made up the next day. To run one again, remove its
# <job>.week in ~/.local/state/forge-weekly.
#
# Agents can write the checkout and its .git, so git runs there with no hooks
# or fsmonitor, commit ids come from origin, and files are written by rename
# into directories that are not links.

remote=https://github.com/nnorx/nix-config.git
repo=$HOME/projects/nix-config
state=${XDG_STATE_HOME:-$HOME/.local/state}/forge-weekly
images_title="fleet: container images behind their registries"

g() { git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }

# curl reads the URL from stdin, so the topic stays out of the process list.
push() {
  printf 'url = "%s"\n' "$(<"$FORGE_WEEKLY_NTFY_FILE")" |
    curl -fsS --max-time 30 --retry 5 --retry-all-errors -o /dev/null -K - -H "Title: $job" -d "$1"
  echo "Pushed: $1"
}

usage() {
  echo "usage: forge-weekly flake|images|ratchets | _after <job>" >&2
  exit 64
}

job=${1:-}
if [[ $job == _after ]]; then
  [[ $# -eq 2 ]] || usage
  job=$2
  if [[ ${SERVICE_RESULT:-success} != success ]]; then
    push "$job failed, and is tried again daily until Sunday. journalctl --user -u forge-weekly-$job on forge has the details."
  fi
  exit 0
fi
[[ $# -eq 1 && $job =~ ^(flake|images|ratchets)$ ]] || usage

clone=${XDG_CACHE_HOME:-$HOME/.cache}/forge-weekly/$job
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p -- "$state" "${clone%/*}"

week=$(date +%G-W%V)
if [[ $week == "$(cat -- "$state/$job.week" 2>/dev/null)" ]]; then
  echo "Finished for $week already."
  exit 0
fi

# finish: the run ended as it should, so the week needs no other. Called, not
# trapped: a run cut short must not count.
finish() {
  printf '%s\n' "$week" >"$state/$job.week"
}

# The timer is persistent, so a run missed while forge slept starts the moment
# it resumes, before Wi-Fi is back or as it drops: tried for 10 minutes, and no
# try left hanging on a connection the sleep cut.
fetch() {
  [[ -d $clone/.git ]] || timeout 300 git clone --quiet --no-checkout -- "$remote" "$clone" || return
  timeout 300 git -C "$clone" fetch --quiet origin main
}
for try in {1..20}; do
  if fetch; then break; fi
  if ((try == 20)); then exit 1; fi
  sleep 30
done
main=$(git -C "$clone" rev-parse FETCH_HEAD)
git -C "$clone" checkout --quiet --force -B "$job" "$main"
git -C "$clone" clean --quiet -ffdx
cd "$clone" || exit

[[ -d $repo/.git && ! -L $repo/.git ]] || {
  echo "forge-weekly: $repo/.git is not a plain directory" >&2
  exit 1
}

# put <dir> <name>: stdin to <dir>/<name>, by rename. A dir that is a link
# fails mkdir, rather than leading the write elsewhere. Names starting with a
# dot are skipped by pr-handoff and night-shift file.
put() {
  [[ -d $1 && ! -L $1 ]] || mkdir -- "$1"
  local tmp
  tmp=$(mktemp -p "$1" ".$2.XXXXXX")
  cat >"$tmp"
  mv -fT -- "$tmp" "$1/$2"
}

# The branch and worktree the last run left, unless Nick has merged them:
# replaced while they are as it left them, kept otherwise. Checked before the
# work, and cleared only once there is something to replace them.
branch=forge-weekly-$job
tree=$repo/.claude/worktrees/$branch
shown=${tree/#"$HOME"/\~}
last=""
check_last() {
  g -C "$repo" worktree prune
  last=$(g -C "$repo" rev-parse --verify --quiet "refs/heads/$branch^{commit}") || return 0
  if [[ $last != "$(cat -- "$state/$job" 2>/dev/null)" ]]; then
    push "$branch has commits since it was made, so it is left as it is, and nothing new is made."
    finish
    exit 0
  fi
}

# commit <title>: the change in the clone, committed on its branch.
commit() {
  git add -A
  # errexit does not reach into $(...): a failed commit must not print main.
  git commit --quiet --no-verify -m "$1" && git rev-parse HEAD
}

# land <sha> <title> <body file> <said>: the commit as a branch and worktree
# in Nick's checkout, with its handoff, and a push saying so.
land() {
  local sha=$1 lease=""
  if [[ -n $last ]]; then
    if [[ -e $tree ]] && ! g -C "$repo" worktree remove -- "$tree"; then
      push "$shown has uncommitted changes, so it is left as it is, and nothing new is made."
      finish
      exit 0
    fi
    g -C "$repo" branch --quiet -D "$branch"
  fi
  # FETCH_HEAD left alone: fleet-deploy reads it in this checkout as origin's main.
  g -C "$repo" fetch --quiet --no-tags --no-write-fetch-head -- "$clone" "refs/heads/$job"
  g -C "$repo" worktree add --quiet --no-track -b "$branch" -- "$tree" "$sha"
  { printf '%s\n\n' "$2" && cat -- "$3"; } >"$work/handoff.md"
  put "$repo/.git/pr-handoff" "$branch.md" <"$work/handoff.md"
  # The PR's own text as its squash, so pr-handoff can go on to merge it.
  put "$repo/.git/pr-handoff" "$branch.squash.md" <"$work/handoff.md"
  printf '%s\n' "$sha" >"$state/$job"
  # Published last week and not merged: the new branch replaces it.
  if [[ -n $(git ls-remote origin "refs/heads/$branch") ]]; then lease=" --force-with-lease"; fi
  push "$4 To publish: cd $shown && pr-handoff$lease"
}

flake() {
  check_last
  NO_COLOR=1 nix flake update 2>"$work/update.txt"
  if git diff --quiet -- flake.lock; then
    echo "Every input is current."
    return
  fi
  local sha verdict level
  sha=$(commit "flake.lock: update inputs")
  if nix run .#preflight -- --head "$sha" --base "$main" --json "$work/brief.json" >"$work/preflight.txt" 2>&1; then
    # As the night shift's dispatcher words it (brief in src/run.ts).
    verdict=$(jq -r '
      ([.hosts // {} | to_entries[] | .key as $h | .value.findings // [] | .[] | select(.level != "note") | "- \($h), \(.level): \(.text)"]
        + [.plan // [] | .[] | select(.level != "note") | "- \(.level): \(.text)"]) as $f
      | ["**Preflight: \(.verdict.level).** \(.verdict.text)"] + $f | join("\n")' "$work/brief.json")
    level=$(jq -r .verdict.level "$work/brief.json")
  else
    tail -n 40 "$work/preflight.txt"
    verdict="**Preflight failed.** \`nix run .#preflight\` in the worktree says why."
    level="preflight failed"
  fi
  {
    printf 'Every flake input moved to its newest, from main at `%s`:\n\n```\n' "${main:0:12}"
    sed -n '/^•/,$p' "$work/update.txt"
    printf '```\n\n%s\n' "$verdict"
  } >"$work/body.md"
  land "$sha" "flake.lock: update inputs" "$work/body.md" "flake.lock update ready ($level)."
}

ratchets() {
  check_last
  "$BASH" scripts/ratchets.sh --tighten
  if git diff --quiet -- scripts/ratchets.json; then
    echo "No cap is above main's measure."
    return
  fi
  {
    echo "Lowers each cap that main's measure is below, from \`scripts/ratchets.sh --tighten\`:"
    echo
    echo '```diff'
    git diff --unified=0 scripts/ratchets.json | grep '^[-+] '
    echo '```'
  } >"$work/body.md"
  local sha
  sha=$(commit "ratchets: caps lowered to main's measure")
  land "$sha" "ratchets: caps lowered to main's measure" "$work/body.md" "Ratchets: caps lowered, handoff ready."
}

# Pending while its draft is unfiled, or filed and open in the backlog that
# the night shift exports.
images_pending() {
  local backlog=${XDG_STATE_HOME:-$HOME/.local/state}/night-shift/backlog.md
  [[ -e $repo/.git/linear-handoff/image-updates.md || -e $repo/.git/linear-handoff/image-updates.filing ]] ||
    { [[ -f $backlog ]] && sed -n 's/^### [A-Z][A-Z0-9]*-[0-9]*: //p' "$backlog" | grep -qxF -- "$images_title"; }
}

images() {
  # Every host's evaluated containers, so one added anywhere is covered.
  nix eval --json .#nixosConfigurations --apply \
    'cfgs: builtins.concatLists (map (c: map (x: x.image) (builtins.attrValues c.config.virtualisation.oci-containers.containers)) (builtins.attrValues cfgs))' |
    jq -r 'unique[]' >"$work/images.txt"
  # 1, a registry that could not be read, fails the run.
  local status=0
  "$BASH" scripts/image-updates.sh <"$work/images.txt" >"$work/report.md" || status=$?
  cat -- "$work/report.md"
  case $status in
    0) echo "Every pinned image matches its registry." ;;
    2)
      if images_pending; then
        echo "Behind, and a draft or issue for it is pending."
        return
      fi
      {
        printf -- '---\ntitle: %s\n---\n\n' "$images_title"
        printf 'Found by forge-weekly on %s, at main `%s`.\n\n' "$(date +%F)" "${main:0:12}"
        cat -- "$work/report.md"
        printf '\nTo take a rebuild, replace its pin in `modules/unifi.nix` with its line above: the tag stays, so no migration runs. A new version is Nick'"'"'s decision: both images run one-way database migrations (docs/unifi.md, "Upgrading").\n'
      } | put "$repo/.git/linear-handoff" image-updates.md
      push "A pinned image is behind. The draft is ready for night-shift file."
      ;;
    *) exit 1 ;;
  esac
}

"$job"
finish
