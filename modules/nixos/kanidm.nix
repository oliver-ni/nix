{
  config,
  lib,
  pkgs,
  ...
}:

let
  domain = "ochazuke.org";
  origin = "https://accounts.${domain}";
  port = 8443;
  tlsDir = "/var/lib/kanidm/tls";

  # `read` is how a helper gets at the password file (plain `cat` as root,
  # `sudo cat` for a person).
  loginAsIdmAdmin = read: ''
    export KANIDM_NAME=idm_admin
    KANIDM_PASSWORD=$(${read} ${config.age.secrets.kanidm-idm-admin-password.path})
    export KANIDM_PASSWORD
    kanidm login
  '';

  # kanidm-provision cannot set account policy or make service accounts, so both
  # are done with the CLI after provisioning. The strictest policy across a
  # person's groups wins and idm_all_persons defaults to MFA, so that is where
  # password-only logins have to be allowed; passkeys and TOTP stay optional.
  setup = pkgs.writeShellApplication {
    name = "kanidm-setup";
    runtimeInputs = [ config.services.kanidm.package ];
    text = ''
      export HOME
      HOME=$(mktemp -d)
      trap 'rm -rf "$HOME"' EXIT
      # On loopback: this runs while the server starts, maybe before Caddy.
      export KANIDM_URL=https://localhost:${toString port}
      export KANIDM_ACCEPT_INVALID_CERTS=true
      ${loginAsIdmAdmin "cat"}
      kanidm group account-policy credential-type-minimum idm_all_persons any
      ${watchProgressToken}
    '';
  };

  # A read-only token for watch-progress (jellyfin-client.nix) to look up
  # people's names; the group is the narrowest built-in one that can list them.
  # Delete the file and restart kanidm.service to get a new one. A failure here
  # would stop Kanidm, so it leaves the file empty, to be retried on next start.
  watchProgressToken = ''
    token=/var/lib/kanidm/watch-progress-token
    if [ ! -s "$token" ]; then
      kanidm service-account create watch-progress "Watch progress" idm_admins || true
      (
        umask 077
        {
          kanidm group add-members idm_people_pii_read watch-progress >&2 &&
            kanidm service-account api-token generate watch-progress names
        } | tail -n 1 > "$token"
      ) || : > "$token" || true
    fi
  '';

  # Creates a person, puts them in the group the OAuth2 clients admit, and
  # prints a one-time link where they set their own password or passkey. Komga
  # matches people by mail, so give the real address when it is known. The link
  # is built from the URL the CLI talks to, hence the public one.
  invite = pkgs.writeShellApplication {
    name = "ochazuke-invite";
    runtimeInputs = [ config.services.kanidm.package ];
    text = ''
      if [ $# -lt 1 ] || [ $# -gt 3 ]; then
        echo "usage: ochazuke-invite <username> [display name] [email]" >&2
        exit 64
      fi
      name=$1
      display=''${2:-$1}
      mail=''${3:-$1@${domain}}

      export KANIDM_URL=${origin}
      ${loginAsIdmAdmin "sudo cat"}
      kanidm person create "$name" "$display"
      kanidm person update "$name" --mail "$mail"
      kanidm group add-members ochazuke_users "$name"
      kanidm person credential create-reset-token "$name" --ttl 86400
    '';
  };
in
{
  age.secrets = {
    kanidm-admin-password = {
      file = ../../secrets/kanidm-admin-password.age;
      owner = "kanidm";
    };
    kanidm-idm-admin-password = {
      file = ../../secrets/kanidm-idm-admin-password.age;
      owner = "kanidm";
    };
    kanidm-oauth2-jellyfin = {
      file = ../../secrets/kanidm-oauth2-jellyfin.age;
      owner = "kanidm";
    };
    kanidm-oauth2-slicer = {
      file = ../../secrets/kanidm-oauth2-slicer.age;
      owner = "kanidm";
    };
  };

  environment.systemPackages = [ invite ];

  services.kanidm = {
    package = pkgs.kanidm_1_12.withSecretProvisioning;

    # Kanidm insists on terminating TLS itself, so it gets a self-signed
    # certificate on loopback (kanidm-tls below) and Caddy fronts it at
    # accounts.${domain} with the real one.
    server = {
      enable = true;
      settings = {
        inherit domain origin;
        bindaddress = "127.0.0.1:${toString port}";
        tls_chain = "${tlsDir}/chain.pem";
        tls_key = "${tlsDir}/key.pem";
        http_client_address_info.x-forward-for = [ "127.0.0.1" ];
        online_backup.versions = 7;
      };
    };

    # The `kanidm` CLI on the box, through Caddy like everyone else.
    client = {
      enable = true;
      settings.uri = origin;
    };

    provision = {
      enable = true;
      adminPasswordFile = config.age.secrets.kanidm-admin-password.path;
      idmAdminPasswordFile = config.age.secrets.kanidm-idm-admin-password.path;

      # People are not declared here (the repository is public); membership is
      # managed with ochazuke-invite and the CLI, so the groups are declared
      # only for the clients below to refer to.
      groups = {
        ochazuke_users.overwriteMembers = false;
        ochazuke_admins.overwriteMembers = false;
        home_assistant_users.overwriteMembers = false;
      };

      systems.oauth2 = {
        jellyfin = {
          displayName = "Jellyfin";
          originUrl = [
            "https://jellyfin.${domain}/sso/OID/redirect/ochazuke"
            "https://${domain}/sso/OID/redirect/ochazuke"
          ];
          originLanding = "https://${domain}";
          basicSecretFile = config.age.secrets.kanidm-oauth2-jellyfin.path;

          # The SSO plugin links Kanidm accounts to Jellyfin users by
          # preferred_username, so it must be the bare name rather than the
          # name@domain SPN.
          preferShortUsername = true;
          scopeMaps.ochazuke_users = [
            "openid"
            "profile"
            "email"
          ];
          claimMaps.jellyfin_roles.valuesByGroup.ochazuke_admins = [ "admin" ];
        };

        komga = {
          displayName = "Manga";
          originUrl = "https://komga.${domain}/login/oauth2/code/ochazuke";
          originLanding = "https://komga.${domain}";

          # Spring only does PKCE for public clients, and only validates RS256
          # ID tokens.
          public = true;
          enableLegacyCrypto = true;
          preferShortUsername = true;
          scopeMaps.ochazuke_users = [
            "openid"
            "profile"
            "email"
          ];
        };

        # Immich (immich.nix) additionally refuses anyone it has no account for.
        # The app.immich URL is the phone app's.
        immich = {
          displayName = "Photos";
          originUrl = [
            "https://photos.${domain}/auth/login"
            "https://photos.${domain}/user-settings"
            "app.immich:///oauth-callback"
          ];
          originLanding = "https://photos.${domain}";
          public = true;
          preferShortUsername = true;
          scopeMaps.ochazuke_admins = [
            "openid"
            "profile"
            "email"
          ];
        };

        # Home Assistant (home-assistant.nix). Not for all ochazuke_users: it
        # controls the house. home_assistant_users sign in as regular users.
        home-assistant = {
          displayName = "Home Assistant";
          originUrl = "https://ha.${domain}/auth/oidc/callback";
          originLanding = "https://ha.${domain}";
          public = true;
          preferShortUsername = true;
          scopeMaps = lib.genAttrs [ "ochazuke_admins" "home_assistant_users" ] (_: [
            "openid"
            "profile"
            "groups"
          ]);
        };

        # oauth2-proxy in front of PancakeSlicer (pancakeslicer.nix). Admins
        # only: whoever gets in can start prints.
        slicer = {
          displayName = "Slicer";
          originUrl = "https://slicer.${domain}/oauth2/callback";
          originLanding = "https://slicer.${domain}";
          basicSecretFile = config.age.secrets.kanidm-oauth2-slicer.path;
          scopeMaps.ochazuke_admins = [
            "openid"
            "email"
          ];
        };
      };
    };
  };

  systemd.services.kanidm.serviceConfig.ExecStartPost = lib.mkAfter [ (lib.getExe setup) ];

  systemd.services.kanidm-tls = {
    before = [ "kanidm.service" ];
    requiredBy = [ "kanidm.service" ];

    serviceConfig = {
      Type = "oneshot";
      User = "kanidm";
      Group = "kanidm";
      StateDirectory = "kanidm";
      StateDirectoryMode = "0700";
    };

    script = ''
      if [ ! -e ${tlsDir}/key.pem ]; then
        mkdir -p ${tlsDir}
        ${pkgs.openssl}/bin/openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
          -nodes -days 3650 -subj "/CN=accounts.${domain}" \
          -keyout ${tlsDir}/key.pem -out ${tlsDir}/chain.pem
      fi
    '';
  };
}
