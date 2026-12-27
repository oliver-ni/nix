{
  config,
  lib,
  pkgs,
  ...
}:

let
  mediaDir = "/tank/media";
  group = "media";

  # The *arr services take their API key via an environment variable, but the
  # age secret holds only the bare key so Recyclarr can read it too. A oneshot
  # ordered before each service writes the env file; systemd reads
  # EnvironmentFile before ExecStartPre, so preStart is too late.
  arrApiKeyUnits = name: {
    ${name}.serviceConfig = {
      EnvironmentFile = "/run/${name}/env";
      UMask = lib.mkForce "0002";
    };

    "${name}-env" = {
      before = [ "${name}.service" ];
      requiredBy = [ "${name}.service" ];

      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = name;
        RuntimeDirectoryPreserve = true;
      };

      script = ''
        umask 077
        printf '${lib.toUpper name}__AUTH__APIKEY=%s\n' "$(cat ${
          config.age.secrets."${name}-api-key".path
        })" > /run/${name}/env
      '';
    };
  };

  # Nyaa definition for season searches of old batches: most never say which
  # season they are and sit below the first page of 75 results, so drop any
  # season keyword and read three pages. The definition's own Sonarr
  # compatibility option adds the missing S01 to titles; keep it off
  # "Title - Subtitle", which is usually a different show.
  nyaaBatches =
    pkgs.runCommand "nyaasi-batches.yml"
      {
        src = pkgs.fetchurl {
          url = "https://raw.githubusercontent.com/Prowlarr/Indexers/03c8a668f7a76e281b82156318f411568d913183/definitions/v11/nyaasi.yml";
          hash = "sha256-Z4PFAldGwezCBD7FcCr90C8TO1nWBmXadrOWFwQ/1Uk=";
        };
      }
      ''
        cp $src $out
        substituteInPlace $out \
          --replace-fail 'id: nyaasi' 'id: nyaasi-batches' \
          --replace-fail 'name: Nyaa.si' 'name: Nyaa.si (batches)' \
          --replace-fail '(S(?:0|eason *)?1)\\b' '(S(?:eason *)?\\d+)$' \
          --replace-fail '"^(\\[.+?].+?)\\s*(?<![\\]\\)])((?:\\[|\\(| - ).+)"' '"^(?!.* - )(\\[.+?].+?)\\s*(?<![\\]\\)])((?:\\[|\\().+)"' \
          --replace-fail '{{ if .Keywords }}{{ re_replace .Keywords \"\\b0(\\d{1})\\b\" \"$1\" }}{{ else }}{{ end }}' '{{ .Keywords }}' \
          --replace-fail '        p: "{{ if .Keywords }}{{ else }}2{{ end }}"' \
            $'        p: 2\n    - path: /\n      inputs:\n        q: "{{ .Keywords }}"\n        p: 3'
      '';

  requestReasons = pkgs.writers.writePython3Bin "request-reasons" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./media/request-reasons.py);
in
{
  # The arrs run without their own login, so they bind to loopback and are
  # reached only through Caddy's VPN-only hostnames.
  users = {
    groups.${group} = { };
    users.oliver.extraGroups = [ group ];
  };

  age.secrets = {
    sonarr-api-key.file = ../../secrets/sonarr-api-key.age;
    radarr-api-key.file = ../../secrets/radarr-api-key.age;
    prowlarr-api-key.file = ../../secrets/prowlarr-api-key.age;
  };

  # NVENC transcoding on the GTX 1060. Pascal support ended with the 580
  # branch; newer drivers refuse to load on it.
  hardware = {
    graphics.enable = true;

    nvidia = {
      package = config.boot.kernelPackages.nvidiaPackages.legacy_580;
      open = false;
      nvidiaSettings = false;
    };
  };

  # Jellyfin and Seerr are public through the proxy; the admin UIs are only
  # reachable over the tailnet.
  services = {
    xserver.videoDrivers = [ "nvidia" ];

    jellyfin = {
      inherit group;
      enable = true;
      openFirewall = true;
    };

    sonarr = {
      inherit group;
      enable = true;
      settings = {
        auth.method = "External";
        server.bindAddress = "127.0.0.1";
      };
    };

    radarr = {
      inherit group;
      enable = true;
      settings = {
        auth.method = "External";
        server.bindAddress = "127.0.0.1";
      };
    };

    prowlarr = {
      enable = true;
      settings = {
        auth.method = "External";
        server.bindAddress = "127.0.0.1";
      };
    };

    seerr = {
      enable = true;

      # Seerr before 3.5 skips override rules for anyone with Manage
      # Requests, so the anime movie rule never applied to admin requests.
      # Pin 3.5.2 until nixpkgs catches up.
      package = pkgs.seerr.overrideAttrs (
        finalAttrs: old: {
          version = "3.5.2";
          src = pkgs.fetchFromGitHub {
            owner = "seerr-team";
            repo = "seerr";
            tag = "v${finalAttrs.version}";
            hash = "sha256-kwbGwWiB0F4GbI+/Q4NKW9hrbIn8yaS5FmA8eImIFVA=";
          };
          pnpmDeps = old.pnpmDeps.overrideAttrs {
            inherit (finalAttrs) src;
            outputHash = "sha256-NiptqZ+r8JsH47sapaKPo3D3DojCn6j0g/OXkhmjNuU=";
          };

          # Seerr reads only the first page (10 rows) of the arrs' queues, and
          # a season pack is a row per episode, so one pack hides every other
          # download's progress (seerr-team/seerr#3360).
          postPatch = (old.postPatch or "") + ''
            substituteInPlace server/api/servarr/base.ts \
              --replace-fail "includeEpisode: true," "includeEpisode: true, pageSize: 1000,"
          '';
        }
      );
    };

    recyclarr = {
      enable = true;

      # TRaSH profiles; each trash_id also syncs the guide's default custom
      # format groups for it. "[Anime] Remux-1080p" is the default for anime
      # series; "WEB-1080p" is for regular TV, whose releases score far below
      # the anime profile's 100-point minimum.
      #
      # Quality sizes are per instance, not per profile, and both instances
      # mix anime with live action. TRaSH's anime sizes (5 MB/min floor) are
      # used for both: the series/movie floors reject ordinary anime encodes
      # (a 3 GB 1080p film is ~25 MB/min against Radarr's 50.8), and the
      # profiles' LQ formats already filter undersized live-action releases.
      configuration = {
        sonarr.tv = {
          base_url = "http://localhost:8989";
          api_key._secret = config.age.secrets.sonarr-api-key.path;
          quality_definition.type = "anime";
          delete_old_custom_formats = true;
          quality_profiles = [
            {
              trash_id = "20e0fc959f1f1704bed501f23bdae76f";
              reset_unmatched_scores.enabled = true;
            }
            {
              trash_id = "72dae194fc92bf828f32cde7744e51a1";
              name = "WEB-1080p";
              reset_unmatched_scores.enabled = true;
            }
            # For shows whose episodes only survive as Blu-ray or x265
            # encodes (The Office); set per series in Sonarr. WEB stays on top.
            {
              trash_id = "72dae194fc92bf828f32cde7744e51a1";
              name = "WEB-1080p or Bluray x265";
              reset_unmatched_scores.enabled = true;
              qualities = [
                {
                  name = "WEB 1080p";
                  qualities = [
                    "WEBRip-1080p"
                    "WEBDL-1080p"
                  ];
                }
                { name = "Bluray-1080p"; }
              ];
            }
          ];
          custom_formats = [
            {
              trash_ids = [ "47435ece6b99a0b477caf360e79ba0bb" ]; # x265 (HD)
              assign_scores_to = [
                {
                  name = "WEB-1080p or Bluray x265";
                  score = 0;
                }
              ];
            }
          ];
        };

        # TRaSH's "UHD Bluray + WEB" profile for movies (encodes, not
        # remuxes), with 1080p Bluray/WEB added below the guide's 2160p
        # qualities so films that never got a 4K release still download and
        # upgrade once one appears. The disabled remuxes keep their rank so
        # existing remux files are never "upgraded" to an encode. Anime films go to "[Anime] Remux-1080p"
        # through a Seerr override rule on TMDB's anime keyword. The raw/LQ
        # anime groups are rejected on the UHD profile too, for anime added
        # without that rule.
        radarr.movies = {
          base_url = "http://localhost:7878";
          api_key._secret = config.age.secrets.radarr-api-key.path;
          quality_definition.type = "anime";
          delete_old_custom_formats = true;
          quality_profiles = [
            {
              trash_id = "64fb5f9858489bdac2af690e27c8f42f";
              reset_unmatched_scores.enabled = true;
              qualities = [
                {
                  name = "Remux-2160p";
                  enabled = false;
                }
                { name = "Bluray-2160p"; }
                {
                  name = "WEB 2160p";
                  qualities = [
                    "WEBRip-2160p"
                    "WEBDL-2160p"
                  ];
                }
                {
                  name = "Remux-1080p";
                  enabled = false;
                }
                { name = "Bluray-1080p"; }
                {
                  name = "WEB 1080p";
                  qualities = [
                    "WEBRip-1080p"
                    "WEBDL-1080p"
                  ];
                }
              ];
            }
            {
              trash_id = "722b624f9af1e492284c4bc842153a38";
              reset_unmatched_scores.enabled = true;
            }
          ];
          custom_formats = [
            {
              trash_ids = [
                "06b6542a47037d1e33b15aa3677c2365" # Anime Raws
                "b0fdc5897f68c9a68c70c25169f77447" # Anime LQ Groups
              ];
              assign_scores_to = [
                {
                  trash_id = "64fb5f9858489bdac2af690e27c8f42f";
                  score = -10000;
                }
              ];
            }
          ];
        };
      };
    };
  };

  systemd = {
    # Shared group + setgid dirs + UMask 0002 lets every service read and
    # rename each other's files, which hardlink imports depend on.
    tmpfiles.rules = map (d: "d ${mediaDir}/${d} 2775 root ${group} -") [
      "torrents"
      "library"
      "library/anime"
      "library/tv"
      "library/movies"
    ];

    services = lib.mkMerge [
      {
        jellyfin.serviceConfig.UMask = lib.mkForce "0002";
        prowlarr.preStart = ''
          install -Dm644 ${nyaaBatches} "$STATE_DIRECTORY/Definitions/Custom/nyaasi-batches.yml"
        '';

        # Turns the arrs' debug logs into why each search downloaded nothing (see
        # the script); jellyfin-client.nix serves the result to the requests page.
        # Runs as caddy, which has to read it.
        request-reasons = {
          description = "Collect why Sonarr and Radarr turned releases down";
          after = [
            "sonarr.service"
            "radarr.service"
          ];
          environment = {
            ARRS = builtins.toJSON {
              sonarr = "http://localhost:8989";
              radarr = "http://localhost:7878";
            };
            OUTPUT = "/var/lib/request-reasons/request-reasons.json";
          };
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${requestReasons}/bin/request-reasons";
            User = "caddy";
            StateDirectory = "request-reasons";
            LoadCredential = [
              "sonarr-api-key:${config.age.secrets.sonarr-api-key.path}"
              "radarr-api-key:${config.age.secrets.radarr-api-key.path}"
            ];
          };
        };
      }
      (arrApiKeyUnits "sonarr")
      (arrApiKeyUnits "radarr")
      (arrApiKeyUnits "prowlarr")
    ];

    timers.request-reasons = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3m";
        OnUnitInactiveSec = "5m";
      };
    };
  };
}
