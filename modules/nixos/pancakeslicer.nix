{ config, pkgs, ... }:

let
  domain = "ochazuke.org";
  version = "0.5.10";

  # oliver-ni/PancakeSlicer's external-beside-ams branch: upstream v${version}
  # plus the P2S external spool listed beside the AMS slots (upstream hides
  # it while an AMS is attached). Only the web UI and the Go server are
  # rebuilt and mounted over the ones in upstream's image.
  src = pkgs.fetchFromGitHub {
    owner = "oliver-ni";
    repo = "PancakeSlicer";
    rev = "c94430d52d5f17740f4f932e042b64d45ef1fd86";
    hash = "sha256-aDOY+nw3RHHK3xcCtj3ptxZhTYAtOtNfHhQ3xOTozJk=";
  };

  web = pkgs.buildNpmPackage {
    pname = "pancakeslicer-web";
    inherit version src;
    sourceRoot = "source/web";
    npmDepsHash = "sha256-M1/zkZ5rBX5kmgWloHTsWtJlSKC3AvzU08rIGJJUEOs=";
    installPhase = ''
      find dist \( -name '*.map' -o -name '*.d.ts' -o -name bundle-report.json \) -delete
      cp -r dist $out
    '';
  };

  server = pkgs.buildGoModule {
    pname = "pancakeslicer-server";
    inherit version src;
    sourceRoot = "source/server";
    vendorHash = null;
    env.CGO_ENABLED = 0;
    ldflags = [
      "-s"
      "-w"
      "-X main.buildRevision=${src.rev}"
    ];
    doCheck = false;
    postInstall = "mv $out/bin/* $out/bin/orca-webapp-server";
  };
in
{
  # PancakeSlicer (web UI, Go service and OrcaSlicer engine in one image) at
  # https://slicer.${domain}. Projects, models, profiles and printers live in
  # /var/lib/pancakeslicer. Hardening follows upstream's
  # deploy/docker-compose.yml.
  virtualisation.oci-containers.containers.pancakeslicer = {
    image = "docker.io/zimengxiong/pancakeslicer:${version}";
    volumes = [
      "/var/lib/pancakeslicer:/data"
      "${web}:/app/web:ro"
      "${server}/bin/orca-webapp-server:/app/engine/orca-webapp-server:ro"
    ];
    environment = {
      ORCA_WEB_LISTEN = "127.0.0.1:6868";
      ORCA_WEB_PRINTER_NETWORK = "lan";
      ORCA_WEB_SOURCE_URL = "https://github.com/oliver-ni/PancakeSlicer";
    };

    # Host networking: printer discovery (SSDP multicast and a subnet scan)
    # only sees the LAN from the host's interfaces.
    extraOptions = [
      "--network=host"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--memory=8g"
    ];
  };

  # The image runs as UID/GID 65532.
  systemd.tmpfiles.rules = [ "d /var/lib/pancakeslicer 0750 65532 65532 -" ];

  # PancakeSlicer has no login and anyone who reaches it can start prints, so
  # Caddy (proxy.nix) sends everything through oauth2-proxy, which signs
  # people in with Kanidm (the `slicer` client in kanidm.nix).
  age.secrets = {
    slicer-oauth2-client-secret.file = ../../secrets/kanidm-oauth2-slicer.age;
    slicer-cookie-secret.file = ../../secrets/slicer-cookie-secret.age;
  };

  services.oauth2-proxy = {
    enable = true;
    provider = "oidc";
    oidcIssuerUrl = "https://accounts.${domain}/oauth2/openid/slicer";
    clientID = "slicer";
    clientSecretFile = config.age.secrets.slicer-oauth2-client-secret.path;
    cookie.secretFile = config.age.secrets.slicer-cookie-secret.path;
    redirectURL = "https://slicer.${domain}/oauth2/callback";
    upstream = [ "http://127.0.0.1:6868" ];
    reverseProxy = true;
    scope = "openid email";

    # Kanidm decides who gets in (the client's scope map).
    email.domains = [ "*" ];

    extraConfig = {
      code-challenge-method = "S256";
      skip-provider-button = true;

      # The default 30 s cuts off URL imports, which answer only once the
      # model is downloaded.
      upstream-timeout = "10m";
    };
  };

  # oauth2-proxy exits when it cannot fetch the issuer's discovery document,
  # which is served by Kanidm through Caddy; without the ordering it burns
  # through systemd's start limit at boot and stays down.
  systemd.services.oauth2-proxy = rec {
    after = [
      "kanidm.service"
      "caddy.service"
    ];
    wants = after;
  };
}
