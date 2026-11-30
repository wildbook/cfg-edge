# Netboot output: kernel + initrd with the whole system as a squashfs, root on tmpfs, no disk.
{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}:
{
  imports = [ "${modulesPath}/installer/netboot/netboot.nix" ];

  # Nix isn't in the image, so there's no store database to register.
  systemd.services.register-nix-paths.enable = false;

  # The squashfs is already zstd-compressed; compressing the archive around it again only makes the
  # kernel decompress 170 MB at boot for nothing.
  system.build.netbootRamdisk = lib.mkForce (
    pkgs.makeInitrdNG {
      compressor = "cat";
      prepend = [ "${config.system.build.initialRamdisk}/initrd" ];
      contents = [
        {
          source = config.system.build.squashfsStore;
          target = "/nix-store.squashfs";
        }
      ];
    }
  );
}
