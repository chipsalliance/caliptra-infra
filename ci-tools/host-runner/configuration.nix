# Licensed under the Apache-2.0 license

# Nix configuration for a caliptra fpga runner host

{
  pkgs,
  identifier,
  user,
  lib,
  rtool,
  fpga-boss,
  ssh_keys,
  ...
}:
let
  scripts = import ./scripts.nix {
    inherit
      pkgs
      rtool
      fpga-boss
      user
      ;
  };
in
{
  imports = [
    ./hardware-configuration.nix
  ];
  system.stateVersion = "25.05";

  # Keep SD card from running out of room
  nix.gc.automatic = true;
  nix.gc.persistent = true;
  nix.gc.dates = "weekly";
  nix.gc.options = "--delete-older-than 14d";

  boot.loader.grub.enable = false;
  boot.loader.generic-extlinux-compatible.enable = true;
  boot.kernelParams = [
    "console=ttyS1,115200n8"
  ];

  # we need the sg module loaded for usbsdmux, see
  # https://github.com/linux-automation/usbsdmux?tab=readme-ov-file#troubleshooting
  boot.kernelModules = [
    "sg"
  ];

  time.timeZone = "America/Los_Angeles";
  i18n.defaultLocale = "en_US.UTF-8";

  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  # We want to be able to update this system from a remote host.
  # The remote host will ssh in as `user` to mutate the system.
  nix.settings.trusted-users = [ "${user}" ];

  networking.networkmanager.enable = true;
  networking.hostName = "caliptra-hostrunner${identifier}";

  services.openssh.enable = true;
  services.openssh.settings.PasswordAuthentication = false;

  security.sudo.wheelNeedsPassword = false;

  users.mutableUsers = false;
  users.users."${user}" = {
    isNormalUser = true;
    hashedPassword = lib.strings.trim (builtins.readFile ./secrets/${user}-pass);
    extraGroups = [
      "wheel"
      "networkmanager"
      "dialout"
      "tty"
    ];

    # The fpga ci runner services are defined as systemd system services.
    linger = true;

    # Add your SSH public key here to gain SSH access to the host runner.
    # Remove keys you do not trust
    openssh.authorizedKeys.keys = ssh_keys;
  };

  environment.systemPackages = with pkgs; [
    neovim
    curl
    git
    tmux
    libftdi1
    fzf
    ripgrep
    fd
    jq
    unzip
    rtool
    fpga-boss
    picocom
    usbsdmux
    scripts.sync-images
    scripts.download-image
    scripts.usb-setup
    scripts."start-all-fpga-jobs"
    scripts."restart-all-fpga-jobs"
    scripts."stop-all-fpga-jobs"
    scripts."resume-all-fpga-jobs"
  ];

  programs.zsh.enable = true;
  services.udev.extraRules = ''
    # FPGA FTDI Chip
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6011", GROUP="dialout", MODE="0666"

    # sdwire
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="2640", GROUP="dialout", MODE="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="4050", GROUP="dialout", MODE="0666"
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="04e8", ATTRS{idProduct}=="6001", GROUP="dialout", MODE="0666"

    # usbsdmux
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="0424", ATTRS{idProduct}=="4041", GROUP="dialout", MODE="0666"
  '';
  services.udev.packages = [ pkgs.usbsdmux ];

  # Host runner secrets
  environment.etc = {
    # Github Key for fpga boss
    github-key = {
      text = builtins.readFile ./secrets/google/prod;
      mode = "0400";
      user = "${user}";
      target = "secrets/caliptra-gce-ci-github-private-key-pem/latest";
    };
  };

  # Keep logs for 2 weeks, we generally only need to look at them when things break.
  services.journald.extraConfig = "MaxRetentionSec=2weeks";

  # The logrotate config check runs `id -un` at build time. When cross-compiling
  # from a non-NixOS host without a working build sandbox (e.g. a single-user Nix
  # install on a corp workstation) the emulated aarch64 `id` cannot resolve the
  # builder's UID and the build fails. We only use nixpkgs' default logrotate
  # config, so skipping the check is safe.
  services.logrotate.checkConfig = false;

  systemd.timers."sync-images" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Wed *-*-* 05:00:00";
      Persistent = true;
    };
  };

  systemd.services."sync-images" = {
    serviceConfig = {
      Type = "oneshot";
      User = "${user}";
      ExecStart = "${scripts.sync-images}/bin/sync-images";
    };
  };

  systemd.timers."image-cleanup" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Sat *-*-* 05:00:00";
      Persistent = true;
    };
  };

  systemd.services."image-cleanup" = {
    serviceConfig = {
      Type = "oneshot";
      User = "${user}";
      ExecStart = "${scripts.image-cleanup}/bin/image-cleanup";
    };
  };
}
