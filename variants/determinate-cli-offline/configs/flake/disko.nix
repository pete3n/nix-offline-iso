# The disk layout that offline-install creates. It ERASES the declared device.
#
# This ISO cannot rebuild anything at install time, so the layout must be part
# of the configuration that the ISO bakes. Set `device` to your machine's disk
# before you build the ISO.
{
  disko.devices.disk.main = {
    # The name of a virtual machine's disk. Physical machines rarely have it,
    # so an unedited example stops with an error rather than erase a disk.
    device = "/dev/vda";
    type = "disk";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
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
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
