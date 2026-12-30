{
  config,
  inputs,
  pkgs,
  ...
}:

let
  # oliver-ni/jellyfin-client: a static SPA. The Jellyfin URL is baked in so
  # sign-in skips the address step and leads with the Kanidm account through
  # Jellyfin's SSO plugin; Seerr is reached through the same origin under
  # /seerr.
  client = inputs.jellyfin-client.packages.${pkgs.stdenv.hostPlatform.system}.default.override {
    jellyfinUrl = "https://jellyfin.ochazuke.org";
    ssoProvider = "ochazuke";
    brandMark = "🍵";
  };

  watchProgress = pkgs.writers.writePython3Bin "watch-progress" {
    flakeIgnore = [
      "E501"
      "W503"
    ];
  } (builtins.readFile ./jellyfin-client/watch-progress.py);
in
{
  # Lets a request through only with a valid Seerr session. The trailing `?`
  # drops the client's query string, which Seerr's validator would otherwise
  # reject as unknown parameters.
  services.caddy.extraConfig = ''
    (seerr_session) {
      forward_auth localhost:5055 {
        uri /api/v1/auth/me?
      }
    }
  '';

  services.caddy.virtualHosts."ochazuke.org".extraConfig = ''
    root * ${client}

    # The SSO plugin's pages run on this origin with the Host kept, so they
    # hand the token to the client rather than to jellyfin-web (see
    # src/lib/sso.ts in the client); Kanidm knows this redirect URI too.
    handle /sso/* {
      reverse_proxy localhost:8096
    }

    handle_path /seerr/* {
      reverse_proxy localhost:5055
    }

    # Sonarr and Radarr rows for the client, keyed server-side and
    # open only to browsers holding a Seerr session (the arrs themselves have
    # no login). Mirrors docker/proxies.sh in the client repo.
    @sonarr {
      method GET
      path_regexp ^/sonarr/api/v3/(system/status|series(/[0-9]+)?|episode|queue)$
    }
    handle @sonarr {
      import seerr_session
      uri strip_prefix /sonarr
      reverse_proxy localhost:8989 {
        header_up X-Api-Key {file./run/credentials/caddy.service/sonarr-api-key}
        header_up -Cookie
      }
    }
    # Imports only: other history events carry download links with Prowlarr's
    # API key in them.
    @sonarr-imports {
      method GET
      path /sonarr/api/v3/history/series
      vars_regexp {query} ^seriesId=[0-9]+&eventType=3$
    }
    handle @sonarr-imports {
      import seerr_session
      uri strip_prefix /sonarr
      reverse_proxy localhost:8989 {
        header_up X-Api-Key {file./run/credentials/caddy.service/sonarr-api-key}
        header_up -Cookie
      }
    }
    # The arrs ask qBittorrent for progress once a minute; the client posts
    # here for more while someone watches a download. The body is set here, so
    # no other command gets through.
    @sonarr-refresh {
      method POST
      path /sonarr/refresh-downloads
    }
    handle @sonarr-refresh {
      import seerr_session
      rewrite * /api/v3/command
      request_body {
        set `{"name":"RefreshMonitoredDownloads"}`
      }
      reverse_proxy localhost:8989 {
        header_up X-Api-Key {file./run/credentials/caddy.service/sonarr-api-key}
        header_up Content-Type application/json
        header_up -Cookie
      }
    }
    handle /sonarr/* {
      respond 404
    }

    @radarr {
      method GET
      path_regexp ^/radarr/api/v3/(movie|queue)$
    }
    handle @radarr {
      import seerr_session
      uri strip_prefix /radarr
      reverse_proxy localhost:7878 {
        header_up X-Api-Key {file./run/credentials/caddy.service/radarr-api-key}
        header_up -Cookie
      }
    }
    @radarr-refresh {
      method POST
      path /radarr/refresh-downloads
    }
    handle @radarr-refresh {
      import seerr_session
      rewrite * /api/v3/command
      request_body {
        set `{"name":"RefreshMonitoredDownloads"}`
      }
      reverse_proxy localhost:7878 {
        header_up X-Api-Key {file./run/credentials/caddy.service/radarr-api-key}
        header_up Content-Type application/json
        header_up -Cookie
      }
    }
    handle /radarr/* {
      respond 404
    }

    # What the arrs' searches found and rejected (request-reasons in media.nix).
    handle /request-reasons.json {
      import seerr_session
      encode
      root * /var/lib/request-reasons
      header Cache-Control no-cache
      file_server
    }

    # Manga requests (manga.nix), for the same Seerr sessions as the Sonarr
    # reads above.
    handle_path /suwayomi/* {
      import seerr_session
      reverse_proxy 127.0.0.1:4568 {
        header_up -Cookie
      }
    }

    # Where everyone is in a show; it checks the caller's Jellyfin token itself.
    handle_path /watch-progress/* {
      reverse_proxy 127.0.0.1:4569
    }

    @assets path /assets/*
    header @assets Cache-Control "public, max-age=31536000, immutable"

    handle {
      try_files {path} /index.html
      file_server
    }
  '';

  # Everyone's place in a show, which Jellyfin only tells an admin.
  age.secrets.jellyfin-api-key.file = ../../secrets/jellyfin-api-key.age;
  systemd.services.watch-progress = {
    description = "Other people's watch progress for jellyfin-client";
    after = [
      "jellyfin.service"
      "kanidm.service"
    ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      JELLYFIN_URL = "http://127.0.0.1:8096";
      KANIDM_URL = "https://accounts.ochazuke.org";
      PORT = "4569";
    };
    serviceConfig = {
      ExecStart = "${watchProgress}/bin/watch-progress";
      DynamicUser = true;
      LoadCredential = [
        "jellyfin-api-key:${config.age.secrets.jellyfin-api-key.path}"
        "kanidm-token:/var/lib/kanidm/watch-progress-token"
      ];
      Restart = "on-failure";
    };
  };
}
