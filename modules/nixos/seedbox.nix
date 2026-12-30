{ config, pkgs, ... }:

let
  group = "media";
  host = "charon.whatbox.ca";
  user = "oliverni";

  # qBittorrent reports paths under remoteDownloads; the arrs' remote path
  # mapping rewrites them to localDownloads.
  remoteDownloads = "/home/${user}/files";
  localDownloads = "/tank/media/torrents/seedbox";
  qbittorrent = "https://qbittorrent.freedgiraffe.box.ca";

  # Published on the Whatbox slot page.
  knownHosts = pkgs.writeText "seedbox-known-hosts" ''
    ${host} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHamrqU5kddKcyoORK1/W0iKqlawEMHn1Q0zo8fgKWxE
  '';

  # The remote is defined through the environment rather than a config file:
  # rclone rewrites its config file on every run, which a store path cannot be.
  rcloneRemote = {
    RCLONE_CONFIG = "/dev/null";
    RCLONE_CONFIG_SEEDBOX_TYPE = "sftp";
    RCLONE_CONFIG_SEEDBOX_HOST = host;
    RCLONE_CONFIG_SEEDBOX_USER = user;
    RCLONE_CONFIG_SEEDBOX_KEY_FILE = config.age.secrets.seedbox-ssh-key.path;
    RCLONE_CONFIG_SEEDBOX_KNOWN_HOSTS_FILE = "${knownHosts}";
    RCLONE_CONFIG_SEEDBOX_HOST_KEY_ALGORITHMS = "ssh-ed25519";
    # Never run md5sum on the slot: the shared HDD is what qBittorrent is
    # writing to.
    RCLONE_CONFIG_SEEDBOX_DISABLE_HASHCHECK = "true";
  };

  ratioGrab = pkgs.writers.writePython3Bin "seedbox-ratio-grab" {
    libraries = [ pkgs.python3Packages.requests ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./seedbox/ratio-grab.py);

  pull = pkgs.writers.writePython3Bin "seedbox-pull" {
    libraries = [ pkgs.python3Packages.requests ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./seedbox/pull.py);
in
{
  # A Whatbox slot, used for private-tracker torrents that need long seeding.
  # Its qBittorrent is the only download client in Sonarr and Radarr
  # (configured through their UIs) behind the slot's basic-auth proxy at
  # https://qbittorrent.freedgiraffe.box.ca; this module brings finished
  # files home so the usual import path applies, via a remote path mapping
  # of ${remoteDownloads} -> ${localDownloads}.
  age.secrets = {
    seedbox-ssh-key = {
      file = ../../secrets/seedbox-ssh-key.age;
      owner = "seedbox-pull";
      inherit group;
    };

    # `user:password` for the slot's basic-auth proxy in front of qBittorrent.
    seedbox-qbittorrent-auth.file = ../../secrets/seedbox-qbittorrent-auth.age;
  };

  users.users.seedbox-pull = {
    isSystemUser = true;
    inherit group;
  };

  systemd = {
    # rclone sets the modtime of every directory it copies into, which only
    # the owner may do.
    tmpfiles.rules = map (d: "d ${localDownloads}${d} 2775 seedbox-pull ${group} -") [
      ""
      "/sonarr"
      "/radarr"
    ];

    # Copies each finished file of the arr categories home and imports episodes
    # while the rest of their pack is still downloading (see the script); the
    # slot's other folders stay. `--inplace=false` writes in-flight files under
    # a temp name so the arrs never see a half-copied release.
    services.seedbox-pull = {
      description = "Pull completed seedbox downloads home";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [ pkgs.rclone ];
      environment = rcloneRemote // {
        RCLONE_CACHE_DIR = "/var/cache/seedbox-pull";
        QBITTORRENT_URL = qbittorrent;
        SONARR_URL = "http://localhost:8989";
        CATEGORIES = builtins.toJSON [
          "sonarr"
          "radarr"
        ];
        DOWNLOADS = remoteDownloads;
        LOCAL_DOWNLOADS = localDownloads;
        TRANSFERS = "4";
        POLL_SECONDS = "15";
      };
      serviceConfig = {
        ExecStart = "${pull}/bin/seedbox-pull";
        Restart = "always";
        RestartSec = 10;
        User = "seedbox-pull";
        Group = group;
        UMask = "0002";
        CacheDirectory = "seedbox-pull";
        LoadCredential = [
          "qbittorrent-auth:${config.age.secrets.seedbox-qbittorrent-auth.path}"
          "sonarr-api-key:${config.age.secrets.sonarr-api-key.path}"
        ];
        # rclone can sit in a blocked read on SIGTERM; killing it is safe
        # because in-flight files are temp-named.
        TimeoutStopSec = 30;
      };
    };

    # Once a torrent is imported and the ratio grab below removes it from the
    # slot, this drops its download copy at home (library imports are
    # hardlinks, so nothing is lost). Home is listed before the slot, so a file
    # the pull lands in between is never taken for a removed one.
    services.seedbox-prune = {
      description = "Delete home copies of downloads removed from the seedbox";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      restartIfChanged = false;
      path = [ pkgs.rclone ];
      environment = rcloneRemote;
      script = ''
        cd "${localDownloads}"
        export LC_ALL=C
        find sonarr radarr -type f ! -name '*.partial' | sort > "$CACHE_DIRECTORY/home"
        rclone lsf -R --files-only --filter '+ /{sonarr,radarr}/**' --filter '- *' "seedbox:${remoteDownloads}" > "$CACHE_DIRECTORY/slot"
        sort "$CACHE_DIRECTORY/slot" | comm -23 "$CACHE_DIRECTORY/home" - | tr '\n' '\0' | xargs -0r rm -v --
        find sonarr radarr -mindepth 1 -type d -empty -delete
      '';
      serviceConfig = {
        Type = "oneshot";
        User = "seedbox-pull";
        Group = group;
        CacheDirectory = "seedbox-prune";
        TimeoutStopSec = 30;
      };
    };

    timers.seedbox-prune = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitInactiveSec = "10m";
      };
    };

    # Builds ratio on the private trackers by seeding their fresh releases
    # while they still have leechers (how the grab picks and releases
    # torrents is documented in the script); each tracker gets its own
    # qBittorrent category, which the pull never brings home, so the sites'
    # hit-and-run obligations stay apart. The limits below are set against the
    # AvistaZ network's rule (ratio 0.9, or 72 h + 2 h/GB) and the slot's
    # 3.9 TB disk, shared with the sonarr/radarr categories.
    #
    # The same run clears the arrs' torrents off the slot once qBittorrent has
    # stopped them at their share limit, the arr has imported them and every
    # file is at home. The arrs must not do it themselves: with Remove
    # Completed on they import a stopped torrent by moving instead of
    # hardlinking and then delete the download folder, taking the pull's
    # half-copied files with it. So Remove Completed stays off on both.
    services.seedbox-ratio-grab = {
      description = "Grab discounted private-tracker releases on the seedbox for ratio";
      restartIfChanged = false;
      after = [
        "network-online.target"
        "prowlarr.service"
      ];
      wants = [ "network-online.target" ];
      environment = {
        PROWLARR_URL = "http://localhost:9696";
        QBITTORRENT_URL = qbittorrent;
        DOWNLOADS = remoteDownloads;
        LOCAL_DOWNLOADS = localDownloads;
        # qBittorrent category -> Prowlarr indexer id (Prowlarr's indexer table).
        TRACKERS = builtins.toJSON {
          ratio-avistaz = 2;
          ratio-animez = 3;
        };
        # qBittorrent category -> the arr that fills it.
        ARRS = builtins.toJSON {
          sonarr = "http://localhost:8989";
          radarr = "http://localhost:7878";
        };
        SEED_MINUTES = "20160";
        DONE_RATIO = "0.9";
        MIN_OTHER_SEEDERS = "3";
        MAX_AGE_HOURS = "2";
        MAX_SIZE_GB = "100";
        MAX_TOTAL_GB = "2000";
        MAX_DOWNLOAD_FACTOR = "0";
        STALL_HOURS = "1";
        # Slot-wide qBittorrent settings the rest of this module relies on,
        # asserted on every run so a WebUI change cannot silently undo them.
        # Fresh swarms are one slow uploader and a dozen leechers all at the
        # same progress; upload is re-serving pieces to as many of them as
        # possible, so the default 4 upload slots/torrent is the cap. The
        # pull depends on incomplete files carrying `.!qB`; queueing would
        # leave grabbed torrents idle, and AvistaZ counts bonus only for
        # active ones.
        QBITTORRENT_PREFERENCES = builtins.toJSON {
          max_uploads = 200;
          max_uploads_per_torrent = 50;
          incomplete_files_ext = true;
          queueing_enabled = false;
        };
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${ratioGrab}/bin/seedbox-ratio-grab";
        DynamicUser = true;
        StateDirectory = "seedbox-ratio-grab";
        LoadCredential = [
          "qbittorrent-auth:${config.age.secrets.seedbox-qbittorrent-auth.path}"
          "prowlarr-api-key:${config.age.secrets.prowlarr-api-key.path}"
          "sonarr-api-key:${config.age.secrets.sonarr-api-key.path}"
          "radarr-api-key:${config.age.secrets.radarr-api-key.path}"
        ];
      };
    };

    timers.seedbox-ratio-grab = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # The trackers have no IRC announces, so being an early seeder means
        # polling. AvistaZ has blocked API clients for overload before (RSS is
        # what it sanctions for automation), so keep this modest.
        OnBootSec = "5m";
        OnUnitInactiveSec = "10m";
      };
    };
  };
}
