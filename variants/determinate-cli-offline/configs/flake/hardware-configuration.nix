# Hardware configuration for the example target.
#
# offline-install uses this file as it is, because disko owns the disk layout
# and this ISO cannot rebuild anything at install time. Replace the kernel
# modules with those your machine needs, which `nixos-generate-config
# --no-filesystems --show-hardware-config` prints. Declare no fileSystems here.
{ lib, modulesPath, ... }:

{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  boot.initrd.availableKernelModules = [
    "ahci"
    "nvme"
    "usb_storage"
    "sd_mod"
    # QEMU/KVM virtual machines.
    "virtio_pci"
    "virtio_blk"
    "virtio_scsi"
  ];

  networking.useDHCP = lib.mkDefault true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
