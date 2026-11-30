# make-release <release-dir> <out-dir> <base-url> <minisign-secret-key> <tag> [urgent]
#
# Copies a built release (nix build .#release) into <out-dir>, writes manifest.json with absolute
# URLs under <base-url> and the sha256 of every file, signs it, and writes netboot.ipxe.
# The URLs point at the tag, not at "latest", so a manifest never mixes files from two releases.

if [ $# -lt 5 ]; then
  echo "usage: make-release <release-dir> <out-dir> <base-url> <minisign-secret-key> <tag> [urgent]" >&2
  exit 2
fi
pkg=$1 out=$2 base=$3 key=$4 tag=$5 urgent=${6:-false}

mkdir -p "$out"
for f in bzImage initrd bundle.tar.gz; do
  cp -L "$pkg/$f" "$out/$f"
  chmod 0644 "$out/$f"
done

sha() { sha256sum "$1" | cut -d' ' -f1; }

toplevel=$(jq -er .toplevel "$pkg/image.json")
cmdline=$(jq -er .cmdline "$pkg/image.json")

jq -n \
  --arg release "$tag" \
  --arg base "$base" \
  --arg toplevel "$toplevel" \
  --arg cmdline "$cmdline" \
  --arg kernel "$(sha "$out/bzImage")" \
  --arg initrd "$(sha "$out/initrd")" \
  --arg bundle "$(sha "$out/bundle.tar.gz")" \
  --argjson urgent "$urgent" \
  '{
    release: $release,
    urgent: $urgent,
    image: {
      toplevel: $toplevel,
      cmdline: $cmdline,
      kernel: { url: ($base + "/bzImage"), sha256: $kernel },
      initrd: { url: ($base + "/initrd"), sha256: $initrd }
    },
    bundle: { url: ($base + "/bundle.tar.gz"), sha256: $bundle }
  }' >"$out/manifest.json"

minisign -S -s "$key" -m "$out/manifest.json" -x "$out/manifest.json.minisig" -t "$tag" >/dev/null

# The provider's iPXE chains to releases/latest/download/netboot.ipxe, which pins this tag.
cat >"$out/netboot.ipxe" <<EOF
#!ipxe
kernel $base/bzImage initrd=initrd $cmdline
initrd $base/initrd
boot
EOF
