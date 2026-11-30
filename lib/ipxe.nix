# Boot ISO for the VPS: current iPXE with the Mozilla roots built in, chaining to the latest
# release. Vultr's own iPXE is too old to talk to GitHub's asset host.
{
  ipxe,
  cacert,
  runCommand,
  writeText,
}:
let
  script = writeText "boot.ipxe" ''
    #!ipxe
    :retry
    dhcp || goto wait
    chain https://github.com/wildbook/cfg-edge/releases/latest/download/netboot.ipxe || goto wait
    :wait
    echo Boot failed, retrying in 10 seconds
    sleep 10
    goto retry
  '';

  # iPXE's TRUST and CERT take one certificate per file.
  roots = runCommand "ipxe-roots" { } ''
    mkdir $out
    awk -v out=$out '
      /BEGIN CERTIFICATE/ { n++; f = sprintf("%s/%03d.pem", out, n) }
      f { print > f }
      /END CERTIFICATE/ { close(f); f = "" }
    ' ${cacert}/etc/ssl/certs/ca-bundle.crt
  '';
in
(ipxe.override {
  embedScript = script;
  enableDefaultPlatformTargets = false;
  additionalTargets."bin/ipxe.iso" = null;
  firmwareBinary = "ipxe.iso";
}).overrideAttrs
  (old: {
    preBuild = old.preBuild + "\n" + ''
      certs=$(echo ${roots}/*.pem | tr ' ' ',')
      makeFlagsArray+=("TRUST=$certs" "CERT=$certs")
    '';
  })
