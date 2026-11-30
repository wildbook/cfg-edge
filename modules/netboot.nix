# Netboot output: kernel + initrd with the whole system as a squashfs, root on tmpfs, no disk.
{ modulesPath, ... }:
{
  imports = [ "${modulesPath}/installer/netboot/netboot.nix" ];

  # Nix isn't in the image, so there's no store database to register.
  systemd.services.register-nix-paths.enable = false;
}
