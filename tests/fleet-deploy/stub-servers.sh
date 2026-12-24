# ./stub.sh's ssh to a server, gate or vault, as fleet-deploy's servers.ts
# reaches it: `stub-servers.sh <target> <command>`. ./servers.sh has the cases.
#
#   $FD/<host>/revision, failed its host-status
#   $FD/<host>/armed, countdown deploy-guard armed, and counting down
#   $FD/<host>/countdown-late  how many status calls after the boot it starts counting
#   $FD/<host>/staged           what its next boot runs
#   $FD/<host>/down             how many more calls it is down for
#   $FD/<host>/build-drops      the connection drops during its build, and it is
#                               down for this many calls after
#   $FD/<host>/built            what its build gives, if not main's toplevel
#   $FD/<host>/comes-back-on    what it boots, if not what was staged
#   $FD/<host>/fails-during     a unit that fails once main is running
#   $FD/<host>/<step>-fails     sudo, tang, boot, switch, build or confirm fails
#   $FD/<host>/lockout          a switch locks every later login out
#   $FD/<host>/reboot-lost      a reboot that never happens
#   $FD/<host>/never-back       a reboot it does not come back from

target=$1
command=$2
host=${target%-vpn}
h=$FD/$host

if [[ -e $h/down ]]; then
  down=$(<"$h/down")
  if ((down > 0)); then
    echo $((down - 1)) >"$h/down"
    if ((down == 1)); then
      cp "$h/staged" "$h/revision"
      [[ ! -e $h/comes-back-on ]] || cp "$h/comes-back-on" "$h/revision"
      [[ ! -e $h/armed ]] || if [[ -e $h/countdown-late ]]; then cp "$h/countdown-late" "$h/countdown-in"; else touch "$h/countdown"; fi
      [[ $(<"$h/revision") != "$(<"$FD/main")" || ! -e $h/fails-during ]] || cp "$h/fails-during" "$h/failed"
    fi
    exit 255
  fi
fi

case $command in
  host-status)
    printf 'revision\t%s\n' "$(<"$h/revision")"
    printf 'root\t/dev/stub\n'
    printf 'failed\t%s\n' "$(<"$h/failed")"
    printf 'upgrade\tmanual\n'
    ;;
  "deploy-guard status")
    if [[ -e $h/countdown-in ]]; then
      n=$(<"$h/countdown-in")
      if ((n <= 1)); then rm "$h/countdown-in" && touch "$h/countdown"; else echo $((n - 1)) >"$h/countdown-in"; fi
    fi
    if [[ -e $h/armed ]]; then echo "armed for next boot: generation 41, 15 minutes"; else echo "not armed"; fi
    [[ ! -e $h/countdown ]] || echo "countdown running now; 'deploy-guard confirm' cancels it"
    echo "running generation: 42"
    ;;
  "sudo deploy-guard confirm")
    [[ ! -e $h/confirm-fails ]] || exit 1
    rm -f "$h/armed" "$h/countdown"
    echo "Confirmed. No rollback pending."
    ;;
  *)
    # The build's session, or the deploy's: its steps in order, each exiting as its own
    # `|| exit` says when its stand-in fails.
    IFS=';' read -ra steps <<<"$command"
    for step in "${steps[@]}"; do
      case $step in
        *"sudo -v"*) [[ ! -e $h/sudo-fails ]] || exit 9 ;;
        *"sudo nix build "*)
          if [[ -e $h/build-drops ]]; then
            cp "$h/build-drops" "$h/down"
            exit 255
          fi
          [[ ! -e $h/build-fails ]] || exit 15
          if [[ -e $h/built ]]; then built=$(<"$h/built"); else built=$(jq -r --arg h "$host" '.[$h].toplevel' "$FD/servers.json"); fi
          ;;
        *'[ "$out" = '*) [[ $step == *"= '$built' ]"* ]] || exit 16 ;;
        *"systemctl start fleet-tang-binding"*) ;;
        *tang.prom*) [[ ! -e $h/tang-fails ]] || exit 11 ;;
        *"nixos-rebuild boot"*)
          [[ ! -e $h/boot-fails ]] || exit 12
          cp "$FD/main" "$h/staged"
          ;;
        *"deploy-guard arm"*) touch "$h/armed" ;;
        *"nixos-rebuild switch"*)
          [[ ! -e $h/switch-fails ]] || exit 14
          cp "$FD/main" "$h/staged"
          cp "$FD/main" "$h/revision"
          [[ ! -e $h/fails-during ]] || cp "$h/fails-during" "$h/failed"
          [[ ! -e $h/lockout ]] || echo 999 >"$h/down"
          ;;
        *"systemctl reboot"*)
          [[ -e $h/reboot-lost ]] || if [[ -e $h/never-back ]]; then echo 999; else echo 2; fi >"$h/down"
          exit 255
          ;;
        *) exit 127 ;;
      esac
    done
    ;;
esac
