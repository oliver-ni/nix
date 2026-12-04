{ config, ... }:

let
  domain = "ochazuke.org";
in
{
  # PancakeSlicer (web UI, Go service and OrcaSlicer engine in one image) at
  # https://slicer.${domain}. Projects, models, profiles and printers live in
  # /var/lib/pancakeslicer. Hardening follows upstream's
  # deploy/docker-compose.yml.
  virtualisation.oci-containers.containers.pancakeslicer = {
    image = "docker.io/zimengxiong/pancakeslicer:0.5.10";
    volumes = [ "/var/lib/pancakeslicer:/data" ];
    environment = {
      ORCA_WEB_LISTEN = "127.0.0.1:6868";
      ORCA_WEB_PRINTER_NETWORK = "lan";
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
