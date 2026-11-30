{
  pkgs,
  lib,
  ...
}:
let
  inherit (lib) replaceStrings;

  adbconnect = pkgs.writers.writePython3Bin "adbconnect" {
    flakeIgnore = [
      "E265"
      "E501"
    ];
  } (
    replaceStrings
      [ "@adb@" "@avahi-browse@" ]
      [ "${pkgs.android-tools}/bin/adb" "${pkgs.avahi}/bin/avahi-browse" ]
      (builtins.readFile ./adbconnect.py)
  );
in
{
  environment.systemPackages = [
    adbconnect
  ];

  # avahi-browse is used for local mDNS discovery in adbconnect.
  services.avahi.enable = true;

  # adbpair receives the device's _adb-tls-pairing mDNS announcement on 5353.
  networking.firewall.allowedUDPPorts = [ 5353 ];
}
