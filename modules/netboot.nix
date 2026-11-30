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

  # The store squashfs: the system's closure minus its own kernel and initrd, which boot it from
  # outside and would otherwise ride along inside as ~45 MB of already-compressed data that every
  # download, kexec load and kexec checksum goes through. 128 KiB blocks instead of
  # make-squashfs's 1 MiB: the first read of any file decompresses the whole block it sits in,
  # and boot reads thousands of small files.
  system.build.squashfsStore = lib.mkForce (
    pkgs.runCommand "squashfs.img"
      {
        nativeBuildInputs = [ pkgs.squashfsTools ];
        __structuredAttrs = true;
        unsafeDiscardReferences.out = true;
      }
      ''
        closure=${pkgs.closureInfo { rootPaths = [ config.system.build.toplevel ]; }}
        grep -vx -e ${config.system.build.kernel} -e ${config.system.build.initialRamdisk} \
          $closure/store-paths >paths
        SOURCE_DATE_EPOCH=0 mksquashfs $(cat paths) $out -no-hardlinks -keep-as-directory -all-root \
          -b 131072 -comp zstd -Xcompression-level 19 -processors $NIX_BUILD_CORES -root-mode 0755
      ''
  );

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
