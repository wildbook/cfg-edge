# The files a release publishes, before signing (see scripts/make-release.sh).
{ runCommand, writeText }:
{
  kernel,
  initrd,
  toplevel,
  kernelParams,
  bundle,
}:
let
  image = writeText "image.json" (
    builtins.toJSON {
      toplevel = "${toplevel}";
      cmdline = "init=${toplevel}/init ${toString kernelParams}";
    }
  );
in
runCommand "edge-release" { } ''
  mkdir $out
  ln -s ${kernel} $out/bzImage
  ln -s ${initrd} $out/initrd
  ln -s ${bundle}/bundle.tar.gz $out/bundle.tar.gz
  ln -s ${image} $out/image.json
''
