# Guest tools for a virtual machine run with jason.vms: clipboard, screen size and clean shutdown.
# Add this file to `imports`, then run nixos-rebuild. Changes made in it are lost when jason.vms writes it again.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cosmic = config.services.desktopManager.cosmic.enable or false;
  hyprland = config.programs.hyprland.enable;

  # Copies the clipboard between the SPICE agent's X11 and the desktop's Wayland, and has the desktop follow the
  # viewer's size, where the desktop doesn't do so itself. Exits at once on one that needs neither (GNOME).
  session = pkgs.stdenvNoCC.mkDerivation {
    name = "jason-vms-session";
    src = pkgs.writeText "session.py" ''
      #!/usr/bin/python3
      """jason.vms session helper: a clipboard and a screen size that follow the host, where the desktop doesn't see to it.

      guest.py installs this in the guest; it runs in the desktop session, next to spice-vdagent.

      Clipboard: spice-vdagent speaks X11. Most Wayland desktops only let a focused X11 window at the
      Wayland clipboard, and an agent never has one: on Hyprland neither direction arrives, on KDE and
      COSMIC nothing copied in the guest does. This copies between the two.

      Screen: when the viewer is resized the kernel lists the new size as the screen's preferred mode.
      GNOME, KDE and Cinnamon switch to it; Hyprland, COSMIC and Xfce keep the mode they have. This asks
      for the new one, keeping scale, position and rotation.

      GNOME needs none of this, and X11 desktops only the second.

      Everything waits on events; nothing polls.
      """

      import glob
      import hashlib
      import json
      import os
      import re
      import socket
      import subprocess
      import sys
      import threading
      import time

      os.environ["GDK_BACKEND"] = "x11"      # the agent's side of the clipboard
      import gi  # noqa: E402

      gi.require_version("Gtk", "3.0")
      gi.require_version("Gdk", "3.0")
      from gi.repository import Gdk, GLib, Gtk  # noqa: E402

      DESKTOP = os.environ.get("XDG_CURRENT_DESKTOP", "").split(":")
      LIMIT = 32 * 1024 * 1024
      TEXT = ("text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT")


      def log(*what):
          print(*what, file=sys.stderr, flush=True)


      # ---------------------------------------------------------------- clipboard

      class Clipboard:
          def __init__(self):
              self.x11 = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
              self.last = None            # digest of what both sides hold, so an update isn't echoed back
              self.setting = False
              self.reading = None
              self.seen = False           # whether wl-paste has said anything yet
              self.offer = []
              self.owner = Gtk.Invisible()
              self.owner.realize()
              self.owner.connect("selection-get", self.serve)
              # KDE and COSMIC do this direction themselves. Doing it again would make the guest the clipboard's owner,
              # and send the host its own text back, minus any formatting.
              self.synced = bool({"KDE", "COSMIC"} & set(DESKTOP))
              if not self.synced:
                  self.x11.connect("owner-change", self.from_x11)
              self.watch()

          def new(self, kind, data):
              digest = hashlib.sha256(kind.encode() + b"\0" + data).digest()
              if not data or len(data) > LIMIT or digest == self.last:
                  return False
              self.last = digest
              return True

          # The agent (or any X11 app) took the X11 clipboard: put it on the Wayland one.

          def from_x11(self, _clip, event):
              if not self.setting and event.reason == Gdk.OwnerChange.NEW_OWNER and not self.reading:
                  self.reading = GLib.idle_add(self.read_x11)

          def read_x11(self):
              # The waiting calls, from an idle callback: PyGObject crashes in the callbacks of GTK's asynchronous ones.
              try:
                  ok, atoms = self.x11.wait_for_targets()
                  names = [a.name() for a in atoms] if ok else []
                  text = next((t for t in TEXT if t in names), None)
                  if text:
                      self.to_wayland("text", self.contents(text), "text/plain;charset=utf-8")
                  elif "image/png" in names:
                      self.to_wayland("image", self.contents("image/png"), "image/png")
              finally:
                  self.reading = None
              return False

          def contents(self, target):
              got = self.x11.wait_for_contents(Gdk.Atom.intern(target, False))
              return got.get_data() if got is not None and got.get_length() > 0 else b""

          def to_wayland(self, kind, data, mime):
              if self.new(kind, data):
                  # wl-copy leaves a copy of itself behind to serve the clipboard, and returns.
                  try:
                      subprocess.run(["wl-copy", "--type", mime], input=data, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
                  except (OSError, subprocess.SubprocessError) as e:
                      log("couldn't set the clipboard:", e)

          # Something was copied in the guest: put it on the X11 clipboard, where the agent picks it up.

          def watch(self):
              self.changed = threading.Event()
              threading.Thread(target=self.follow, daemon=True).start()
              # wl-paste runs this echo on every change; what changed is read afterwards.
              self.watcher = subprocess.Popen(["wl-paste", "--watch", "echo"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
              os.set_blocking(self.watcher.stdout.fileno(), False)
              GLib.io_add_watch(self.watcher.stdout.fileno(), GLib.PRIORITY_DEFAULT, GLib.IO_IN | GLib.IO_HUP, self.from_wayland)

          def from_wayland(self, fd, condition):
              if condition & GLib.IO_HUP:
                  if self.watcher.wait() == 1 and not self.seen:
                      # COSMIC, unless it was started with COSMIC_DATA_CONTROL_ENABLED=1: from the next login on it is.
                      log("this desktop doesn't let a program in the background see the clipboard")
                  else:
                      log("wl-paste stopped: leaving it to systemd to start again")
                      Gtk.main_quit()
                  return False
              self.seen = True
              try:
                  os.read(fd, 65536)
              except BlockingIOError:
                  return True
              self.changed.set()
              return True

          def follow(self):
              """Its own thread: on KDE and COSMIC reading the Wayland clipboard can come down to asking this very program
              for it, which has to be free to answer."""
              while True:
                  self.changed.wait()
                  self.changed.clear()
                  types = [t for t in self.paste("--list-types").decode(errors="replace").split("\n") if t]
                  text = next((t for t in TEXT if t in types), None)
                  if text:
                      data = self.paste("--type", text)
                      if self.new("text", data):
                          GLib.idle_add(self.to_x11, "UTF8_STRING", data, self.others(types, dict.fromkeys(TEXT, data), len(data)))
                  elif "image/png" in types:
                      data = self.paste("--type", "image/png")
                      if self.new("image", data):
                          GLib.idle_add(self.to_x11, "image/png", data, self.others(types, {"image/png": data}, len(data)))

          def others(self, types, offer, size):
              """KDE and COSMIC take what's on the X11 clipboard over to the Wayland one, in place of what was copied: offer
              all that the program did, or pasting within the guest would lose the formatting."""
              end = time.monotonic() + 3
              for t in types if self.synced else ():
                  spare = t.startswith("image/") and "image/png" in types
                  if t not in offer and "/" in t and not spare and time.monotonic() < end and not self.changed.is_set():
                      data = self.paste("--type", t, timeout=1)
                      if data and size + len(data) <= LIMIT:
                          offer[t] = data
                          size += len(data)
              return offer

          def paste(self, *args, timeout=5):
              try:
                  return subprocess.run(["wl-paste", "--no-newline", *args], stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout).stdout
              except (OSError, subprocess.TimeoutExpired):
                  return b""

          def to_x11(self, target, data, offer):
              if self.contents(target) == data:
                  return False            # it's there already: it came from there
              self.offer = list(offer.items())
              self.setting = True
              Gtk.selection_clear_targets(self.owner, Gdk.SELECTION_CLIPBOARD)
              for n, (name, _) in enumerate(self.offer):
                  Gtk.selection_add_target(self.owner, Gdk.SELECTION_CLIPBOARD, Gdk.Atom.intern(name, False), n)
              Gtk.selection_owner_set(self.owner, Gdk.SELECTION_CLIPBOARD, Gdk.CURRENT_TIME)
              # Our own owner-change arrives through the loop; ignore it, then listen again.
              GLib.timeout_add(100, self.settled)
              return False

          def serve(self, _widget, selection, n, _time):
              selection.set(selection.get_target(), 8, self.offer[n][1])

          def settled(self):
              self.setting = False
              return False


      # ---------------------------------------------------------------- screen size

      def run(*args):
          res = subprocess.run(args, capture_output=True, text=True, timeout=5)
          return (res.stdout if res.returncode == 0 else res.stdout + res.stderr).strip()


      class Hyprland:
          def sizes(self):
              self.monitors = {m["name"]: m for m in json.loads(run("hyprctl", "monitors", "-j"))}
              return {name: (m["width"], m["height"]) for name, m in self.monitors.items()}

          def resize(self, name, w, h):
              m, mode = self.monitors[name], f"{w}x{h}"
              at = f"{m['x']}x{m['y']}"
              # Hyprland's Lua configuration, then the older keyword.
              res = run("hyprctl", "eval", f"hl.monitor({{ output = {json.dumps(name)}, mode = {json.dumps(mode)}, position = {json.dumps(at)}, "
                                           f"scale = {m['scale']}, transform = {m['transform']} }})")
              if res != "ok":
                  res = run("hyprctl", "keyword", "monitor", f"{name},{mode},{at},{m['scale']},transform,{m['transform']}")
              return res


      class Cosmic:
          """Through wlr-randr: COSMIC's own cosmic-randr only takes sizes from the list COSMIC made when the screen appeared.

          The request must name a refresh rate. Without one COSMIC 1.x crashes, and every open program goes with it; it then
          starts again at the new size, which looks like success. Any rate will do: it takes the nearest the screen has."""

          def sizes(self):
              found, name = {}, None
              self.rates = {}
              for line in run("wlr-randr").split("\n"):
                  if m := re.match(r"(\S+) ", line):
                      name = m[1]
                  elif name and (m := re.match(r"\s+(\d+)x(\d+) px(?:, ([\d.]+) Hz)?.*\bcurrent\b", line)):
                      found[name] = (int(m[1]), int(m[2]))
                      self.rates[name] = float(m[3] or 0) or 60
              return found

          def resize(self, name, w, h):
              return run("wlr-randr", "--output", name, "--custom-mode", f"{w}x{h}@{self.rates[name]:.3f}Hz")


      class X11:
          def sizes(self):
              # From the line of the output itself: a mode the kernel no longer lists isn't marked as current below it.
              found = {}
              for m in re.finditer(r"^(\S+) connected (?:primary )?(\d+)x(\d+)\+\d+\+\d+ (left|right)?", run("xrandr"), re.M):
                  w, h = int(m[2]), int(m[3])
                  found[m[1]] = (h, w) if m[4] else (w, h)
              return found

          def resize(self, name, w, h):
              return run("xrandr", "--output", name, "--preferred")


      class Screen:
          def __init__(self, desktop):
              self.desktop = desktop
              self.timer = None
              # The kernel's own uevents: "the connected screens changed".
              self.sock = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM | socket.SOCK_NONBLOCK, 15)
              self.sock.bind((0, 1))
              GLib.io_add_watch(self.sock.fileno(), GLib.PRIORITY_DEFAULT, GLib.IO_IN, self.on_uevent)
              self.schedule()

          def on_uevent(self, *_):
              try:
                  while True:
                      if b"SUBSYSTEM=drm" in self.sock.recv(16384).split(b"\0"):
                          self.schedule()
              except OSError:
                  pass
              return True

          def schedule(self):
              """Dragging a window edge asks for many sizes; act on the last."""
              if self.timer:
                  GLib.source_remove(self.timer)
              self.timer = GLib.timeout_add(120, self.fit)

          def fit(self):
              self.timer = None
              try:
                  now = self.desktop.sizes()
                  for path in glob.glob("/sys/class/drm/card*-Virtual-*/modes"):
                      with open(path) as f:
                          want = re.fullmatch(r"([1-9]\d*)x([1-9]\d*)", f.readline().strip())
                      name = re.sub(r"^card\d+-", "", path.split("/")[-2])
                      if want and name in now and now[name] != (int(want[1]), int(want[2])):
                          log(f"{name}: {want[0]}", self.desktop.resize(name, int(want[1]), int(want[2])))
              except (OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
                  log("couldn't follow the screen size:", e)
              return False


      def main():
          wayland = bool(os.environ.get("WAYLAND_DISPLAY"))
          if "--x11" in sys.argv and wayland:
              return 0                # started with the desktop's other programs; on Wayland systemd starts it
          if wayland and "GNOME" in DESKTOP:
              return 0
          keep = []
          if os.environ.get("HYPRLAND_INSTANCE_SIGNATURE"):
              keep.append(Screen(Hyprland()))
          elif "COSMIC" in DESKTOP:
              keep.append(Screen(Cosmic()))
          elif not wayland:
              keep.append(Screen(X11()))
          if not Gtk.init_check([])[0]:
              log("no X11 display: the clipboard stays separate")
              if not (wayland and keep):
                  return 0
              GLib.MainLoop().run()
          if wayland:
              keep.append(Clipboard())
          Gtk.main()
          return 1


      if __name__ == "__main__":
          sys.exit(main())
    '';
    dontUnpack = true;
    nativeBuildInputs = [
      pkgs.wrapGAppsHook3
      pkgs.gobject-introspection
    ];
    buildInputs = [
      pkgs.gtk3
      (pkgs.python3.withPackages (p: [ p.pygobject3 ]))
    ];
    installPhase = "install -D $src $out/bin/jason-vms-session";
    preFixup = ''
      gappsWrapperArgs+=(--prefix PATH : ${
        lib.makeBinPath (
          [ pkgs.wl-clipboard ]
          ++ lib.optional cosmic pkgs.wlr-randr
          ++ lib.optional hyprland config.programs.hyprland.package
          ++ lib.optional config.services.xserver.enable (pkgs.xrandr or pkgs.xorg.xrandr)
        )
      })
    '';
    meta.mainProgram = "jason-vms-session";
  };
in
{
  services.qemuGuest.enable = lib.mkDefault true;
  services.spice-vdagentd.enable = lib.mkDefault true;

  systemd.user.services.jason-vms-session = {
    description = "Clipboard and screen size for this virtual machine (jason.vms)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [
      "graphical-session.target"
      "spice-vdagent.service"
    ];
    unitConfig = {
      ConditionEnvironment = "WAYLAND_DISPLAY";
      StartLimitIntervalSec = 0;
    };
    serviceConfig = {
      ExecStart = lib.getExe session;
      Restart = "on-failure";
      RestartSec = 3;
    };
  };

  # X11 desktops don't all tell systemd that they have started.
  environment.etc."xdg/autostart/jason-vms-session.desktop" =
    lib.mkIf config.services.xserver.enable
      {
        text = ''
          [Desktop Entry]
          Type=Application
          Name=Screen size for this virtual machine (jason.vms)
          Exec=${lib.getExe session} --x11
          NoDisplay=true
        '';
      };

  # COSMIC only shows the clipboard to programs in the background when it's started with this.
  environment.sessionVariables = lib.mkIf cosmic { COSMIC_DATA_CONTROL_ENABLED = "1"; };
}
