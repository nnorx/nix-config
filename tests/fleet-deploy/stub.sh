# The tools fleet-deploy reaches the world through, stood in for by one script:
# the first argument names the tool. Each call is logged to $FD/log, and the
# case's files under $FD say how to answer. tests/fleet-deploy/run.sh has the
# cases.
#
#   $FD/main                    the commit the hosts' upgrade lands on
#   $FD/hosts.json, brief.json  what `nix eval` answers: the Pis, or the brief
#   $FD/eval-fails, base-fails  main's side of the brief, or the base's, fails
#   $FD/now                     the time `date` tells
#   $FD/away                    forge's tunnel is up, as `ip` tells
#   $FD/servers.json            the servers, as `nix eval` answers; ssh to one is
#                               ./stub-servers.sh
#   $FD/<host>/<fact>           the host's status: revision, next-boot,
#                               staged, hold, failed
#   $FD/<host>/kernel           its upgrade stages a kernel, not a switch
#   $FD/<host>/self-reboots     and then reboots by itself, as in the window
#   $FD/<host>/upgrade-fails    its upgrade fails
#   $FD/<host>/upgrade-lands    its upgrade lands here instead of on main
#   $FD/<host>/upgrade-waits    its upgrade runs until fleet-deploy prints this
#   $FD/<host>/fails-during     a unit that fails once main is running
#   $FD/<host>/reboot-lost      a reboot request that never reaches it
#   $FD/<host>/down             how many more status calls it is down for
#   $FD/misses-<hash>           how many more times the cache says 404
#   $FD/run                     cache.yml's run: "status conclusion", none,
#                               or error for a rate-limited answer

tool=$1
shift
printf '%s %s\n' "$tool" "$*" >>"$FD/log"

host_status() {
  local h=$FD/$1
  printf 'revision\t%s\n' "$(<"$h/revision")"
  printf 'root\t/dev/stub\n'
  printf 'failed\t%s\n' "$(<"$h/failed")"
  printf 'upgrade\tsuccess\n'
  printf 'next-boot\t%s\n' "$(<"$h/next-boot")"
  printf 'staged\t%s\n' "$(<"$h/staged")"
  printf 'hold\t%s\n' "$(<"$h/hold")"
}

# Main is running: whatever fails under it now has.
running_main() {
  local h=$FD/$1
  [[ -e $h/fails-during ]] || return 0
  if [[ $(<"$h/failed") == none ]]; then
    cp "$h/fails-during" "$h/failed"
  else
    echo "$(<"$h/failed") $(<"$h/fails-during")" >"$h/failed"
  fi
}

case $tool in
  sleep) ;;

  ssh-add) ;;

  date) cat "$FD/now" ;;

  ip) [[ -e $FD/away ]] ;;

  ssh)
    # Without -n, real ssh reads stdin, the answers meant for the prompts.
    [[ " $* " == *" -n "* ]] || cat >/dev/null
    # ... -- deploy@<host> <verb>
    target=${*: -2:1}
    verb=${*: -1}
    [[ $target == deploy@* ]] || exec "$BASH" "${BASH_SOURCE%/*}/stub-servers.sh" "$target" "$verb"
    host=${target#deploy@}
    h=$FD/$host
    if [[ -e $h/down ]]; then
      down=$(<"$h/down")
      if ((down > 0)); then
        echo $((down - 1)) >"$h/down"
        if ((down == 1)); then
          # Back up, in what was staged.
          cp "$h/next-boot" "$h/revision"
          echo no >"$h/staged"
          running_main "$host"
        fi
        exit 255
      fi
    fi
    case $verb in
      status) host_status "$host" ;;
      upgrade)
        if [[ -e $h/upgrade-waits ]]; then
          for ((i = 0; i < 5000; i++)); do
            ! grep -qF -- "$(<"$h/upgrade-waits")" "$FD/out" || break
          done
        fi
        if [[ -e $h/upgrade-fails ]]; then
          echo "stand-in upgrade failed" >&2
          exit 1
        fi
        lands=$(<"$FD/main")
        [[ ! -e $h/upgrade-lands ]] || lands=$(<"$h/upgrade-lands")
        if [[ -e $h/kernel ]]; then
          echo "$lands" >"$h/next-boot"
          echo yes >"$h/staged"
        else
          echo "$lands" >"$h/revision"
          echo "$lands" >"$h/next-boot"
          running_main "$host"
        fi
        host_status "$host"
        if [[ -e $h/self-reboots ]]; then echo 2 >"$h/down"; fi
        ;;
      reboot)
        # The session closes before the agent answers.
        [[ -e $h/reboot-lost ]] || echo 2 >"$h/down"
        exit 255
        ;;
      hold | release)
        if [[ $verb == hold ]]; then echo yes >"$h/hold"; else echo no >"$h/hold"; fi
        printf 'hold\t%s\n' "$(<"$h/hold")"
        ;;
      *) exit 64 ;;
    esac
    ;;

  nix)
    case $1 in
      eval)
        # nix eval --impure --json --expr 'import ".../scripts/preflight-eval.nix" { ref = "...?rev=<rev>"; ... }'
        if [[ $* == *preflight-eval.nix* ]]; then
          side=base
          [[ $* != *"rev=$(<"$FD/main")\"; "* ]] || side=main
          if [[ ($side == main && -e $FD/eval-fails) || ($side == base && -e $FD/base-fails) ]]; then
            echo "error: stand-in evaluation failed" >&2
            exit 1
          fi
          jq -n --rawfile b "$FD/brief.json" '{hosts: {}, homes: {}, brief: ($b | fromjson? // .)}'
        else
          if [[ $* == *deploy-guard* ]]; then cat "$FD/servers.json"; else cat "$FD/hosts.json"; fi
        fi
        ;;
      *) exit 1 ;;
    esac
    ;;

  curl)
    url=${*: -1}
    case $url in
      *.narinfo)
        hash=${url##*/}
        hash=${hash%.narinfo}
        misses=0
        [[ ! -e $FD/misses-$hash ]] || misses=$(<"$FD/misses-$hash")
        if ((misses > 0)); then
          echo $((misses - 1)) >"$FD/misses-$hash"
          printf 404
        else
          printf 200
        fi
        ;;
      *api.github.com*)
        read -r status conclusion <"$FD/run"
        case $status in
          none) echo '{"total_count": 0, "workflow_runs": []}' ;;
          error) echo '{"message": "API rate limit exceeded"}' ;;
          *)
            jq -n --arg s "$status" --arg c "$conclusion" \
              '{workflow_runs: [{status: $s, conclusion: (if $c == "-" then null else $c end)}]}'
            ;;
        esac
        ;;
      *) exit 1 ;;
    esac
    ;;

  *) exit 1 ;;
esac
