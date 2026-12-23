{
  config,
  lib,
  pkgs,
  ...
}:

let
  domain = "ochazuke.org";

  # Admin UIs reachable only from the tailnet, at <name>.${domain}. Their DNS
  # records point at ochazuke's Tailscale address, so public resolvers hand
  # out an IP nobody outside the tailnet can reach; the remote_ip check is the
  # second lock.
  tailnetOnly = {
    sonarr = 8989;
    radarr = 7878;
    prowlarr = 9696;
    suwayomi = 4567;
    ha = 8123;
  };
  tailnetHosts = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: port: ''
      @${name} host ${name}.${domain}
      handle @${name} {
        handle @tailnet {
          reverse_proxy localhost:${toString port}
        }
        respond 404
      }
    '') tailnetOnly
  );
in
{
  age.secrets.cloudflare-api-token.file = ../../secrets/cloudflare-api-token.age;

  networking.firewall.allowedTCPPorts = [
    80
    443
  ];

  services = {
    cloudflare-dyndns = {
      enable = true;
      apiTokenFile = config.age.secrets.cloudflare-api-token.path;
      domains = [ domain ];
    };

    caddy = {
      enable = true;
      package = pkgs.caddy.withPlugins {
        plugins = [ "github.com/caddy-dns/cloudflare@v0.2.4" ];
        hash = "sha256-rpvV/CHi6aqTqJbMtoSDuOUIENkhOdXwbOiXtOkJEmw=";
      };
      environmentFile = "/run/caddy/env";

      # One wildcard certificate via DNS-01 covers every hostname, so adding a
      # service never triggers a new issuance (which needs the fresh name to be
      # visible to public resolvers before it can succeed). The apex is served
      # by jellyfin-client.nix.
      extraConfig = ''
        *.${domain} {
          tls {
            dns cloudflare {env.CF_API_TOKEN}
            resolvers 1.1.1.1
          }

          @tailnet remote_ip 100.64.0.0/10 fd7a:115c:a1e0::/48

          @jellyfin host jellyfin.${domain}
          handle @jellyfin {
            reverse_proxy localhost:8096
          }

          ${tailnetHosts}

          @komga host komga.${domain}
          handle @komga {
            # Komga always finishes OIDC at its own root (or /login on failure).
            # Mark only client-initiated flows so its native UI keeps working.
            handle /client-login {
              header Set-Cookie "__Host-komga-client-login=1; Path=/; Max-Age=600; Secure; HttpOnly; SameSite=Lax"
              redir * /oauth2/authorization/ochazuke 302
            }
            @clientReturn {
              path / /login
              query server_redirect=Y
              header Cookie *__Host-komga-client-login=1*
            }
            handle @clientReturn {
              header Set-Cookie "__Host-komga-client-login=; Path=/; Max-Age=0; Secure; HttpOnly; SameSite=Lax"
              redir https://${domain}/read/auth 302
            }
            handle {
              reverse_proxy localhost:25600
            }
          }

          # oauth2-proxy (pancakeslicer.nix) puts the Kanidm login in front.
          @slicer host slicer.${domain}
          handle @slicer {
            reverse_proxy localhost:4180
          }

          # The client covers requesting; Seerr's own UI stays for its admin.
          @requests host requests.${domain}
          handle @requests {
            reverse_proxy localhost:5055
          }

          # Kanidm (kanidm.nix) terminates its own TLS on loopback with a
          # self-signed certificate; Caddy's X-Forwarded-For is what it logs.
          @accounts host accounts.${domain}
          handle @accounts {
            reverse_proxy https://127.0.0.1:8443 {
              transport http {
                tls_insecure_skip_verify
              }
            }
          }

          respond 404
        }
      '';
    };
  };

  systemd.services = {
    # The upstream unit only orders after network.target, so the boot run
    # fires before DHCP finishes and fails until the timer's next tick.
    cloudflare-dyndns = {
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
    };

    # Caddy reads the token from an environment variable, but cloudflare-dyndns
    # wants the bare file, so the age secret stays bare and a oneshot bridges.
    caddy-env = {
      before = [ "caddy.service" ];
      requiredBy = [ "caddy.service" ];

      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "caddy";
        RuntimeDirectoryPreserve = true;
      };

      script = ''
        umask 077
        {
          printf 'CF_API_TOKEN=%s\n' "$(cat ${config.age.secrets.cloudflare-api-token.path})"
          printf 'SONARR_API_KEY=%s\n' "$(cat ${config.age.secrets.sonarr-api-key.path})"
        } > /run/caddy/env
      '';
    };
  };
}
