{ ... }:

{
  services.home-assistant = {
    enable = true;
    extraComponents = [
      "aranet"
      "default_config"
      "met"
    ];

    # Nix owns configuration.yaml; automations, scenes, and scripts stay in
    # their UI-managed include files. Caddy proxies it at
    # https://ha.ochazuke.org over the tailnet; HA keeps its http settings
    # (the trusted proxy) in .storage/http, not here.
    config = {
      default_config = { };
      frontend.themes = "!include_dir_merge_named themes";
      automation = "!include automations.yaml";
      script = "!include scripts.yaml";
      scene = "!include scenes.yaml";
    };
  };
}
