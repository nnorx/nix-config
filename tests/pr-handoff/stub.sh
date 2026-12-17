# The tools pr-handoff reaches GitHub and the screen through, stood in for by
# one script: the first argument names the tool. Each call is logged to
# $PH/log. tests/pr-handoff/run.sh has the cases.
#
#   $PH/pr        what `gh pr view <number>` answers: state, head, base, head id,
#                 url
#   $PH/view      what `gh pr view <branch>` answers: number, state, base.
#                 `gh pr create` writes it, and $PH/pr if there is none, as PR 1
#   $PH/on-less   a script the first `less` runs, as if during the review
#   $PH/less-<n>  what the nth `less`, from 0, was handed
#   $PH/body      the body file `gh pr create` was handed
#   $PH/checks    what `gh pr checks --json` answers, if not two checks that pass
#   $PH/checks.<n>  what its nth call, from 1, answers instead
#   $PH/checks-exit  the status it then exits with, if not 0
#   $PH/gate      the status `nix run .#merge-gate` exits with, after logging the
#                 commit and directory it ran in

tool=$1
shift
printf '%s %s\n' "$tool" "$*" >>"$PH/log"

case $tool in
  code) ;;

  less)
    n=$(find "$PH" -maxdepth 1 -name 'less-*' | wc -l)
    cat >"$PH/less-$n"
    if [[ -e $PH/on-less ]]; then
      mv "$PH/on-less" "$PH/on-less.done"
      "$BASH" -euo pipefail "$PH/on-less.done"
    fi
    ;;

  gh)
    case "$1 $2" in
      "pr view")
        if [[ $3 =~ ^[0-9]+$ ]]; then
          [[ -e $PH/pr ]] || exit 1
          cat "$PH/pr"
        else
          [[ -e $PH/view ]] || exit 1
          cat "$PH/view"
        fi
        ;;
      "pr create")
        into="" head=""
        while [[ $# -gt 0 ]]; do
          case $1 in
            --body-file) cp "$2" "$PH/body" ;;
            --base) into=$2 ;;
            --head) head=$2 ;;
          esac
          shift
        done
        echo "1 OPEN $into" >"$PH/view"
        [[ -e $PH/pr ]] || echo "OPEN $head $into $(git rev-parse HEAD) https://github.invalid/o/r/pull/1" >"$PH/pr"
        echo "https://github.invalid/pull/1"
        ;;
      "pr diff") echo "stand-in diff" ;;
      "pr checks")
        n=$(grep -c '^gh pr checks' "$PH/log")
        if [[ -e $PH/checks.$n ]]; then
          cat "$PH/checks.$n"
        elif [[ -e $PH/checks ]]; then
          cat "$PH/checks"
          [[ ! -e $PH/checks-exit ]] || exit "$(<"$PH/checks-exit")"
        else
          echo '[{"name":"preflight","workflow":"ci","state":"SUCCESS","bucket":"pass"},{"name":"docs","workflow":"ci","state":"SKIPPED","bucket":"skipping"}]'
        fi
        ;;
      "pr merge")
        # gh's local delete, which --repo turns off, as far as its
        # message when the branch is out where it runs.
        if [[ " $* " != *" --repo "* ]]; then
          head=$(cut -d' ' -f2 "$PH/pr")
          if [[ $(git symbolic-ref --quiet --short HEAD) == "$head" ]]; then
            echo "! Branch $head is checked out in the current worktree ($PWD); skipping local delete" >&2
          fi
        fi
        ;;
      "pr edit") ;;
      *) exit 1 ;;
    esac
    ;;

  nix)
    [[ $1 == run ]] || exit 1
    printf 'gate ran at %s in %s\n' "$(git rev-parse HEAD)" "$PWD" >>"$PH/log"
    exit "$(<"$PH/gate")"
    ;;

  *) exit 1 ;;
esac
