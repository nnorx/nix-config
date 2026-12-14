# OpenCloud, the household's drive (docs/vault.md, "Drive"). Everything it
# keeps lives on the array's drive subvolume, the files in `files` and its
# state in `state`, its generated config among it, so one btrbk snapshot holds
# them all at one instant. Thumbnails and the search index, which it rebuilds,
# stay on the SSD.
{
  config,
  lib,
  pkgs,
  net,
  ...
}:
let
  drive = "/srv/drive";
  files = "${drive}/files";
  state = "${drive}/state";
  configDir = "${state}/config";
  cache = "/var/cache/opencloud";
  oc = lib.getExe config.services.opencloud.package;

  # Every internal listener but NATS and the runtime's, by the setting that
  # moves it, from each service's config in OpenCloud's source. Each takes
  # the next number from net.ports.opencloudInternal, in this order.
  kinds = {
    ACTIVITYLOG = [ "HTTP" ];
    APP_PROVIDER = [ "GRPC" ];
    APP_REGISTRY = [ "GRPC" ];
    AUTH_APP = [
      "GRPC"
      "HTTP"
    ];
    AUTH_BASIC = [ "GRPC" ];
    AUTH_MACHINE = [ "GRPC" ];
    AUTH_SERVICE = [ "GRPC" ];
    CLIENTLOG = [ ];
    EVENTHISTORY = [ "GRPC" ];
    FRONTEND = [ "HTTP" ];
    # Its gRPC is OC_GATEWAY_GRPC_ADDR, which its clients read too.
    GATEWAY = [ ];
    GRAPH = [ "HTTP" ];
    GROUPS = [ "GRPC" ];
    IDM = [ ];
    IDP = [ "HTTP" ];
    NATS = [ ];
    OCM = [
      "GRPC"
      "HTTP"
    ];
    OCS = [ "HTTP" ];
    POSTPROCESSING = [ ];
    PROXY = [ ];
    SEARCH = [ "GRPC" ];
    SETTINGS = [
      "GRPC"
      "HTTP"
    ];
    SHARING = [ "GRPC" ];
    SSE = [ "HTTP" ];
    STORAGE_PUBLICLINK = [ "GRPC" ];
    STORAGE_SHARES = [ "GRPC" ];
    STORAGE_SYSTEM = [
      "GRPC"
      "HTTP"
    ];
    STORAGE_USERS = [
      "GRPC"
      "HTTP"
    ];
    THUMBNAILS = [ "HTTP" ];
    USERLOG = [ "HTTP" ];
    USERS = [ "GRPC" ];
    WEB = [ "HTTP" ];
    WEBDAV = [ "HTTP" ];
    WEBFINGER = [ "HTTP" ];
  };
  settings = [
    "NATS_NATS"
    "OC_RUNTIME"
    "OC_GATEWAY_GRPC_ADDR"
  ]
  ++ lib.concatLists (
    lib.mapAttrsToList (s: ks: map (k: "${s}_${k}_ADDR") ([ "DEBUG" ] ++ ks)) kinds
  );
  first = net.ports.opencloudInternal;
  last = net.ports.opencloudInternalLast;
  port = lib.listToAttrs (lib.imap0 (i: s: lib.nameValuePair s (first + i)) settings);
  at = s: "127.0.0.1:${toString port.${s}}";
  nats = at "NATS_NATS";

  # As OpenCloud's own user: the folders, and the config at first start,
  # with generated secrets (its services' passwords, token and transfer
  # keys) and the IDs its state refers to. Restored with the state, it keeps
  # shares and sync clients working. The admin's password is not taken from
  # the environment here, so the config holds a random one nobody reads;
  # the service's environment sets the real one, and `--quiet` prints none.
  init = pkgs.writeShellScript "opencloud-init" ''
    set -eu
    ${pkgs.coreutils}/bin/install -d -m 0700 ${files} ${state} ${configDir}
    if [ ! -e ${configDir}/opencloud.yaml ]; then
      ${pkgs.coreutils}/bin/env -u IDM_ADMIN_PASSWORD -u ADMIN_PASSWORD \
        ${oc} init --insecure false --quiet --config-path ${configDir}
    fi
  '';
in
{
  assertions = [
    {
      assertion = lib.length settings <= last - first + 1;
      message = "opencloud.nix lists more listeners than net.ports.opencloudInternal to opencloudInternalLast holds.";
    }
    {
      assertion = lib.all (n: n < first || n > last) (
        lib.attrValues (
          removeAttrs net.ports [
            "opencloudInternal"
            "opencloudInternalLast"
          ]
        )
      );
      message = "A net.ports entry falls between opencloudInternal and opencloudInternalLast, which OpenCloud's services take.";
    }
  ];

  services.opencloud = {
    enable = true;
    # The rolling release, which the flake's nixpkgs moves; OpenCloud cannot
    # go back to an older one.
    package = pkgs.opencloud;
    address = "127.0.0.1";
    port = net.ports.opencloud;
    # A stand-in: the site's name is OC_URL in opencloud.env, which overrides
    # it, so the domain stays out of the store.
    url = "https://drive.invalid";
    stateDir = state;
    environmentFile = config.sops.templates."opencloud.env".path;
    environment =
      lib.mapAttrs (_: n: "127.0.0.1:${toString n}") (
        removeAttrs port [
          "NATS_NATS"
          "OC_RUNTIME"
        ]
      )
      // {
        OC_CONFIG_DIR = configDir;
        OC_LOG_LEVEL = "warn";
        # Caddy terminates TLS, so the proxy speaks HTTP on loopback, and
        # what OpenCloud fetches from its own name is checked.
        PROXY_TLS = "false";
        OC_INSECURE = "false";
        PROXY_ENABLE_BASIC_AUTH = "false";

        NATS_NATS_HOST = "127.0.0.1";
        NATS_NATS_PORT = toString port.NATS_NATS;
        MICRO_REGISTRY_ADDRESS = nats;
        OC_EVENTS_ENDPOINT = nats;
        OC_CACHE_STORE_NODES = nats;
        OC_PERSISTENT_STORE_NODES = nats;
        OC_RUNTIME_HOST = "127.0.0.1";
        OC_RUNTIME_PORT = toString port.OC_RUNTIME;
        STORAGE_USERS_DATA_SERVER_URL = "http://${at "STORAGE_USERS_HTTP_ADDR"}/data";
        STORAGE_SYSTEM_DATA_SERVER_URL = "http://${at "STORAGE_SYSTEM_HTTP_ADDR"}/data";
        OCM_OCM_STORAGE_DATA_SERVER_URL = "http://${at "OCM_HTTP_ADDR"}/data";
        WEBDAV_THUMBNAILS_GENERATOR_URL = "http://${at "THUMBNAILS_HTTP_ADDR"}";

        # Plain files, in folders by user name, which read without OpenCloud.
        # The watch picks up files written there from outside, as an import
        # is, without a restart.
        STORAGE_USERS_DRIVER = "posix";
        STORAGE_USERS_POSIX_ROOT = files;
        STORAGE_USERS_POSIX_PERSONAL_SPACE_PATH_TEMPLATE = "users/{{.User.Username}}";
        STORAGE_USERS_POSIX_WATCH_FS = "true";
        THUMBNAILS_FILESYSTEMSTORAGE_ROOT = "${cache}/thumbnails";
        SEARCH_ENGINE_BLEVE_DATA_PATH = "${cache}/search";

        # Nothing asks OpenCloud's servers: no update check, no app store, and
        # no office or other external apps.
        FRONTEND_CHECK_FOR_UPDATES = "false";
        WEB_UI_CORE_APPS = lib.concatStringsSep "," [
          "files"
          "search"
          "text-editor"
          "pdf-viewer"
          "admin-settings"
          "epub-reader"
          "preview"
        ];
      };
  };

  sops.secrets.services-domain = { };
  sops.secrets.opencloud-admin-password = { };
  # The admin's password counts only at first start, when the account is
  # made; after that it is changed in OpenCloud.
  sops.templates."opencloud.env" = {
    content = ''
      OC_URL=https://drive.${config.sops.placeholder.services-domain}
      IDM_ADMIN_PASSWORD=${config.sops.placeholder.opencloud-admin-password}
    '';
    restartUnits = [ "opencloud.service" ];
  };

  # The module's own first start runs `opencloud init` under `set -x`, which
  # prints the admin's password; `init` above replaces it.
  systemd.services.opencloud-init-config.enable = false;
  # Its rules would make the state folder beneath the array when that is
  # unmounted, and its user's home there.
  systemd.tmpfiles.settings."10-opencloud" = lib.mkForce { };

  # Fixed, since the array outlives the SSD, as Immich's.
  users.users.opencloud = {
    uid = 392;
    home = lib.mkForce "/var/empty";
    createHome = lib.mkForce false;
  };
  users.groups.opencloud.gid = 392;

  systemd.services.opencloud = {
    # Started by the mount, not the boot, as immich-server is.
    wantedBy = lib.mkForce [ "srv-drive.mount" ];
    unitConfig.RequiresMountsFor = [ drive ];
    # The posix storage's watch runs inotifywait.
    path = [ pkgs.inotify-tools ];
    serviceConfig = {
      ExecStartPre = [
        "+${pkgs.coreutils}/bin/chown opencloud:opencloud ${drive}"
        "+${pkgs.coreutils}/bin/chmod 0700 ${drive}"
        init
      ];
      # The state folder does not exist before the first `init`.
      WorkingDirectory = lib.mkForce cache;
      ReadWritePaths = [ drive ];
      CacheDirectory = "opencloud";
      CacheDirectoryMode = "0700";
      UMask = "0077";
      CapabilityBoundingSet = [ "" ];
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      RemoveIPC = true;
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
      ];
    };
  };

  # For its own commands, as docs/vault.md runs them.
  environment.systemPackages = [ config.services.opencloud.package ];

  fleetAlerts.failure = [ "opencloud" ];
}
