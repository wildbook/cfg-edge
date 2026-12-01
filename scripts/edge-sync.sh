# edge-sync: keeps the edge VPS on the latest signed release. Wrapped by modules/edge.nix, which
# sets EDGE_RELEASE_URL, EDGE_METADATA_URL and EDGE_MINISIGN_PUBKEY and runs it with errexit/nounset.
#
#   secrets      WireGuard private key from the kexec handoff or instance metadata user-data
#   boot         apply the handed-over or freshly fetched bundle, restore WireGuard endpoints
#   poll         fetch the manifest; apply a changed bundle live; stage a changed image
#                (and kexec right away if the release is marked urgent)
#   maintenance  04:00: cold boot through iPXE on the first Monday of the month, otherwise
#                kexec into a staged image if there is one
#   kexec        kexec into the staged image now
#   watch        post to the Discord webhook from user-data when the bundle's watch.url stops
#                answering, and again when it's back

state=/run/edge
next=/var/lib/edge/next
handoff=$state/handoff
mkdir -p "$state/bundles" /var/lib/edge

log() { echo "$*" >&2; }

fetch() { # url dest [url dest ...], in one curl so the connections are reused
  local args=()
  while [ $# -gt 0 ]; do
    args+=(-o "$2" "$1")
    shift 2
  done
  curl -fsSL --fail-early --connect-timeout 5 --max-time 600 --retry 3 --retry-delay 2 "${args[@]}"
}

sha_ok() { # file sha256
  echo "$2  $1" | sha256sum -c --quiet - >/dev/null 2>&1
}

manifest() { # jq filter
  jq -er "$1" "$state/manifest.json"
}

is_wg_key() {
  [[ $1 =~ ^[A-Za-z0-9+/]{43}=$ ]]
}

ud_key=""
ud_webhook=""

user_data_lines() { # text: line 1 the WireGuard key, optional line 2 a webhook URL
  local l1="" l2=""
  { IFS= read -r l1 || true; IFS= read -r l2 || true; } <<<"$1"
  l1=${l1//[[:space:]]/}
  is_wg_key "$l1" || return 1
  ud_key=$l1
  ud_webhook=${l2//[[:space:]]/}
}

user_data() { # retry-delay -> ud_key, ud_webhook; retries until the metadata service answers
  local raw decoded waited=""
  until raw=$(curl -fsS --connect-timeout 2 --max-time 5 -H 'Metadata-Token: cloudinit' \
    "$EDGE_METADATA_URL/v1.json" | jq -er '."user-data"'); do
    [ -n "$waited" ] || log "metadata not reachable yet"
    waited=1
    sleep "$1"
  done
  ud_key=""
  ud_webhook=""
  user_data_lines "$raw" && return 0
  # The whole user-data may be base64-encoded.
  decoded=$(printf '%s' "$raw" | tr -d ' \t\r\n' | base64 -d 2>/dev/null || true)
  user_data_lines "$decoded" && return 0
  log "line 1 of user-data is not a WireGuard private key"
  return 1
}

secrets() {
  if [ -s "$handoff/wg.key" ]; then
    install -m 0400 "$handoff/wg.key" "$state/wg.key"
    rm -f "$handoff/wg.key"
  fi
  [ -s "$state/wg.key" ] && return 0

  # Right after boot the first try usually comes before DHCP has finished.
  user_data 0.2 || return 1
  (umask 077 && printf '%s\n' "$ud_key" >"$state/wg.key.tmp")
  ud_key=""
  mv "$state/wg.key.tmp" "$state/wg.key"
}

fetch_manifest() { # -> $state/manifest.json, signature checked
  local tmp
  tmp=$(mktemp -d "$state/manifest.XXXXXX")
  if fetch "$EDGE_RELEASE_URL/manifest.json" "$tmp/m" \
    "$EDGE_RELEASE_URL/manifest.json.minisig" "$tmp/m.minisig" &&
    minisign -Vqm "$tmp/m" -p "$EDGE_MINISIGN_PUBKEY" -x "$tmp/m.minisig"; then
    mv "$tmp/m" "$state/manifest.json"
    rm -rf "$tmp"
    return 0
  fi
  rm -rf "$tmp"
  log "no valid manifest at $EDGE_RELEASE_URL"
  return 1
}

unpack_bundle() { # tarball sha256 -> prints dir
  local dir=$state/bundles/$2
  if [ ! -d "$dir" ]; then
    rm -rf "$dir.tmp"
    mkdir -p "$dir.tmp"
    tar -xzf "$1" -C "$dir.tmp" || return 1
    cp "$1" "$dir.tmp/.bundle.tar.gz"
    mv "$dir.tmp" "$dir"
  fi
  echo "$dir"
}

fetch_bundle() { # -> prints dir of the manifest's bundle
  local sha url tmp dir
  sha=$(manifest .bundle.sha256) || return 1
  url=$(manifest .bundle.url) || return 1
  dir=$state/bundles/$sha
  if [ ! -d "$dir" ]; then
    tmp=$(mktemp "$state/bundle.XXXXXX")
    if ! fetch "$url" "$tmp" || ! sha_ok "$tmp" "$sha"; then
      rm -f "$tmp"
      log "bundle download failed"
      return 1
    fi
    dir=$(unpack_bundle "$tmp" "$sha") || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
  fi
  echo "$dir"
}

wg_sync() { # dir
  local dir=$1 port addr key
  port=$(jq -er .wireguard.listenPort "$dir/bundle.json") || return 1
  addr=$(jq -er .wireguard.address "$dir/bundle.json") || return 1
  key=$(cat "$state/wg.key") || return 1
  if ! ip link show wg0 >/dev/null 2>&1; then
    ip link add wg0 type wireguard || return 1
  fi
  # syncconf keeps endpoints learned from handshakes and leaves unchanged peers' sessions alone.
  wg syncconf wg0 <(printf '[Interface]\nPrivateKey = %s\nListenPort = %s\n\n' "$key" "$port" &&
    cat "$dir/wg-peers.conf") || return 1
  if ! ip -4 -o addr show dev wg0 | grep -qF " $addr "; then
    ip -4 addr flush dev wg0 || return 1
    ip addr add "$addr" dev wg0 || return 1
  fi
  ip link set wg0 up
}

listening() { # dir: every forwarded tcp port has a listener
  local p
  for p in $(jq -r '.tcpPorts[]' "$1/bundle.json"); do
    ss -Htln "sport = :$p" | grep -q . || return 1
  done
}

apply() { # dir
  local dir=$1 i
  haproxy -c -q -f "$dir/haproxy.cfg" || return 1
  nft -c -f "$dir/nftables.conf" || return 1
  nft -f "$dir/nftables.conf" || return 1
  wg_sync "$dir" || return 1
  ln -sfn "$dir" "$state/current.tmp" || return 1
  mv -T "$state/current.tmp" "$state/current" || return 1
  basename "$dir" >"$state/current.sha256"
  if systemctl -q is-active haproxy-edge.service; then
    # Seamless: open connections finish on the old worker.
    systemctl reload haproxy-edge.service || return 1
    for i in $(seq 20); do
      listening "$dir" && return 0
      sleep 0.5
    done
    log "not all forwarded ports are listening after the reload (tried $i times)"
    return 1
  fi
}

switch_bundle() { # dir
  local dir=$1 prev
  prev=$(readlink "$state/current" || true)
  if apply "$dir"; then
    log "applied bundle $(basename "$dir")"
    return 0
  fi
  log "bundle $(basename "$dir") failed; restoring the previous one"
  if [ -n "$prev" ] && [ "$prev" != "$dir" ]; then
    apply "$prev" || log "restoring the previous bundle failed too"
  fi
  return 1
}

sync_bundle() {
  local sha dir
  sha=$(manifest .bundle.sha256) || return 1
  [ "$sha" = "$(cat "$state/current.sha256" 2>/dev/null || true)" ] && return 0
  # A bundle that failed once isn't retried every poll; the next release replaces it.
  [ "$sha" = "$(cat "$state/bad.sha256" 2>/dev/null || true)" ] && return 0
  dir=$(fetch_bundle) || return 1
  if ! switch_bundle "$dir"; then
    echo "$sha" >"$state/bad.sha256"
    return 1
  fi
}

stage_image() {
  local want f url sha
  want=$(manifest .image.toplevel) || return 1
  if [ "$want" = "$(readlink -f /run/current-system)" ]; then
    rm -rf "$next"
    return 0
  fi
  [ "$want" = "$(cat "$next/toplevel" 2>/dev/null || true)" ] && return 0
  rm -rf "$next" "$next.tmp"
  mkdir -p "$next.tmp"
  for f in kernel initrd; do
    url=$(manifest ".image.$f.url") || return 1
    sha=$(manifest ".image.$f.sha256") || return 1
    if ! fetch "$url" "$next.tmp/$f" || ! sha_ok "$next.tmp/$f" "$sha"; then
      rm -rf "$next.tmp"
      log "image download failed"
      return 1
    fi
  done
  manifest .image.cmdline >"$next.tmp/cmdline" || return 1
  printf '%s\n' "$want" >"$next.tmp/toplevel"
  mv "$next.tmp" "$next"
  log "staged image $want"
}

do_kexec() {
  if [ ! -f "$next/toplevel" ]; then
    log "no staged image"
    return 1
  fi
  local tmp size dev gw
  tmp=$(mktemp -d /var/lib/edge/handoff.XXXXXX)
  mkdir "$tmp/edge-handoff"
  install -m 0400 "$state/wg.key" "$tmp/edge-handoff/wg.key"
  if [ -e "$state/current/.bundle.tar.gz" ]; then
    cp "$state/current/.bundle.tar.gz" "$tmp/edge-handoff/bundle.tar.gz"
    cp "$state/current.sha256" "$tmp/edge-handoff/bundle.sha256"
  fi
  # Where each peer is right now, so the new system can start the handshake itself instead of
  # waiting for the backend's session to time out.
  wg show wg0 endpoints | awk '$2 != "(none)"' >"$tmp/edge-handoff/endpoints" || true
  # The address and default route, so the new system answers before udev and DHCP get to the NIC.
  read -r gw dev < <(ip -4 route show default | awk '{ print $3, $5; exit }') || true
  if [ -n "${dev:-}" ]; then
    printf '%s %s %s\n' "$dev" "$(ip -4 -o addr show dev "$dev" scope global | awk '{ print $4; exit }')" \
      "$gw" >"$tmp/edge-handoff/ipv4"
  fi
  date +%s.%N >"$tmp/edge-handoff/kexec-started"

  # The kernel unpacks concatenated initramfs archives; each must start on a 4-byte boundary.
  size=$(stat -c %s "$next/initrd")
  head -c $(((4 - size % 4) % 4)) /dev/zero >>"$next/initrd"
  (cd "$tmp" && find edge-handoff | cpio -o -H newc --quiet) >>"$next/initrd"
  rm -rf "$tmp"

  # kexec_file_load (-s): the kernel reads the files itself, so there's no third copy in userspace.
  if ! kexec -s --load "$next/kernel" --initrd="$next/initrd" --command-line="$(cat "$next/cmdline")"; then
    rm -rf "$next"
    log "kexec --load failed"
    return 1
  fi
  rm -rf "$next"
  log "kexec into the staged image"
  # Nothing on this box needs a clean shutdown, and everything lives in RAM that the new kernel
  # discards anyway: jump straight in without killing processes or unmounting.
  systemctl kexec --force --force
}

boot() {
  local dir="" sha pk ep ip dev addr gw
  if [ -s "$handoff/ipv4" ] && read -r dev addr gw <"$handoff/ipv4" && [ -n "$addr" ]; then
    ip link set "$dev" up || true
    ip addr replace "$addr" dev "$dev" || true
    # proto static so networkd keeps it (KeepConfiguration=static); above DHCP's metric so the
    # route DHCP installs takes over once it's there.
    ip route replace default via "$gw" dev "$dev" proto static metric 2048 || true
  fi
  if [ -s "$handoff/bundle.tar.gz" ]; then
    sha=$(cat "$handoff/bundle.sha256")
    if sha_ok "$handoff/bundle.tar.gz" "$sha"; then
      dir=$(unpack_bundle "$handoff/bundle.tar.gz" "$sha") || dir=""
    fi
  fi
  if [ -z "$dir" ]; then
    until fetch_manifest && dir=$(fetch_bundle); do
      sleep 0.5
    done
  fi
  apply "$dir"
  log "applied bundle $(basename "$dir")"
  if [ -s "$handoff/kexec-started" ]; then
    log "$(awk -v s="$(cat "$handoff/kexec-started")" -v n="$(date +%s.%N)" \
      'BEGIN { printf "%.2f s from kexec start to bundle applied", n - s }')"
  fi

  if [ -s "$handoff/endpoints" ]; then
    while read -r pk ep; do
      wg set wg0 peer "$pk" endpoint "$ep" || true
    done <"$handoff/endpoints"
    # Any packet to the peer starts the handshake now.
    for ip in $(wg show wg0 allowed-ips | awk '{ print $2 }' | cut -d/ -f1); do
      # Retried: right after boot the address may still be settling.
      (for _ in $(seq 10); do ping -c 1 -W 1 "$ip" >/dev/null 2>&1 && break; done) &
    done
  fi
  rm -rf "$handoff"
}

poll() {
  fetch_manifest || return 0
  sync_bundle || true
  stage_image || return 0
  if [ "$(manifest '.urgent // false')" = true ] && [ -f "$next/toplevel" ]; then
    do_kexec
  fi
}

maintenance() {
  # First Monday of the month: a full reboot through the provider's iPXE, so the cold-boot path
  # is exercised on a day we chose rather than first by an unplanned restart.
  if [ "$(date +%u)" = 1 ] && [ "$(date +%-d)" -le 7 ]; then
    log "monthly cold boot"
    systemctl reboot
    return 0
  fi
  if fetch_manifest; then
    sync_bundle || true
    stage_image || true
  fi
  if [ -f "$next/toplevel" ]; then
    do_kexec
  fi
}

duration() { # seconds -> "4 min 12 s"
  local s=$1
  if [ "$s" -ge 3600 ]; then
    printf '%d h %d min' $((s / 3600)) $((s % 3600 / 60))
  elif [ "$s" -ge 60 ]; then
    printf '%d min %d s' $((s / 60)) $((s % 60))
  else
    printf '%d s' "$s"
  fi
}

post() { # webhook message
  local body
  body=$(jq -nc --arg c "$2" '{content: $c}') || return 1
  # The URL goes to curl as config on stdin, so it's in neither the process list nor an error.
  printf 'url = "%s"\n' "$1" | curl -fsS -o /dev/null --connect-timeout 5 --max-time 10 -K - \
    -H 'Content-Type: application/json' --data-binary "$body" 2>/dev/null
}

watch_backend() {
  local webhook url last_ok fails=0 down="" idle="" post_failed="" next msg
  local pending=()
  local url_re='^https?://[^[:space:]"\]+$'

  # Line 2 of user-data. Re-read every 10 min while there's none, so adding it needs no reboot.
  while :; do
    if user_data 5; then
      webhook=$ud_webhook
      ud_key=""
      ud_webhook=""
      if [[ $webhook =~ $url_re ]]; then
        break
      elif [ -n "$webhook" ]; then
        log "line 2 of user-data is not an http(s) URL; checking again in 10 min"
      else
        log "no webhook on line 2 of user-data; checking again in 10 min"
      fi
    fi
    sleep 600
  done
  log "watching the backend; alerts go to the webhook from user-data"

  # Starts out up, so a fresh boot doesn't post a recovery.
  last_ok=$EPOCHSECONDS
  while :; do
    next=$((EPOCHSECONDS + 5))
    if url=$(jq -er '.watch.url' "$state/current/bundle.json" 2>/dev/null); then
      idle=""
      if curl -fsS -m 3 -o /dev/null "$url" 2>/dev/null; then
        if [ -n "$down" ]; then
          msg="edge VPS: backend reachable again after $(duration $((EPOCHSECONDS - last_ok)))"
          log "$msg"
          pending+=("$msg")
          down=""
        fi
        fails=0
        last_ok=$EPOCHSECONDS
      else
        fails=$((fails + 1))
        if [ -z "$down" ] && [ "$fails" -ge 6 ]; then
          msg="edge VPS: backend unreachable over the tunnel for $(duration $((EPOCHSECONDS - last_ok))) ($url)"
          log "$msg"
          pending+=("$msg")
          down=1
        fi
      fi
    else
      [ -n "$idle" ] || log "no watch.url in the current bundle; checking again every minute"
      idle=1
      next=$((EPOCHSECONDS + 60))
      if [ -z "$down" ]; then
        fails=0
        last_ok=$EPOCHSECONDS
      fi
    fi

    while [ ${#pending[@]} -gt 0 ]; do
      if post "$webhook" "${pending[0]}"; then
        pending=("${pending[@]:1}")
        post_failed=""
      else
        [ -n "$post_failed" ] || log "posting to the webhook failed; retrying every loop"
        post_failed=1
        break
      fi
    done

    if [ "$next" -gt "$EPOCHSECONDS" ]; then
      sleep $((next - EPOCHSECONDS))
    fi
  done
}

cmd=${1:-}
case "$cmd" in
secrets) secrets ;;
watch) watch_backend ;;
boot | poll | maintenance | kexec)
  exec 9>"$state/lock"
  if [ "$cmd" = poll ]; then
    flock -n 9 || exit 0
  else
    flock 9
  fi
  case "$cmd" in
  boot) boot ;;
  poll) poll ;;
  maintenance) maintenance ;;
  kexec) do_kexec ;;
  esac
  ;;
*)
  echo "usage: edge-sync secrets|boot|poll|maintenance|kexec|watch" >&2
  exit 2
  ;;
esac
