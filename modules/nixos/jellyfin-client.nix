{ inputs, pkgs, ... }:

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
in
{
  services.caddy.virtualHosts."ochazuke.org".extraConfig = ''
    tls {
      dns cloudflare {env.CF_API_TOKEN}
      resolvers 1.1.1.1
    }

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

    # Read-only Sonarr and Radarr rows for the client, keyed server-side and
    # open only to browsers holding a Seerr session (the arrs themselves have
    # no login). Mirrors docker/proxies.sh in the client repo.
    @sonarr {
      method GET
      path_regexp ^/sonarr/api/v3/(system/status|series(/[0-9]+)?|episode|queue)$
    }
    handle @sonarr {
      forward_auth localhost:5055 {
        # The trailing `?` drops the client's query string, which Seerr's
        # validator would otherwise reject as unknown parameters.
        uri /api/v1/auth/me?
      }
      uri strip_prefix /sonarr
      reverse_proxy localhost:8989 {
        header_up X-Api-Key {env.SONARR_API_KEY}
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
      forward_auth localhost:5055 {
        # The trailing `?` drops the client's query string, which Seerr's
        # validator would otherwise reject as unknown parameters.
        uri /api/v1/auth/me?
      }
      uri strip_prefix /radarr
      reverse_proxy localhost:7878 {
        header_up X-Api-Key {env.RADARR_API_KEY}
        header_up -Cookie
      }
    }
    handle /radarr/* {
      respond 404
    }

    # What the arrs' searches found and rejected (request-reasons in media.nix).
    handle /request-reasons.json {
      forward_auth localhost:5055 {
        uri /api/v1/auth/me?
      }
      encode
      root * /var/lib/request-reasons
      header Cache-Control no-cache
      file_server
    }

    # Manga requests (manga.nix), for the same Seerr sessions as the Sonarr
    # reads above.
    handle_path /suwayomi/* {
      forward_auth localhost:5055 {
        uri /api/v1/auth/me?
      }
      reverse_proxy 127.0.0.1:4568 {
        header_up -Cookie
      }
    }

    @assets path /assets/*
    header @assets Cache-Control "public, max-age=31536000, immutable"

    handle {
      try_files {path} /index.html
      file_server
    }
  '';
}
