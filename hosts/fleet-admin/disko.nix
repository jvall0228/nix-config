# Proxmox VM disk: VirtIO SCSI single controller, one disk (/dev/sda).
# If you pick VirtIO Block instead, the disk is /dev/vda.
{ lib, ... }:
{
  disko.devices = {
    disk.main = {
      device = lib.mkDefault "/dev/sda";
      type = "disk";
      content = {
        type = "gpt";
        partitions = {
          esp = {
            size = "512M";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          root = {
            size = "100%";
            content = {
              type = "filesystem";
              format = "ext4"; # chattr +a on the audit log needs ext4 (or xfs/btrfs)
              mountpoint = "/";
            };
          };
        };
      };
    };
  };
}
