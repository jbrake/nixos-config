{ pkgs, ... }:

# Stock Hyprland for the vm-hyprland guest: no config of our own, so Hyprland
# generates its upstream example hyprland.lua on first login. The riced
# counterpart is vm-hyprland-riced (desktop-hyprland-caelestia.nix).
{
  programs.hyprland.enable = true;

  # Minimal TUI greeter; Hyprland has no display manager of its own.
  services.greetd = {
    enable = true;
    settings.default_session = {
      command = "${pkgs.tuigreet}/bin/tuigreet --time --remember --cmd Hyprland";
      user = "greeter";
    };
  };

  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  hardware.graphics.enable = true;

  environment.systemPackages = with pkgs; [
    ghostty
    # What the generated example config launches: kitty (Super+Q),
    # dolphin (Super+E), and hyprlauncher (Super+R).
    hyprlauncher
    kdePackages.dolphin
    kitty
  ];
}
