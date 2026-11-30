{
  writeShellApplication,
  coreutils,
  jq,
  minisign,
}:
writeShellApplication {
  name = "make-release";
  runtimeInputs = [
    coreutils
    jq
    minisign
  ];
  text = builtins.readFile ../scripts/make-release.sh;
}
