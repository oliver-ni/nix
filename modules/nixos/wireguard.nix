{ config, ... }:

# Plain WireGuard for devices that aren't on Tailscale, trusted the same way.
# It reaches ochazuke only, not the rest of the LAN: clients route ochazuke's
# own LAN and Tailscale addresses through the tunnel, so the usual URLs work
# without forwarding or extra DNS. Device setup is in AGENTS.md.
let
  interface = "wg0";
  port = 51820;
in
{
  age.secrets.wireguard-private-key.file = ../../secrets/wireguard-private-key.age;

  networking = {
    wireguard.interfaces.${interface} = {
      ips = [ "10.100.0.1/24" ];
      listenPort = port;
      privateKeyFile = config.age.secrets.wireguard-private-key.path;

      # One per device, each with the next free address.
      peers = [
        {
          name = "laptop";
          publicKey = "TdeyhYlreGl/tWmydG6bLHrPszh/ZEOtvY69F7AaowY=";
          allowedIPs = [ "10.100.0.2/32" ];
        }
      ];
    };

    firewall = {
      allowedUDPPorts = [ port ];
      trustedInterfaces = [ interface ];
    };
  };

  # The tunnel is up as soon as it has its address, which would otherwise count
  # as being online at boot before DHCP finishes.
  systemd.network.networks."40-${interface}".linkConfig.RequiredForOnline = false;
}
