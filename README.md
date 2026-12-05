# cfg-edge

The VPS in front of my homelab. A RAM-only NixOS netboot image running WireGuard, HAProxy and
nftables. The backend connects to it over WireGuard, and it forwards public traffic down the
tunnel. TLS ends on the backend.

## Forwards

Edit `edge.nix` and push. CI tests it and publishes a release, and the VPS applies it within a
couple of minutes without restarting anything. If applying fails, it rolls back.

TCP forwards with `proxyProtocol = true` pass the client IP as PROXY v2, so trust `10.77.0.1` for
it on the backend. A TCP forward can send some TLS names elsewhere with `sni."<name>" = "<addr>"`;
HAProxy reads the name from the ClientHello and doesn't terminate TLS. UDP forwards are plain DNAT.

## Updates

New images are downloaded when they're published and kexec'd into at 04:00. Put `[urgent]` in the
commit message to do it right away. On the first Monday of the month it does a full reboot instead.

CI runs `nix flake update` every Monday. Bump `nixos-26.11` in `flake.nix` when it goes EOL.

To roll back, mark an older release as latest.

## Vultr

The instance boots `ipxe.iso` from a release, added under ISOs as a custom ISO. It's a current
iPXE with the Mozilla roots built in that chains to the latest `netboot.ipxe`. Vultr's built-in
iPXE can't negotiate TLS with GitHub's asset host. Vultr's ISO import doesn't follow redirects, so
give it the `release-assets.githubusercontent.com` URL the release link redirects to. Re-upload the
ISO if a release changes it.

User data is two lines: the VPS's WireGuard private key, then optionally a Discord webhook URL. The
key is only read on a cold boot, so to rotate it: set the new key as user data, put the new public
key on the backend, then restart the instance.

## Monitoring

`edge-watch` checks `watch.url` from `edge.nix` (the backend's Gatus `/health`) over the tunnel
every 5 s. After 30 s without an answer it posts to the webhook on line 2 of the user data, and
again when the backend is back. Without a webhook it checks the user data again every 10 minutes,
so adding one doesn't need a restart.

## Signing

Manifests are signed with the `MINISIGN_KEY` secret and checked against `keys/minisign.pub`.
Changing the key needs a new image and a restart.
