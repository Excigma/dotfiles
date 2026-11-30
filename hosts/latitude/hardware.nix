{
  config,
  lib,
  pkgs,
  ...
}:
{
  hardware = {
    enableRedistributableFirmware = lib.mkDefault true;
    cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;

    # HDA boot patch (hdajackretask-style) for the Latitude 7440's ALC289.
    # The bottom speaker pair is pin 0x17; the top pair is wired to pin 0x21,
    # which the BIOS describes as the headphone jack. The patch points 0x21 at
    # the speaker DAC (0x02) and un-mutes it, so both pairs share one path and
    # volume. PipeWire drives the hardware mixer, which keeps 0x21 un-muted.
    firmware = [
      (pkgs.writeTextDir "/lib/firmware/hda-jack-retask.fw" (
        builtins.readFile ../../etc/firmware/hda-jack-retask.fw
      ))
    ];

    sensor.iio.enable = true;
    logitech.wireless = {
      enableGraphical = true;
      enable = true;
    };

    graphics = {
      enable = true;
      extraPackages = with pkgs; [
        intel-ocl
        intel-compute-runtime
        intel-media-driver # opengl, vulkan, vaapi
        vpl-gpu-rt
      ];
    };
  };

  nixpkgs.hostPlatform = "x86_64-linux";

  boot = {
    loader = {
      timeout = 0;
      systemd-boot.enable = true;
      efi.canTouchEfiVariables = true;
    };

    initrd.systemd.enable = true;
    initrd.availableKernelModules = [
      "xhci_pci"
      "thunderbolt"
      "nvme"
      "usbhid"
      "usb_storage"
      "sd_mod"
      "hid-sensor-hub"
    ];
    initrd.kernelModules = [
      "xe"
      "lz4"
    ];
    kernelPackages = pkgs.linuxPackages_latest;
    kernelModules = [
      "kvm-intel"
      "snd-aloop"
    ];
    kernelParams = [
      "zswap.enabled=0"
    ];
    extraModprobeConfig = ''
      # The Latitude 7440 (ALC289, codec SSID 1028:0c0c) has four internal
      # speakers. The bottom pair is pin 0x17; the top pair hangs off pin 0x21,
      # which the BIOS describes as the headphone jack. Load the HDA patch
      # firmware shipped below (hdajackretask-style) so the top pair is
      # retasked to an internal speaker and shares the speaker DAC/volume.
      options snd-hda-intel patch=hda-jack-retask.fw
    '';
  };

  fileSystems = {
    "/" = {
      device = "/dev/disk/by-uuid/d1ed8f8e-7a95-4cc3-a36e-186e62b6d109";
      fsType = "ext4";
      options = [ "noatime" ];
    };
    "/boot" = {
      device = "/dev/disk/by-uuid/126C-B207";
      fsType = "vfat";
      options = [
        "fmask=0077"
        "dmask=0077"
      ];
    };
    "/media" = {
      device = "/dev/disk/by-uuid/3af7cc7f-1ac0-4d87-bcbc-0f4c459bafdb";
      fsType = "btrfs";
      options = [ "noatime" ];
    };
  };

  swapDevices = [ ];

  services = {
    thermald.enable = true;
    fstrim.enable = true;
    logind.settings.Login = {
      HandleLidSwitch = "suspend";
      HandleLidSwitchDocked = "ignore";
      HandleLidSwitchExternalPower = "suspend";
      HandlePowerKey = "suspend";
      HandlePowerKeyLongPress = "suspend";
    };
  };

  # Hardware utilities
  environment.systemPackages = with pkgs; [
    intel-gpu-tools
    intel-undervolt
    libsmbios
    logitech-udev-rules
    pciutils
    qmassa
    smartmontools
    solaar
    usbutils
  ];
}
