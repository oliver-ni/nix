{ pkgs, ... }:

{
  imports = [
    ../../hardware/ochazuke.nix
    ../../modules/nixos/home-assistant.nix
    ../../modules/nixos/immich.nix
    ../../modules/nixos/photos.nix
    ../../modules/nixos/media.nix
    ../../modules/nixos/jellyfin-client.nix
    ../../modules/nixos/kanidm.nix
    ../../modules/nixos/manga.nix
    ../../modules/nixos/pancakeslicer.nix
    ../../modules/nixos/proxy.nix
    ../../modules/nixos/seedbox.nix
    ../../modules/nixos/tailscale.nix
    ../../modules/nixos/wireguard.nix
    ../../modules/nixos/zfs.nix
  ];

  networking = {
    hostName = "ochazuke";
    hostId = "c9fb946d";
  };

  boot.loader = {
    systemd-boot.enable = true;
    efi.canTouchEfiVariables = true;
  };

  boot.zfs.extraPools = [ "tank" ];

  # /var holds the services' hand-set state (the arrs' databases, Seerr,
  # Jellyfin, Komga, Kanidm) on the single NVMe, and their own backups sit
  # beside it. Snapshot it daily and replicate the snapshots to the RAIDZ1
  # HDD pool, so a dead NVMe or a bad change can be rolled back. Still the
  # same box: it is not an off-site copy.
  services.sanoid = {
    enable = true;
    datasets."nixos/var" = {
      autosnap = true;
      autoprune = true;
      hourly = 0;
      daily = 14;
      monthly = 0;
      yearly = 0;
    };
    datasets."tank/var-backup" = {
      autosnap = false;
      autoprune = true;
      hourly = 0;
      daily = 30;
      monthly = 0;
      yearly = 0;
    };
  };

  services.syncoid = {
    enable = true;
    commands."nixos/var" = {
      target = "tank/var-backup";
      extraArgs = [ "--no-sync-snap" ];
      recvOptions = "o mountpoint=none";
    };
  };

  # Long-haul transfers (the Amsterdam seedbox, remote Jellyfin streams) fold
  # under cubic on any packet loss; BBR keeps the window open.
  boot.kernelModules = [ "tcp_bbr" ];
  boot.kernel.sysctl."net.ipv4.tcp_congestion_control" = "bbr";

  users.users.oliver = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHXDswYZKz5teffU3I4kxl1Rr4Z+9hdywNsBypb//Icv"
    ];
  };

  # Tailscale SSH answers port 22 for tailnet peers; who may log in as whom is
  # the tailnet policy's `ssh` section (ochazuke carries tag:server). LAN SSH
  # still reaches sshd and the keys above.
  services.tailscale.extraSetFlags = [ "--ssh" ];

  security.sudo.wheelNeedsPassword = false;
  home-manager.users.oliver = import ../../home/${"oliver@ochazuke"}.nix;

  system.stateVersion = "26.05";
}
