{ pkgs, ... }:

# Plasma for the qemu-vm guest — a preview of the laptops' standard desktop
# on nixos-unstable. Deliberately lean compared to desktop-plasma.nix: no
# KDE Connect, no app pile — the VM is a sandbox, not a daily driver.
{
  services.displayManager.sddm = {
    enable = true;
    wayland.enable = true;
  };
  services.desktopManager.plasma6.enable = true;

  xdg.portal = {
    enable = true;
    xdgOpenUsePortal = true;
    extraPortals = [ pkgs.kdePackages.xdg-desktop-portal-kde ];
  };

  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  hardware.graphics.enable = true;

  # Brave Origin matches the BROWSER/mime defaults in home.nix, and Ghostty
  # is the TERMINAL default. Plasma brings Dolphin, Konsole, and Spectacle.
  environment.systemPackages = with pkgs; [
    ghostty
  ];
}
