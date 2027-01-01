{
  config,
  lib,
  pkgs,
  ...
}:

let
  domain = "ochazuke.org";

  # Admin UIs reachable only over Tailscale or the UniFi router's VPN, at
  # <name>.${domain}. Public DNS points them at ochazuke's Tailscale address,
  # which the internet can't reach; the router's own DNS answers with the LAN
  # address, which its VPN clients use. Most have no login, so the remote_ip
  # check keeps the rest of the LAN out.
  vpnOnly = {
    sonarr = 8989;
    radarr = 7878;
    prowlarr = 9696;
    suwayomi = 4567;
    ha = 8123;
  };
  vpnHosts = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: port: ''
      @${name} host ${name}.${domain}
      handle @${name} {
        handle @vpn {
          reverse_proxy localhost:${toString port}
        }
        respond 404
      }
    '') vpnOnly
  );

  # Our own sign-in, app approval and account setup pages (kanidm/pages), shown
  # in place of Kanidm's.
  accountPages =
    let
      qrcode = pkgs.fetchurl {
        url = "https://registry.npmjs.org/qrcode-generator/-/qrcode-generator-2.0.4.tgz";
        hash = "sha256-AuLhipmpCwLa2UCFH1m3w8X9GrecvezoWVywYyiHgVk=";
      };
    in
    pkgs.runCommand "account-pages" { } ''
      mkdir $out
      cp ${./kanidm/pages}/* $out
      tar -xzOf ${qrcode} package/dist/qrcode.js > $out/qrcode.js
    '';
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

      globalConfig = ''
        acme_dns cloudflare {file./run/credentials/caddy.service/cloudflare-api-token}
        tls_resolvers 1.1.1.1
      '';

      # One wildcard certificate via DNS-01 covers every hostname, so adding a
      # service never triggers a new issuance (which needs the fresh name to be
      # visible to public resolvers before it can succeed). The apex is served
      # by jellyfin-client.nix.
      extraConfig = ''
        *.${domain} {
          @vpn remote_ip 100.64.0.0/10 fd7a:115c:a1e0::/48 192.168.2.0/24

          @jellyfin host jellyfin.${domain}
          handle @jellyfin {
            reverse_proxy localhost:8096
          }

          ${vpnHosts}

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

          # Until Immich has an admin, its sign-up endpoint makes one of any
          # visitor.
          @photos host photos.${domain}
          handle @photos {
            respond /api/auth/admin-sign-up* 404
            reverse_proxy localhost:2283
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
            @pages {
              method GET HEAD
              path /ui /ui/ /ui/login /ui/oauth2 /ui/reset /ui/apps /ui/profile /ui/update_credentials
            }
            handle @pages {
              root ${accountPages}
              rewrite /index.html
              header {
                Cache-Control no-cache
                Content-Security-Policy "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
                Referrer-Policy no-referrer
                X-Content-Type-Options nosniff
              }
              file_server
            }
            handle_path /pages/* {
              root ${accountPages}
              header Cache-Control no-cache
              header X-Content-Type-Options nosniff
              file_server
            }

            # Kanidm's app approval API ignores its own session cookie and only
            # reads a bearer token. The pages can't read that cookie, so Caddy
            # passes it on, and only for requests those pages made.
            @approve {
              method POST
              path /oauth2/authorise /oauth2/authorise/permit
              header Origin https://accounts.${domain}
            }
            handle @approve {
              reverse_proxy https://127.0.0.1:8443 {
                header_up Authorization "Bearer {http.request.cookie.bearer}"
                transport http {
                  tls_insecure_skip_verify
                }
              }
            }

            handle {
              reverse_proxy https://127.0.0.1:8443 {
                transport http {
                  tls_insecure_skip_verify
                }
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

    caddy.serviceConfig.LoadCredential = [
      "cloudflare-api-token:${config.age.secrets.cloudflare-api-token.path}"
      "sonarr-api-key:${config.age.secrets.sonarr-api-key.path}"
      "radarr-api-key:${config.age.secrets.radarr-api-key.path}"
    ];
  };
}
