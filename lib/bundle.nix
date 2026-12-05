# Builds the config bundle (haproxy.cfg, nftables.conf, wg-peers.conf, bundle.json) from edge.nix.
# The image doesn't contain it: the VPS downloads it from the release and applies it live.
{ pkgs, lib }:
site:
let
  inherit (lib)
    concatMapStringsSep
    concatStrings
    concatStringsSep
    filter
    mapAttrsToList
    optionalString
    ;

  tcp = filter (f: f.proto == "tcp") site.forwards;
  udp = filter (f: f.proto == "udp") site.forwards;
  ports = fs: concatMapStringsSep ", " (f: toString f.port) fs;

  checkedPeers =
    assert lib.assertMsg (lib.all (
      p: !(p ? endpoint)
    ) site.wireguard.peers) "edge.nix: peers connect in and have no endpoint";
    assert lib.assertMsg (lib.all (
      f: f.proto == "tcp" || f.proto == "udp"
    ) site.forwards) "edge.nix: forward proto must be tcp or udp";
    site.wireguard.peers;

  haproxyCfg = ''
    global
        maxconn 20000
        # Old workers keep serving their connections after a reload, for up to an hour.
        hard-stop-after 1h

    defaults
        mode tcp
        timeout connect 5s
        timeout client 1h
        timeout server 1h
        timeout client-fin 30s
        timeout server-fin 30s
  ''
  + concatMapStringsSep "" (
    f:
    let
      # TLS names that go to another backend: `sni."<name>" = "<addr:port>"`. HAProxy reads the
      # name from the ClientHello without terminating TLS. Everything else, including clients that
      # send no ClientHello within 5 s, goes to `to`.
      sni = f.sni or { };
      server =
        to: "    server backend ${to}${optionalString (f.proxyProtocol or false) " send-proxy-v2"}\n";
    in
    ''

      listen ${f.name}
          # Separate sockets: a v4v6 socket would hand IPv4 clients on as IPv4-mapped IPv6 addresses.
          bind 0.0.0.0:${toString f.port}
          bind :::${toString f.port} v6only
    ''
    + optionalString (sni != { }) (
      "    tcp-request inspect-delay 5s\n"
      + "    tcp-request content accept if { req.ssl_hello_type 1 }\n"
      + concatStrings (
        mapAttrsToList (name: _: "    use_backend ${f.name}-${name} if { req.ssl_sni -i ${name} }\n") sni
      )
    )
    + server f.to
    + concatStrings (mapAttrsToList (name: to: "\nbackend ${f.name}-${name}\n" + server to) sni)
  ) tcp;

  nftables = ''
    flush ruleset

    table inet edge {
      chain input {
        type filter hook input priority filter; policy drop;
        ct state established,related accept
        ct state invalid drop
        iif lo accept
        meta l4proto { icmp, ipv6-icmp } accept
        udp dport { 68, 546 } accept
        udp dport ${toString site.wireguard.listenPort} accept
        ${optionalString (tcp != [ ]) "tcp dport { ${ports tcp} } accept"}
      }

      chain forward {
        type filter hook forward priority filter; policy drop;
        tcp flags syn / syn,rst tcp option maxseg size set rt mtu
        ct state established,related accept
        ct status dnat accept
        # Tunnel egress goes to public addresses only; the metadata service holds the WireGuard key.
        iifname "wg0" ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
        ${optionalString (
          site.egressFrom != [ ]
        ) ''iifname "wg0" ip saddr { ${concatStringsSep ", " site.egressFrom} } oifname != "wg0" accept''}
      }
    }

    table ip edge-nat {
      chain prerouting {
        type nat hook prerouting priority dstnat;
        ${concatMapStringsSep "\n    " (
          f: ''iifname != "wg0" udp dport ${toString f.port} dnat to ${f.to}''
        ) udp}
      }

      chain postrouting {
        type nat hook postrouting priority srcnat;
        iifname "wg0" oifname != "wg0" masquerade
        oifname "wg0" ct status dnat masquerade
      }
    }
  '';

  wgPeers = concatMapStringsSep "\n" (p: ''
    [Peer]
    # ${p.name}
    PublicKey = ${p.publicKey}
    AllowedIPs = ${concatStringsSep ", " p.allowedIPs}
  '') checkedPeers;

  bundleJson = builtins.toJSON (
    {
      wireguard = { inherit (site.wireguard) listenPort address; };
      tcpPorts = map (f: f.port) tcp;
    }
    // lib.optionalAttrs (site ? watch) { watch = { inherit (site.watch) url; }; }
  );
in
pkgs.runCommand "edge-bundle"
  {
    nativeBuildInputs = [ pkgs.haproxy ];
    inherit
      haproxyCfg
      nftables
      wgPeers
      bundleJson
      ;
    passAsFile = [
      "haproxyCfg"
      "nftables"
      "wgPeers"
      "bundleJson"
    ];
  }
  ''
    mkdir -p $out/bundle
    cp $haproxyCfgPath $out/bundle/haproxy.cfg
    cp $nftablesPath $out/bundle/nftables.conf
    cp $wgPeersPath $out/bundle/wg-peers.conf
    cp $bundleJsonPath $out/bundle/bundle.json
    haproxy -c -q -f $out/bundle/haproxy.cfg
    # Deterministic, so an unchanged edge.nix gives the same sha256 and the VPS does nothing.
    tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner --mode=u+rw,go+r \
      -C $out/bundle -cf - . | gzip -9n > $out/bundle.tar.gz
  ''
