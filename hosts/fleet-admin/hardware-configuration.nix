# Placeholder until the first install. nixos-anywhere can overwrite it with the
# real one (see docs/fleet-admin.md):
#   --generate-hardware-config nixos-generate-config ./hosts/fleet-admin/hardware-configuration.nix
{ modulesPath, lib, ... }:
{
  imports = [ (modulesPath + "/profiles/qemu-guest.nix") ];

  boot.initrd.availableKernelModules = [ "ahci" "xhci_pci" "virtio_pci" "virtio_scsi" "sd_mod" "sr_mod" ];

  networking.useDHCP = lib.mkDefault true;
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
