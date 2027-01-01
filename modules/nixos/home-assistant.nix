{
  config,
  lib,
  pkgs,
  ...
}:

let
  domain = "ochazuke.org";
  python3Packages = pkgs.home-assistant.python3Packages;

  sdp-transform = python3Packages.buildPythonPackage rec {
    pname = "sdp-transform";
    version = "1.1.0";
    pyproject = true;

    src = pkgs.fetchPypi {
      pname = "sdp_transform";
      inherit version;
      hash = "sha256-Qi4JdTqFUJbrkVuIZ2CP8Koaw6x548nHWPbs/eFUiq0=";
    };

    build-system = [ python3Packages.poetry-core ];
    pythonImportsCheck = [ "sdp_transform" ];
  };

  pypetkitapi = python3Packages.buildPythonPackage rec {
    pname = "pypetkitapi";
    version = "1.31.3";
    pyproject = true;

    src = pkgs.fetchPypi {
      inherit pname version;
      hash = "sha256-MubBDX11kNZJz9LZYCsDXdHOGY7diCr1awM/FcWbgKw=";
    };

    build-system = [ python3Packages.hatchling ];
    dependencies = with python3Packages; [
      aiofiles
      aiohttp
      m3u8
      pycryptodome
      pydantic
      tenacity
    ];
    pythonRelaxDeps = true;
    pythonImportsCheck = [ "pypetkitapi" ];
  };

  # Eversweet Ultra fountain: status, controls, live camera (Agora, re-served
  # through HA's go2rtc) and recorded clips.
  petkit = pkgs.buildHomeAssistantComponent rec {
    owner = "Jezza34000";
    domain = "petkit";
    version = "1.30.1";

    src = pkgs.fetchFromGitHub {
      inherit owner;
      repo = "homeassistant_petkit";
      tag = version;
      hash = "sha256-QQO1TiU2k8k5vxg9V/l8d3Ld2emvGhFQqpLUrkrE+dQ=";
    };

    dependencies = [
      pypetkitapi
      sdp-transform
    ]
    ++ (with python3Packages; [
      aiofiles
      paho-mqtt
      websockets
    ]);
    ignoreVersionRequirement = [ "websockets" ];

    # The fountain's go2rtc source is a Home Assistant address signed with a
    # key that changes on every start. Unpatched, a source left in go2rtc by
    # an earlier run counts as current and the camera stays blank.
    patches = [ ./home-assistant/petkit.patch ];

    # Its media browser lists the whole media folder, the other cameras'
    # included, as "Petkit", and opens clips only under /media.
    # pet_recordings lists them instead.
    postPatch = "rm custom_components/petkit/media_source.py";
  };

  # go2rtc with a petlibro:// source for the feeder's camera, which speaks a
  # TUTK-family protocol over UDP 32761 on the LAN. The Petlibro integration
  # runs it itself; unpatched it downloads this build as a binary.
  petlibro-go2rtc = pkgs.buildGoModule rec {
    pname = "petlibro-go2rtc";
    version = "0.3.12";

    src = pkgs.fetchFromGitHub {
      owner = "KadenThomp36";
      repo = "Petlibro-Home-Assistant";
      rev = "b2deeb55c73ecf4789f6e5bfa39c36d099af5cfc";
      hash = "sha256-HtsKG67eIoiXT75UmSkcIxhdBT/rg2EjfwbEYuSdFHc=";
    };
    sourceRoot = "${src.name}/addon/go2rtc";
    vendorHash = "sha256-fbDHuLuajAMOQwqyvLdQJYglcygjo4EDqPEjeiSWz2Y=";

    subPackages = [ "." ];
    env.CGO_ENABLED = 0;
    ldflags = [
      "-s"
      "-w"
    ];
    doCheck = false;
    meta.mainProgram = "go2rtc";
  };

  # Granary 2 Vision feeder: status, controls and live camera from the
  # community integration, plus an archive of its recorded clips under Media.
  petlibro = pkgs.buildHomeAssistantComponent rec {
    owner = "jjjonesjr33";
    domain = "petlibro";
    version = "1.4";

    src = pkgs.fetchFromGitHub {
      inherit owner;
      repo = "petlibro";
      tag = "v${version}";
      hash = "sha256-5lN53VaaMdk2/Iu9+myq3jskfEXlj8RAJvHnezdiCaY=";
    };

    patches = [ ./home-assistant/petlibro.patch ];
    postPatch = ''
      cp ${./home-assistant/petlibro-clips.py} custom_components/petlibro/clips.py
      substituteInPlace custom_components/petlibro/go2rtc.py \
        --replace-fail "machine = platform.machine()" "return '${lib.getExe petlibro-go2rtc}'"
    '';
  };

  # Core's Whisker integration has no camera platform. This is core's
  # component, as shipped with the pinned Home Assistant, plus a live camera
  # and a clip archive for the Litter-Robot 5 Pro; as a custom component it
  # shadows the built-in one.
  litterrobot = pkgs.buildHomeAssistantComponent {
    owner = "home-assistant";
    domain = "litterrobot";
    version = "${pkgs.home-assistant.version}-camera";

    src = pkgs.runCommand "litterrobot-camera-src" { } ''
      mkdir -p $out/custom_components
      cp -r ${pkgs.home-assistant.src}/homeassistant/components/litterrobot $out/custom_components/
      chmod -R u+w $out
      cd $out/custom_components/litterrobot
      # The source has only strings.json; entity names, and so entity ids,
      # come from the translations built from it.
      cp -r ${pkgs.home-assistant}/${python3Packages.python.sitePackages}/homeassistant/components/litterrobot/translations .
      test -s translations/en.json
      cp ${./home-assistant/litterrobot-camera.py} camera.py
      cp ${./home-assistant/litterrobot-clips.py} clips.py
      substituteInPlace __init__.py \
        --replace-fail "Platform.BUTTON," "Platform.BUTTON, Platform.CAMERA,"
      ${pkgs.jq}/bin/jq '.version = "${pkgs.home-assistant.version}-camera" | .dependencies = ["ffmpeg", "http"]' manifest.json > m && mv m manifest.json
    '';

    dependencies = [ python3Packages.pylitterbot ];
    ignoreVersionRequirement = [ "pylitterbot" ];
  };

  # The clips the three integrations save, as flat lists under Media.
  pet-recordings = pkgs.buildHomeAssistantComponent {
    owner = "oliver-ni";
    domain = "pet_recordings";
    version = "1.0.0";

    src = pkgs.runCommand "pet-recordings-src" { } ''
      mkdir -p $out/custom_components
      cp -r ${./home-assistant/pet_recordings} $out/custom_components/pet_recordings
    '';
  };
in

{
  services.home-assistant = {
    enable = true;
    extraComponents = [
      "aranet"
      "default_config"
      "ffmpeg"
      "go2rtc"
      "met"
      "stream"
    ];
    customComponents = [
      litterrobot
      pet-recordings
      petkit
      petlibro
      pkgs.home-assistant-custom-components.auth_oidc
    ];

    # Nix owns configuration.yaml; automations, scenes, and scripts stay in
    # their UI-managed include files. Caddy proxies it at
    # https://ha.ochazuke.org over the tailnet; HA keeps its http settings
    # (the trusted proxy) in .storage/http, not here.
    config = {
      default_config = { };
      pet_recordings = { };
      frontend.themes = "!include_dir_merge_named themes";
      automation = "!include automations.yaml";
      script = "!include scripts.yaml";
      scene = "!include scenes.yaml";

      # Kanidm login (the `home-assistant` client in kanidm.nix), next to Home
      # Assistant's own password login. A first login joins the Home Assistant
      # user whose username equals the Kanidm one, or else creates a new user.
      auth_oidc = {
        client_id = "home-assistant";
        discovery_url = "https://accounts.${domain}/oauth2/openid/home-assistant/.well-known/openid-configuration";
        display_name = "ochazuke";
        id_token_signing_alg = "ES256";
        features.automatic_user_linking = true;
        roles.admin = "ochazuke_admins@${domain}";
      };

      # Home Assistant only runs its own go2rtc in its container images.
      go2rtc.url = "http://127.0.0.1:11984";

      # For the Pets page's event list, which shows entity names and cannot
      # override them, and skips changes that leave the state as it was (the
      # same cat drinking twice).
      template = [
        {
          sensor = [
            {
              name = "Litter box";
              unique_id = "litter_box";
              icon = "mdi:toilet";
              state = "{{ state_translated('sensor.litter_robot_5_pro_status_code') }}";
              availability = "{{ has_value('sensor.litter_robot_5_pro_status_code') }}";
            }
            {
              name = "Fountain";
              unique_id = "fountain_drinks";
              icon = "mdi:fountain";
              state = "{% set n = states('sensor.eversweet_ultra_ai_drink_times') | int %}{{ n }} drink{{ 's' if n != 1 }} today";
              availability = "{{ has_value('sensor.eversweet_ultra_ai_drink_times') }}";
            }
          ];
        }
      ];

      # One page built around the cats, with the litter box, fountain and
      # feeder: cameras, status and controls. Its Recordings buttons open
      # pet_recordings' lists.
      lovelace.dashboards.pets-dashboard = {
        mode = "yaml";
        title = "Pets";
        icon = "mdi:cat";
        show_in_sidebar = true;
        filename = "${./home-assistant/pets-dashboard.yaml}";
      };
    };
  };

  # Relays the litter box and fountain cameras: WebRTC to browsers on 18555,
  # RTSP on loopback for snapshots. Ports as in Home Assistant's own go2rtc,
  # with WebRTC also on UDP 18555 so the firewall has one port to open.
  # go2rtc saves streams added over its API to the first config file and
  # rejects the request when it cannot, so that one lives in the state dir.
  systemd.services.go2rtc.serviceConfig.ExecStart = lib.mkForce (
    "${lib.getExe config.services.go2rtc.package} -config /var/lib/go2rtc/streams.yaml"
    + " -config ${(pkgs.formats.yaml { }).generate "go2rtc.yaml" config.services.go2rtc.settings}"
  );

  services.go2rtc = {
    enable = true;
    settings = {
      api.listen = "127.0.0.1:11984";
      rtsp.listen = "127.0.0.1:18554";
      webrtc = {
        listen = ":18555";
        ice_servers = [ ];
      };
    };
  };

  # The UniFi VPN (192.168.2.0/24) reaches Home Assistant through Caddy but
  # arrives on the LAN interface, where go2rtc's WebRTC port is closed, so its
  # browsers never get video from go2rtc. The home LAN itself stays closed.
  networking.firewall = {
    extraCommands = ''
      iptables -I nixos-fw -i enp4s0 -s 192.168.2.0/24 -p tcp --dport 18555 -j nixos-fw-accept
      iptables -I nixos-fw -i enp4s0 -s 192.168.2.0/24 -p udp --dport 18555 -j nixos-fw-accept
    '';
    extraStopCommands = ''
      iptables -D nixos-fw -i enp4s0 -s 192.168.2.0/24 -p tcp --dport 18555 -j nixos-fw-accept 2>/dev/null || true
      iptables -D nixos-fw -i enp4s0 -s 192.168.2.0/24 -p udp --dport 18555 -j nixos-fw-accept 2>/dev/null || true
    '';
  };

  # The three integrations cut and join their recorded clips with ffmpeg.
  systemd.services.home-assistant = {
    path = [ pkgs.ffmpeg-headless ];
    wants = [ "go2rtc.service" ];
    after = [ "go2rtc.service" ];
  };
}
