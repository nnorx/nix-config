# `nix run .#merge-gate`: what `pr-handoff merge` requires of a PR's head.
# Preflight, then what it only evaluates, built: every VM test, and /etc for
# the x86 hosts but forge, so units' shellcheck and gate's nftables and Kea
# checks run. The Pis build after the merge. Arguments go to preflight, but
# --head: the builds are of the working tree.

for arg in "$@"; do
  if [[ $arg == --head ]]; then
    echo "merge-gate: builds the working tree, so takes no --head" >&2
    exit 64
  fi
done

preflight "$@"

root=$(git rev-parse --show-toplevel)
ref="git+file://$root"
tests=$(nix eval --json "$ref#checks.x86_64-linux" --apply builtins.attrNames </dev/null)
hosts=$(nix eval --json "$ref#nixosConfigurations" --apply \
  'cs: builtins.filter (n: n != "forge" && (builtins.getAttr n cs).pkgs.stdenv.hostPlatform.system == "x86_64-linux") (builtins.attrNames cs)' \
  </dev/null)
mapfile -t args < <(jq -r --arg ref "$ref" --argjson hosts "$hosts" \
  '(.[] | "\($ref)#checks.x86_64-linux.\(.)"), ($hosts[] | "\($ref)#nixosConfigurations.\(.).config.system.build.etc")' \
  <<<"$tests")
if ((${#args[@]} == 0)); then
  echo "merge-gate: nothing to build" >&2
  exit 1
fi

echo
echo "==> build $(jq length <<<"$tests") VM tests, and /etc for $(jq -r 'join(", ")' <<<"$hosts")"
SECONDS=0
# --keep-going: one failure neither hides nor stops another.
nix build --no-link --keep-going "${args[@]}" </dev/null
echo "   built in $((SECONDS / 60))m $((SECONDS % 60))s"
