{ ... }:

{
  imports = [
    ../../hardware/wasabi.nix
    ../../modules/nixos/tailscale.nix
    ../../modules/nixos/zfs.nix
  ];

  networking = {
    hostName = "wasabi";
    hostId = "8425e349";
  };

  # nouveau faults on this GTX 750 Ti (PRIVRING MMIO) and blanks every output;
  # without it the console stays on the firmware framebuffer.
  boot.blacklistedKernelModules = [ "nouveau" ];

  home-manager.users.oliver = import ../../home/${"oliver@wasabi"}.nix;

  system.stateVersion = "26.11";
}
