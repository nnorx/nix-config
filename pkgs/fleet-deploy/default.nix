# fleet-deploy, TypeScript run on Node, which strips the types. preflight
# type-checks it and runs tests/fleet-deploy/ against it.
# home/fleet-deploy.nix says what it is for.
{
  lib,
  writeShellApplication,
  coreutils,
  curl,
  iproute2,
  openssh,
  jq,
  nodejs_24,
  deployKey,
  serverKey,
  # The nix-config main checkout it runs in (src/main.ts).
  repo,
}:
let
  src = lib.fileset.toSource {
    # Rooted at pkgs/, for night-shift's pin.ts.
    root = ../.;
    fileset = lib.fileset.unions [
      ./package.json
      ../night-shift/package.json
      ../night-shift/src/pin.ts
      ./src
    ];
  };
in
writeShellApplication {
  name = "fleet-deploy";
  # nix and git are the ones on PATH, as for preflight, so they talk to the
  # daemon and the checkout the way everything else on the machine does.
  runtimeInputs = [
    coreutils
    curl
    iproute2
    openssh
    jq
    nodejs_24
  ];
  runtimeEnv = {
    FLEET_DEPLOY_KEY = deployKey;
    FLEET_DEPLOY_SERVER_KEY = serverKey;
    FLEET_DEPLOY_REPO = repo;
  };
  text = ''exec node ${src}/fleet-deploy/src/main.ts "$@"'';
  meta.platforms = lib.platforms.linux;
}
