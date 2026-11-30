# Fails the build if the repo or the bundle contains a public IP that isn't allowlisted in
# edge.nix, or the bundle gives a WireGuard peer an Endpoint.
{
  runCommand,
  python3,
  src,
  bundle,
  site,
}:
runCommand "edge-leak-check" { nativeBuildInputs = [ python3 ]; } ''
  python3 ${../scripts/leak-check.py} \
    --allow '${builtins.toJSON site.publicAddresses}' \
    --repo ${src} --bundle ${bundle}/bundle
  touch $out
''
