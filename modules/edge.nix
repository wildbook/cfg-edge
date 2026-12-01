# The edge VPS: a RAM-only NixOS that forwards public traffic over WireGuard to the backend.
# Everything a forward touches lives in the config bundle (see lib/bundle.nix), not in the image.
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  cfg = config.edge;

  # Also on the console's PATH, for break-glass debugging.
  tools = with pkgs; [
    coreutils
    cpio
    curl
    findutils
    gawk
    gnugrep
    gnutar
    gzip
    haproxy
    iproute2
    iputils
    jq
    kexec-tools
    minisign
    nftables
    systemd
    util-linux
    wireguard-tools
  ];

  edgeSync = pkgs.writeShellApplication {
    name = "edge-sync";
    runtimeInputs = tools;
    text = ''
      export EDGE_RELEASE_URL=${lib.escapeShellArg cfg.releaseUrl}
      export EDGE_METADATA_URL=${lib.escapeShellArg cfg.metadataUrl}
      export EDGE_MINISIGN_PUBKEY=${cfg.minisignPublicKey}
    ''
    + builtins.readFile ../scripts/edge-sync.sh;
  };

  kernelModules = lib.getOutput "modules" config.boot.kernelPackages.kernel;

  # makeModulesClosure omits modules.order and modules.builtin*, which the initrd builder copies.
  withModuleIndex =
    closure:
    pkgs.runCommand "edge-kernel-modules" { } ''
      cp -r ${closure} $out
      chmod -R u+w $out
      for d in $out/lib/modules/*; do
        cp ${kernelModules}/lib/modules/$(basename $d)/modules.{order,builtin,builtin.modinfo} $d/
      done
    '';
in
{
  imports = [
    "${modulesPath}/profiles/image-based-appliance.nix"
    "${modulesPath}/profiles/perlless.nix"
    "${modulesPath}/profiles/qemu-guest.nix"
  ];

  options.edge = {
    releaseUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/wildbook/cfg-edge/releases/latest/download";
      description = "Where edge-sync fetches manifest.json and its signature.";
    };
    metadataUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://169.254.169.254";
      description = "Instance metadata service; user-data holds the WireGuard private key and, on line 2, the Discord webhook URL.";
    };
    minisignPublicKey = lib.mkOption {
      type = lib.types.path;
      default = ../keys/minisign.pub;
      description = "Key that release manifests must be signed with.";
    };
  };

  config = {
    system.stateVersion = "26.11";
    networking.hostName = "edge";
    time.timeZone = "Europe/Stockholm";

    # Nothing to manage in place: the image is replaced, never changed.
    nix.enable = false;
    system.disableInstallerTools = true;
    services.openssh.enable = false;
    users.mutableUsers = false;
    users.users.root.hashedPassword = "!";
    users.allowNoPasswordLogin = true;
    # Break-glass is the provider's web console.
    services.getty.autologinUser = "root";
    environment.systemPackages = [ edgeSync ] ++ tools;

    # No logs kept.
    services.journald.settings.Journal = {
      Storage = "volatile";
      RuntimeMaxUse = "16M";
    };
    systemd.coredump.enable = false;
    programs.nano.enable = false;
    security.sudo.enable = false;

    # Left out so the edge services have the single vCPU to themselves at boot. The console login
    # is root on tty1 with the kernel's default keymap, without a logind session or user manager.
    console.enable = false;
    systemd.oomd.enable = false;
    fonts.fontconfig.enable = false;
    # edge-sync loads the release's kernel itself; NixOS's own kexec prep would need the kernel in
    # the store, which the image leaves out.
    boot.kexec.enable = false;
    services.nscd.enable = false;
    system.nssModules = lib.mkForce [ ];
    security.pam.services.login = {
      startSession = lib.mkForce false;
      lastlog.enable = lib.mkForce false;
    };
    users.manageLingering = false;

    boot.kernelParams = [
      "console=tty0"
      "loglevel=4"
      # A panic (say, a bad image after a kexec) reboots through iPXE into the latest release.
      "panic=10"
      # Lands in PID 1's environment. systemd handles at most 5 mount table changes a second by
      # default, and the initrd's chain of mounts (store, etc overlay, credentials) hit that three
      # times, each a ~1 s stall.
      "SYSTEMD_DEFAULT_MOUNT_RATE_LIMIT_BURST=100"
      # The NIC stays eth0, so the address handed over at a kexec can go on before udev gets to it.
      "net.ifnames=0"
    ];
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    boot.kernelModules = [ "wireguard" ];
    # The initrd only has to mount the store, so it has no business probing the provider's IDE
    # CD-ROM and USB tablet.
    boot.initrd.includeDefaultModules = false;

    # The image lives in RAM, and a kexec briefly holds a second copy, so keep only the modules a
    # virtio VM doing nftables and WireGuard needs. The full tree would more than double the image.
    system.modulesTree = lib.mkForce [
      (withModuleIndex (pkgs.makeModulesClosure {
        kernel = kernelModules;
        firmware = config.hardware.firmware;
        allowMissing = true;
        rootModules = [
          # Network and forwarding
          "af_packet"
          "wireguard"
          "nf_tables"
          "nf_conntrack"
          "nf_nat"
          "nft_chain_nat"
          "nft_ct"
          "nft_exthdr"
          "nft_masq"
          "nft_nat"
          "nft_rt"
          "sch_fq_codel"
          # Root, store and VM devices
          "overlay"
          "squashfs"
          "loop"
          "virtio_balloon"
          "virtio_blk"
          "virtio_console"
          "virtio_net"
          "virtio_pci"
          "virtio_rng"
          "virtio_scsi"
          # Provider web console keyboard
          "atkbd"
          "i8042"
          "ehci_pci"
          "hid_generic"
          "uhci_hcd"
          "usbhid"
          "xhci_pci"
          # Loaded by systemd at boot
          "autofs4"
          "configfs"
          "dmi_sysfs"
          "efivarfs"
        ]
        ++ config.boot.initrd.availableKernelModules
        ++ config.boot.initrd.kernelModules
        ++ config.boot.kernelModules;
      }))
    ];

    networking.useNetworkd = true;
    networking.useDHCP = lib.mkDefault true;
    networking.firewall.enable = false; # the bundle's nftables ruleset is the firewall
    services.resolved.enable = true;
    systemd.network.wait-online.enable = false;
    # Leaves the address and route edge-sync puts on from the kexec handoff until DHCP has its own.
    systemd.network.networks."99-ethernet-default-dhcp".networkConfig.KeepConfiguration = "static";

    # A kexec appends /edge-handoff (WireGuard key, current bundle, peer endpoints, IPv4 address and
    # default route) to the new initrd. The initrd's /run survives switch-root, so copying it there
    # carries it into the system.
    boot.initrd.systemd.services.edge-handoff = {
      description = "Carry edge state across kexec";
      wantedBy = [ "initrd.target" ];
      before = [ "initrd-switch-root.target" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig.Type = "oneshot";
      script = ''
        if [ -d /edge-handoff ]; then
          mkdir -p /run/edge
          cp -a /edge-handoff /run/edge/handoff
        fi
      '';
    };

    # The edge services don't wait for basic.target: on one vCPU the rest of sysinit (udev
    # coldplug, users, tmpfiles) is most of userspace's boot, and after a kexec the handoff holds
    # everything they need. They only need the kernel side: wireguard loaded, sysctls applied.
    systemd.services = {
      edge-secrets = {
        description = "Edge: WireGuard key from instance metadata";
        wantedBy = [ "multi-user.target" ];
        after = [
          "systemd-modules-load.service"
          "systemd-sysctl.service"
        ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe edgeSync} secrets";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };

      edge-boot = {
        description = "Edge: WireGuard and config bundle";
        wantedBy = [ "multi-user.target" ];
        requires = [ "edge-secrets.service" ];
        after = [ "edge-secrets.service" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe edgeSync} boot";
          Restart = "on-failure";
          RestartSec = 2;
        };
      };

      haproxy-edge = {
        description = "Edge: HAProxy";
        wantedBy = [ "multi-user.target" ];
        requires = [ "edge-boot.service" ];
        after = [ "edge-boot.service" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "notify";
          ExecStart = "${lib.getExe pkgs.haproxy} -Ws -f /run/edge/current/haproxy.cfg -p /run/haproxy/haproxy.pid -S /run/haproxy/master.sock";
          ExecReload = [
            "${lib.getExe pkgs.haproxy} -c -q -f /run/edge/current/haproxy.cfg"
            "${pkgs.coreutils}/bin/kill -USR2 $MAINPID"
          ];
          KillMode = "mixed";
          Restart = "always";
          RestartSec = 1;
          DynamicUser = true;
          RuntimeDirectory = "haproxy";
          AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
          CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
        };
      };

      edge-sync = {
        description = "Edge: apply the latest release";
        after = [
          "edge-boot.service"
          "haproxy-edge.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe edgeSync} poll";
        };
      };

      edge-maintenance = {
        description = "Edge: kexec into a staged image, or the monthly cold boot";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe edgeSync} maintenance";
        };
      };

      edge-watch = {
        description = "Edge: alert on Discord when the backend stops answering";
        wantedBy = [ "multi-user.target" ];
        after = [
          "systemd-modules-load.service"
          "systemd-sysctl.service"
          "edge-boot.service"
        ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          ExecStart = "${lib.getExe edgeSync} watch";
          Restart = "always";
          RestartSec = 5;
        };
      };
    };

    systemd.timers = {
      edge-sync = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "2min";
        };
      };
      edge-maintenance = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "*-*-* 04:00:00";
      };
    };
  };
}
