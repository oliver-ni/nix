{ inputs, pkgs, ... }:

let
  domain = "ochazuke.org";
in
{
  # Immich at https://photos.${domain}: browses the archive in /tank/photos as
  # an external library. Thumbnails, transcodes and anything uploaded from the
  # phone app live in /var/lib/immich.
  services.immich = {
    enable = true;

    # The pinned nixpkgs has 3.4.2, which allows remote code execution through
    # uploaded files. Drop this and the nixpkgs-immich input once nixpkgs is
    # bumped past it.
    package = inputs.nixpkgs-immich.legacyPackages.${pkgs.stdenv.hostPlatform.system}.immich;

    settings = {
      server.externalDomain = "https://photos.${domain}";
      passwordLogin.enabled = false;
      passkey.enabled = false;

      # Kanidm's `immich` client (kanidm.nix). Nobody is registered on sign-in:
      # only accounts that already exist in Immich, matched by mail, get in.
      oauth = {
        enabled = true;
        autoLaunch = true;
        autoRegister = false;
        buttonText = "Sign in";
        issuerUrl = "https://accounts.${domain}/oauth2/openid/immich";
        clientId = "immich";
        scope = "openid profile email";
        signingAlgorithm = "ES256";
      };
    };
  };

  # A scan of an unmounted archive would trash the whole library, and deleting
  # a photo in Immich deletes the original unless the path is read-only.
  systemd.services.immich-server = {
    unitConfig.RequiresMountsFor = [ "/tank/photos" ];
    serviceConfig.ReadOnlyPaths = [ "/tank/photos" ];
  };
}
