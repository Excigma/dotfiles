{ ... }:
{
  imports = [
    ../../profiles/nixos/daily-driver.nix
    ./audio.nix
    ./crossover.nix
    ./hardware.nix
  ];

  networking.hostName = "latitude-nixos";
}
