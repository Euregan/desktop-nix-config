# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ config, pkgs, lib, ... }:

let
  home-manager = builtins.fetchTarball https://github.com/nix-community/home-manager/archive/release-25.11.tar.gz;
  pkginstall = pkgs.callPackage ./pkgs/pkginstall.nix { };
  hey-cli = pkgs.callPackage ./pkgs/hey-cli.nix { };

  # Discord 1.0.171 dropped the legacy module updater, so nixpkgs' staged modules
  # are never found ("Cannot find module 'discord_desktop_core'"). Point Discord
  # at the modules in the store instead. Remove once nixpkgs#596428 is merged and
  # in the channel: https://github.com/NixOS/nixpkgs/issues/587050
  discord =
    let unstable = import (fetchTarball "channel:nixos-unstable") { config = config.nixpkgs.config; };
    in unstable.discord.override {
      unwrappedDiscord = unstable.discord.unwrappedDiscord.overrideAttrs (old: {
        nativeBuildInputs = old.nativeBuildInputs ++ [ unstable.jq ];
        postInstall = (old.postInstall or "") + ''
          for app in $out/opt/*/; do
            jq --arg root "''${app}modules" '. + { disableUpdater: true, localModulesRoot: $root }' \
              "$app/resources/build_info.json" > build_info.json
            install -m444 build_info.json "$app/resources/build_info.json"
          done
        '';
      });
    };

  # Wraps the real firefox binary in a resource-limited cgroup so a runaway
  # tab/leak gets OOM-killed within its own cgroup instead of pressuring the
  # rest of the session. Wrapping the binary (not just the .desktop Exec)
  # covers every launch path — dash, xdg-open, terminal, keyboard shortcuts —
  # since they all resolve plain `firefox` off PATH.
  #
  # Runs as a transient *service*, not `--scope`: systemd refuses to nest a
  # scope under another scope, and GNOME's own app launcher (dash/Activities)
  # already wraps every app it starts in its own app-gnome-<name>-<pid>.scope
  # before this wrapper ever runs — a --scope-based wrapper silently landed
  # Firefox back in GNOME's unconstrained scope instead of a new one.
  # --pipe --wait keeps this process blocking with forwarded stdio so GNOME
  # still sees a normal foreground launch.
  #
  # Swap (zram) is allowed but capped: with MemorySwapMax=0, hitting MemoryMax
  # didn't OOM-kill anything — the kernel kept evicting Firefox's own code
  # pages (only reclaimable memory left) and re-reading them, freezing the
  # whole browser until something freed memory. Letting cold tab memory go to
  # zram keeps the hot working set resident instead.
  #
  # `override` is re-implemented (recursing through wrapMemLimited) because
  # the programs.firefox module unconditionally calls `cfg.package.override`
  # to inject its prefs/policies files, which a plain symlinkJoin result
  # doesn't support.
  wrapMemLimited = pkg: pkgs.symlinkJoin {
    name = "firefox-memlimited-${pkg.version}";
    paths = [ pkg ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm $out/bin/firefox
      makeWrapper ${pkgs.systemd}/bin/systemd-run $out/bin/firefox \
        --add-flags "--user --pipe --wait -p MemoryMax=16G -p MemorySwapMax=8G --collect --" \
        --add-flags "${pkg}/bin/firefox"
    '';
  } // {
    inherit (pkg) version;
    override = newArgs: wrapMemLimited (pkg.override newArgs);
  };
  firefox-memlimited = wrapMemLimited pkgs.firefox;

  # VS Code with the bundled Copilot Chat extension deleted. Its Claude Code
  # session browser reads the first and last 64 KB of every Claude transcript
  # for the open workspace (~950 for allgravy) several times at startup and
  # holds it all, OOM-crashing the extension host in ~15 s and crash-looping
  # (with multi-GB core dumps) — 2026-12-15/16. `chat.disableAIFeatures` in
  # settings.json also keeps VS Code from offering to reinstall it.
  vscode-nocopilot = pkgs.vscode.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      rm -rf $out/lib/vscode/resources/app/extensions/copilot
    '';
  });

  # OpenCode, from nixos-unstable (the 26.05 channel only has 1.15.x). Claude
  # runs in it through its Claude Agent provider, i.e. the local `claude` and
  # its login: ~/.claude is the work account, and a project's shell.nix sets
  # CLAUDE_CONFIG_DIR=~/.personal-claude-code for the personal one.
  #
  # Neither that variable nor OpenCode's own OPENCODE_CONFIG/OPENCODE_CONFIG_CONTENT
  # (a shell.nix's way to pick a model, say) reach OpenCode by themselves:
  # `opencode` normally talks to one shared background server, a detached process
  # that keeps the environment of whichever shell started it. So when any of them
  # is set, this wrapper gives the command a private server (--standalone, which
  # inherits this shell's environment). CLAUDE_CONFIG_DIR is also handed to the
  # provider by merging it into OPENCODE_CONFIG_CONTENT, which outranks
  # ~/.config/opencode/opencode.jsonc. That file pins ~/.claude, so the shared
  # server stays on the work account even when a personal shell is the one that
  # starts it.
  #
  # Only some subcommands accept --standalone. Of those that don't, serve and acp
  # run a server of their own (so they just get the environment), and the rest
  # never run a model; they go to the shared server, and may start it, so they
  # run without this shell's settings. A new subcommand that rejects the flag
  # fails with "Unrecognized flag: --standalone" until it is added to the list.
  opencode =
    let
      unwrapped = (import (fetchTarball "channel:nixos-unstable") { config = config.nixpkgs.config; }).opencode;
      wrapper = pkgs.writeShellScript "opencode" ''
        set -eu
        real=${unwrapped}/bin/opencode
        [ -n "''${CLAUDE_CONFIG_DIR-}''${OPENCODE_CONFIG-}''${OPENCODE_CONFIG_CONTENT-}" ] || exec "$real" "$@"
        shared() {
          exec ${pkgs.coreutils}/bin/env -u CLAUDE_CONFIG_DIR -u OPENCODE_CONFIG -u OPENCODE_CONFIG_CONTENT "$real" "$@"
        }
        for arg in "$@"; do
          case $arg in --server|--server=*) shared "$@" ;; esac
        done

        standalone=--standalone
        value=
        for arg in "$@"; do
          if [ -n "$value" ]; then value=; continue; fi
          case $arg in
            --log-level|--completions|--session|-s|--prompt|-p) value=1 ;;
            -*) ;;
            serve|acp) standalone=; break ;;
            mcp|plugin|service|pair|debug|upgrade|update|uninstall) shared "$@" ;;
            *) break ;;
          esac
        done

        if [ -n "''${CLAUDE_CONFIG_DIR-}" ]; then
          content=''${OPENCODE_CONFIG_CONTENT-}
          [ -n "$content" ] || content='{}'
          OPENCODE_CONFIG_CONTENT=$(printf '%s' "$content" | ${pkgs.jq}/bin/jq -c --arg dir "$CLAUDE_CONFIG_DIR" \
            '.providers["claude-agent"].settings.configDir = $dir')
          export OPENCODE_CONFIG_CONTENT
        fi
        exec "$real" $standalone "$@"
      '';
    in pkgs.symlinkJoin {
      name = "opencode-${unwrapped.version}";
      paths = [ unwrapped ];
      postBuild = ''
        rm $out/bin/opencode
        ln -s ${wrapper} $out/bin/opencode
      '';
    };
in
{
  imports =
    [ # Include the results of the hardware scan.
      ./hardware-configuration.nix
      (import "${home-manager}/nixos")
    ];

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.memtest86.enable = true;

  # No disk swap is configured; zram gives memory pressure somewhere to go
  # (e.g. a leaking browser tab) instead of the system going straight into
  # thrashing/freeze.
  zramSwap.enable = true;

  # Cap how much systemd-coredump writes per crash. With the defaults, every
  # VS Code extension-host OOM crash (2026-12-15) made it stream a 12–17 GB
  # core onto the root SSD (DRAM-less Kingston A400) until it hit its 5-minute
  # timeout and was killed with nothing saved: ~120 GB of writes in a morning,
  # stalling the whole desktop. Crashes are still logged and small cores still
  # kept; huge ones are just cut off at 2G.
  systemd.coredump.settings.Coredump = {
    ProcessSizeMax = "2G";
    ExternalSizeMax = "2G";
  };

  # Nix's built-in nix.gc only supports age-based retention
  # (--delete-older-than); there's no count-based equivalent. To keep a
  # fixed number of generations instead, trim generations by count with
  # `nix-env --delete-generations +N` before collecting garbage, still on
  # nix.gc's normal daily schedule.
  boot.loader.systemd-boot.configurationLimit = 5;

  nix.gc = {
    automatic = true;
    dates = "daily";
  };

  systemd.services.nix-gc = {
    description = lib.mkForce "Nix garbage collection (keep last 5 generations)";
    script = lib.mkForce ''
      ${config.nix.package}/bin/nix-env -p /nix/var/nix/profiles/system --delete-generations +5
      ${config.nix.package}/bin/nix-collect-garbage
    '';
    unitConfig.OnSuccess = [ "boot-menu-resync.service" ];
  };

  # GC deletes old generations' store paths but never touches the
  # systemd-boot menu, so entries for GC'd generations would otherwise
  # linger until the next manual rebuild. OnSuccess chains a resync
  # right after GC finishes.
  systemd.services.boot-menu-resync = {
    description = "Resync systemd-boot menu entries after Nix GC";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "/run/current-system/bin/switch-to-configuration boot";
    };
  };

  networking.hostName = "nixos"; # Define your hostname.
  networking.nameservers = [ "8.8.8.8" "2001:4860:4860::8888" ];
  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # Enable networking
  networking.networkmanager.enable = true;

  # Set your time zone.
  time.timeZone = "Europe/Paris";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "fr_FR.UTF-8";
    LC_IDENTIFICATION = "fr_FR.UTF-8";
    LC_MEASUREMENT = "fr_FR.UTF-8";
    LC_MONETARY = "fr_FR.UTF-8";
    LC_NAME = "fr_FR.UTF-8";
    LC_NUMERIC = "fr_FR.UTF-8";
    LC_PAPER = "fr_FR.UTF-8";
    LC_TELEPHONE = "fr_FR.UTF-8";
    LC_TIME = "fr_FR.UTF-8";
  };

  # Enable the X11 windowing system.
  services.xserver.enable = true;

  # Enable the GNOME Desktop Environment.
  services.xserver.displayManager.gdm.enable = true;
  services.xserver.desktopManager.gnome.enable = true;

  # Configure keymap in X11
  services.xserver.xkb = {
    layout = "us";
    variant = "intl";
  };

  # Allow nvidia drivers to be used
  hardware.graphics.enable = true;
  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia.open = false;

  # NVIDIA 620.85.02 (nixos-unstable's production driver), pinned via mkDriver
  # because this channel stops at 595.71.05. 595's shader compiler segfaults
  # (libnvidia-gpucomp.so + 0x3a29dd9, in vkCreateComputePipelines) on a
  # compute shader in No Rest for the Wicked's Dec 2026 build, crashing the
  # game to desktop within minutes under both DXVK and vkd3d-proton
  # (2026-12-19). The game's own minimum is 621.40 on Windows, i.e. the 620
  # branch. Drop this once the channel's stable driver reaches 620.
  hardware.nvidia.package = config.boot.kernelPackages.nvidiaPackages.mkDriver {
    version = "620.85.02";
    sha256_64bit = "sha256-fk2KHmkMo9S5vVZQ0ZRQuGTvlw600Kizp038uEOV5TQ=";
    sha256_aarch64 = "sha256-h30YwEDEoCJG7wpY3zQ9xgajWTrbn8NCvEnm/Tb4vfI=";
    openSha256 = "sha256-pMAfJikevW482raBJdRBfqMwP9tJemA2znTVJRumPCo=";
    settingsSha256 = "sha256-FNI2CPrH4Bwde4lHH4jiR8veuZLkz9mzJqnYfRRkMws=";
    persistencedSha256 = "sha256-VpnStvOPKS7teaUY3enObBuDSaS4F1p71ZyXBV8T8as=";
  };

  # Configure console keymap
  console.keyMap = "us-acentos";

  # Enable CUPS to print documents.
  services.printing.enable = true;

  # Enable sound with pipewire.
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # If you want to use JACK applications, uncomment this
    #jack.enable = true;

    # use the example session manager (no others are packaged yet so this is enabled by default,
    # no need to redefine it in your config for now)
    #media-session.enable = true;
  };

  # Enable touchpad support (enabled default in most desktopManager).
  # services.xserver.libinput.enable = true;

  fonts.packages = with pkgs; [
    fira-code
  ];
  fonts.fontconfig.defaultFonts = {
    monospace = [ "Fira Code" ];
  };

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users.valentin = {
    isNormalUser = true;
    description = "Valentin";
    extraGroups = [ "networkmanager" "wheel" ];
    packages = with pkgs; [
      mongodb-compass
      mongodb-cli
      steamtinkerlaunch
      protontricks
      openvpn
      nmap
      godot-mono
      chromium
      dotnet-sdk_8
      vlc
      (import (fetchTarball "channel:nixos-unstable") { config = config.nixpkgs.config; }).protonplus
      # From master until nixos-unstable has 2.1.354+, the first release that knows Opus 5.6.
      (import (fetchTarball "https://github.com/NixOS/nixpkgs/archive/master.tar.gz") { config = config.nixpkgs.config; }).claude-code
      opencode
      vscode-nocopilot.fhs
      discord
      (import (fetchTarball "channel:nixos-unstable") { config = config.nixpkgs.config; }).signal-desktop
      pkginstall
      pnpm
    ];
  };

  home-manager.users.valentin = {
    home.stateVersion = "25.11";
  };

  # Install firefox.
  programs.firefox.enable = true;
  programs.firefox.package = firefox-memlimited;

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    nodejs
    terminator
    filezilla
    jellyfin
    jellyfin-web
    jellyfin-ffmpeg
    hey-cli

    pciutils      # lspci
    nethogs       # NetHogs
    iw            # iwconfig/iw
    iotop         # iotop
    libgtop       # GTop
    gnomeExtensions.astra-monitor
  ];

  environment.sessionVariables = {
    GI_TYPELIB_PATH = "${pkgs.libgtop}/lib/girepository-1.0";
    # Firefox's native-Wayland/PipeWire screen share has a DMA-BUF damage-tracking
    # bug on GNOME/NVIDIA that leaves black tiles until the mouse moves.
    MOZ_DISABLE_DMABUF = "1";
  };

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  services.jellyfin = {
    enable = true;
    openFirewall = true;
  };  

  # Enable the OpenSSH daemon.
  # services.openssh.enable = true;

  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "25.11"; # Did you read the comment?

  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true; # Open ports in the firewall for Steam Remote Play
    dedicatedServer.openFirewall = true; # Open ports in the firewall for Source Dedicated Server
    localNetworkGameTransfers.openFirewall = true; # Open ports in the firewall for Steam Local Network Game Transfers
  };

  # programs.vscode = {
  #   enable = true;
  #   package = pkgs.vscode.fhs;
  #   extensions = with pkgs.vscode-extensions; [
  #     dbaeumer.vscode-eslint
  #     esbenp.prettier-vscode
  #   ];
  # };

  programs.git = {
    enable = true;
    config = {
      user = {
        name = "Valentin Manceaux-Panot";
        email = "valentin@mcxp.io";
      };
      init.defaultBranch = "main";
      alias = {
        lgo = "log --graph --pretty=format:'%Cred%h%Creset -%C(yellow)%d%Creset %s %Cgreen(%cr) %C(bold blue)<%an>%Creset' --abbrev-commit";
      };
    };
  };

  virtualisation.docker.enable = true;
  virtualisation.docker.rootless = {
    enable = true;
    setSocketVariable = true;
  };

  # The rootless docker user unit is `wantedBy default.target`, so it starts
  # for every systemd user session — including GDM's ephemeral
  # "gdm-greeter" account, which has no subuid/subgid range and crash-loops
  # on every boot. Restrict it to the real interactive user.
  systemd.user.services.docker.unitConfig.ConditionUser = lib.mkForce "valentin";

  # docker.service ships with Wants=network-online.target, which pulls in
  # NetworkManager-wait-online.service (multi-second wait for confirmed
  # connectivity) before docker can start. Containers here don't need
  # network reachable that early.
  systemd.services."NetworkManager-wait-online".enable = false;

  # CDI-based GPU passthrough for rootless Docker. `virtualisation.docker.
  # enableNvidia` (legacy nvidia-container-runtime wiring) only patches the
  # rootful docker daemon settings in this NixOS module — CDI is the
  # supported path for rootless. This generates the CDI spec on boot/udev
  # and turns on `features.cdi` for the rootless docker daemon.
  hardware.nvidia-container-toolkit.enable = true;
}
