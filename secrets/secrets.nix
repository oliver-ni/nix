let
  oliver = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHXDswYZKz5teffU3I4kxl1Rr4Z+9hdywNsBypb//Icv";
  ochazuke = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIDC3oviLnV+m939TBIk1PMyDZkBt0pCSixtNnT+B0Pr";
  keys = [
    oliver
    ochazuke
  ];
in
{
  "sonarr-api-key.age".publicKeys = keys;
  "radarr-api-key.age".publicKeys = keys;
  "prowlarr-api-key.age".publicKeys = keys;
  "cloudflare-api-token.age".publicKeys = keys;
  "kanidm-admin-password.age".publicKeys = keys;
  "kanidm-idm-admin-password.age".publicKeys = keys;
  "kanidm-oauth2-jellyfin.age".publicKeys = keys;
  "kanidm-oauth2-slicer.age".publicKeys = keys;
  "slicer-cookie-secret.age".publicKeys = keys;
  "seedbox-ssh-key.age".publicKeys = keys;
  "seedbox-qbittorrent-auth.age".publicKeys = keys;
  "komga-komf-password.age".publicKeys = keys;
  "komga-requests-password.age".publicKeys = keys;
  "wireguard-private-key.age".publicKeys = keys;
}
