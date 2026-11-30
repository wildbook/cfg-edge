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

  # 128 KiB blocks instead of make-squashfs's 1 MiB (its own `-b` comes first, so this one wins).
  # The first read of any file decompresses the whole block it sits in, and boot reads thousands
  # of small files.
  netboot.squashfsCompression = "zstd -Xcompression-level 19 -b 131072";

  # The squashfs is already zstd-compressed; compressing the archive around it again only makes the
  # kernel decompress 170 MB at boot for nothing. The kernel only takes an uncompressed archive that
  # starts on a 4-byte boundary, so the compressed initrd in front of it is padded with zeros.
  system.build.netbootRamdisk =
    let
      store = pkgs.makeInitrdNG {
        compressor = "cat";
        contents = [
          {
            source = config.system.build.squashfsStore;
            target = "/nix-store.squashfs";
          }
        ];
      };
    in
    lib.mkForce (
      pkgs.runCommand "initrd" { } ''
        mkdir $out
        cp ${config.system.build.initialRamdisk}/initrd $out/initrd
        chmod u+w $out/initrd
        size=$(stat -c %s $out/initrd)
        head -c $(((4 - size % 4) % 4)) /dev/zero >>$out/initrd
        cat ${store}/initrd >>$out/initrd
      ''
    );
}
