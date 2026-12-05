# A client reaches the backend through the edge with its real IP, and a TLS name with its own route
# reaches that backend; config changes apply live without restarting HAProxy; broken and tampered
# releases are refused; the webhook from user-data hears when the backend stops answering; a new
# image is staged and kexec'd into, and the WireGuard key, bundle and peer endpoint carry over
# without the network.
{ self }:
{ config, pkgs, ... }:
let
  inherit (config) nodes;

  # Throwaway keys, used only by this test.
  vpsKey = "gK5OmoJe01iS6qG4Wzq5H3/HSVprvWAhJyEwar9x10w=";
  vpsPub = "NtyzSIfsrOx8dM2iHS/8AWOWaSu6yV/Egtt9o5zJHjo=";
  backendKey = "4FksFse7pdGJdnSUK2ARKU3lSIzzBC4Qil/9c7lJu0Y=";
  backendPub = "0kRs5uZS2JsqMXRf2sdBG5EMb4L5CZ8uyd6vmyhJQ2Y=";
  # Line 2 of user-data; must never show up in a message or the edge's journal.
  hookToken = "wh-s3cr3t-Q7kXv2pLm9";
  webhookUrl = "http://198.51.100.10/hooks/${hookToken}";

  # Stand-in for Discord: appends each POST body to a file, and only accepts the right path.
  webhookReceiver = pkgs.writeText "webhook-receiver.py" ''
    import http.server

    POSTS = "/var/lib/webhook/posts"
    open(POSTS, "a").close()


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if self.path != "/hooks/${hookToken}":
                self.send_response(404)
                self.end_headers()
                return
            with open(POSTS, "ab") as f:
                f.write(body + b"\n")
            self.send_response(204)
            self.end_headers()

        def log_message(self, *args):
            pass


    http.server.HTTPServer(("127.0.0.1", 8000), Handler).serve_forever()
  '';

  signingKey = pkgs.runCommand "edge-test-minisign" { nativeBuildInputs = [ pkgs.minisign ]; } ''
    mkdir $out
    minisign -G -W -p $out/minisign.pub -s $out/minisign.key >/dev/null
  '';

  mkBundle = import ../lib/bundle.nix {
    inherit pkgs;
    inherit (pkgs) lib;
  };
  mkRelease = import ../lib/release.nix { inherit (pkgs) runCommand writeText; };
  makeRelease = pkgs.callPackage ../lib/make-release.nix { };

  site = extraForwards: {
    wireguard = {
      listenPort = 51820;
      address = "10.77.0.1/30";
      peers = [
        {
          name = "backend";
          publicKey = backendPub;
          allowedIPs = [ "10.77.0.2/32" ];
        }
      ];
    };
    egressFrom = [ "10.77.0.2/32" ];
    watch.url = "http://10.77.0.2:8099/health";
    forwards = [
      {
        name = "https";
        proto = "tcp";
        port = 443;
        to = "10.77.0.2:8443";
        sni."sni.test" = "10.77.0.2:8444";
        proxyProtocol = true;
      }
      {
        name = "http";
        proto = "tcp";
        port = 80;
        to = "10.77.0.2:8080";
        proxyProtocol = true;
      }
    ]
    ++ extraForwards;
    publicAddresses = [ ];
  };
  game = port: {
    name = "game${toString port}";
    proto = "tcp";
    inherit port;
    to = "10.77.0.2:${toString port}";
  };

  sniCert = pkgs.runCommand "edge-test-sni-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
      -subj /CN=sni.test -keyout $out/key.pem -out $out/cert.pem
  '';

  bundle1 = mkBundle (site [ ]);
  bundle2 = mkBundle (site [ (game 25565) ]);
  # Passes `haproxy -c` and `nft -c`, opens 25566, then fails at `wg syncconf`: must be rolled back.
  bundleBad = pkgs.runCommand "edge-bundle-bad" { } ''
    mkdir -p $out/bundle
    cp ${
      mkBundle (site [
        (game 25565)
        (game 25566)
      ])
    }/bundle/* $out/bundle/
    chmod u+w $out/bundle/*
    printf '\n[Peer]\nPublicKey = not-a-key\nAllowedIPs = 10.77.0.3/32\n' >> $out/bundle/wg-peers.conf
    tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner -C $out/bundle -cf - . \
      | gzip -9n > $out/bundle.tar.gz
  '';

  # Releases that keep the running image only need its toplevel; the kernel and initrd are never fetched.
  dummy = pkgs.writeText "not-an-image" "";
  sameImage = bundle: {
    kernel = dummy;
    initrd = dummy;
    inherit (nodes.edge.system.build) toplevel;
    kernelParams = [ ];
    inherit bundle;
  };
  newImage = bundle: {
    kernel = "${nodes.edgeNext.system.build.kernel}/${nodes.edgeNext.system.boot.loader.kernelFile}";
    initrd = "${nodes.edgeNext.system.build.netbootRamdisk}/initrd";
    inherit (nodes.edgeNext.system.build) toplevel;
    inherit (nodes.edgeNext.boot) kernelParams;
    inherit bundle;
  };

  publish =
    name: release:
    pkgs.runCommand "edge-release-${name}" { nativeBuildInputs = [ makeRelease ]; } ''
      make-release ${mkRelease release} $out http://releases/${name} ${signingKey}/minisign.key ${name}
    '';

  v1 = publish "v1" (sameImage bundle1);
  v2 = publish "v2" (sameImage bundle2);
  v3 = publish "v3" (sameImage bundleBad);
  v4 = publish "v4" (newImage bundle2);
  # v1's manifest pointed back at bundle1 without re-signing.
  tampered = pkgs.runCommand "edge-release-tampered" { nativeBuildInputs = [ pkgs.jq ]; } ''
    cp -r ${v1} $out
    chmod -R u+w $out
    jq '.release = "tampered"' ${v1}/manifest.json > $out/manifest.json
  '';

  metadata = pkgs.writeTextDir "v1.json" (
    builtins.toJSON { user-data = vpsKey + "\n" + webhookUrl + "\n"; }
  );

  sha = bundle: "$(sha256sum ${bundle}/bundle.tar.gz | cut -c1-64)";

  edgeNode = extraModules: {
    imports = [ self.nixosModules.edge ] ++ extraModules;
    edge = {
      releaseUrl = "http://releases/latest";
      metadataUrl = "http://releases/metadata";
      minisignPublicKey = "${signingKey}/minisign.pub";
    };
    virtualisation.memorySize = 3072;
  };
in
{
  name = "edge";

  nodes = {
    releases = {
      services.nginx = {
        enable = true;
        virtualHosts.releases = {
          default = true;
          root = "/srv";
          locations."/hooks/".proxyPass = "http://127.0.0.1:8000";
        };
      };
      systemd.services.webhook = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3.interpreter} ${webhookReceiver}";
          StateDirectory = "webhook";
        };
      };
      networking.firewall.allowedTCPPorts = [ 80 ];
      # Stand-in for a public address, reachable from the edge only.
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "198.51.100.10";
          prefixLength = 32;
        }
      ];
      systemd.tmpfiles.rules = [
        "d /srv 0755 root root -"
        "L+ /srv/metadata - - - - ${metadata}"
        "L+ /srv/v1 - - - - ${v1}"
        "L+ /srv/v2 - - - - ${v2}"
        "L+ /srv/v3 - - - - ${v3}"
        "L+ /srv/v4 - - - - ${v4}"
        "L+ /srv/latest - - - - ${v1}"
      ];
    };

    backend = {
      networking.firewall.trustedInterfaces = [ "wg0" ];
      environment.systemPackages = [ pkgs.curl ];
      networking.wireguard.interfaces.wg0 = {
        ips = [ "10.77.0.2/30" ];
        privateKeyFile = "${pkgs.writeText "backend.key" backendKey}";
        peers = [
          {
            publicKey = vpsPub;
            # Through the tunnel: a stand-in public address, and the release server's private one.
            allowedIPs = [
              "10.77.0.1/32"
              "198.51.100.10/32"
              "${nodes.releases.networking.primaryIPAddress}/32"
            ];
            endpoint = "edge:51820";
            persistentKeepalive = 25;
          }
        ];
      };
      services.nginx = {
        enable = true;
        appendHttpConfig = ''
          server { listen 8443 proxy_protocol; location / { return 200 "$proxy_protocol_addr\n"; } }
          server {
            listen 8444 ssl proxy_protocol;
            ssl_certificate ${sniCert}/cert.pem;
            ssl_certificate_key ${sniCert}/key.pem;
            location / { return 200 "sni $proxy_protocol_addr\n"; }
          }
          server { listen 8080 proxy_protocol; location / { return 200 "http $proxy_protocol_addr\n"; } }
          server { listen 25565; location / { return 200 "game\n"; } }
          server { listen 25566; location / { return 200 "game2\n"; } }
        '';
      };
      # Gatus's /health stand-in, reached over the tunnel (wg0 is trusted).
      systemd.services.health = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3.interpreter} -m http.server 8099 --bind 0.0.0.0 --directory ${pkgs.writeTextDir "health" "ok\n"}";
      };
    };

    client = {
      environment.systemPackages = [ pkgs.curl ];
    };

    edge = edgeNode [
      {
        networking.interfaces.eth1.ipv4.routes = [
          {
            address = "198.51.100.10";
            prefixLength = 32;
            via = nodes.releases.networking.primaryIPAddress;
          }
        ];
      }
    ];

    # Never started: the image v4 kexecs into. Same address as edge, so the tunnel and clients
    # don't notice the swap.
    edgeNext =
      { lib, ... }:
      {
        imports = [ (edgeNode [ self.nixosModules.netboot ]) ];
        environment.etc.edge-marker.text = "next\n";
        # Every node's hostName goes into every /etc/hosts; two "edge" entries would split lookups.
        networking.hostName = lib.mkForce "edge-next";
        networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
          {
            address = nodes.edge.networking.primaryIPAddress;
            prefixLength = 24;
          }
        ];
        networking.interfaces.eth1.ipv6.addresses = lib.mkForce [
          {
            address = nodes.edge.networking.primaryIPv6Address;
            prefixLength = 64;
          }
        ];
      };
  };

  testScript = ''
    from datetime import timedelta

    client_ip = "${nodes.client.networking.primaryIPAddress}"

    for node in (releases, backend, client, edge):
        node.start()
    releases.wait_for_open_port(80)

    with subtest("edge comes up from the release and the metadata key"):
        edge.wait_for_unit("haproxy-edge.service")
        edge.succeed('test "$(cat /run/edge/current.sha256)" = "${sha bundle1}"')
        backend.wait_until_succeeds("ping -c 1 -W 1 10.77.0.1")

    with subtest("the console logs straight in as root and takes input"):
        edge.send_chars("touch /tmp/console-ok\n")
        edge.wait_for_file("/tmp/console-ok", timeout=60)

    with subtest("the backend sees the client's address through PROXY protocol"):
        client.wait_until_succeeds(f"curl -4fsS http://edge:443/ | grep -x {client_ip}")
        client.succeed(f"curl -4fsS http://edge:80/ | grep -x 'http {client_ip}'")

    with subtest("a TLS name with its own route goes to its backend, other names to the default"):
        edge_ip = "${nodes.edge.networking.primaryIPAddress}"
        client.succeed(f"curl -4fsSk --resolve sni.test:443:{edge_ip} https://sni.test/ | grep -x 'sni {client_ip}'")
        # The default backend speaks plain HTTP here, so a TLS client for another name fails.
        client.fail(f"curl -4fsSk --max-time 10 --resolve other.test:443:{edge_ip} https://other.test/")

    with subtest("ports that aren't forwarded are closed"):
        client.fail("curl -4fsS --max-time 3 http://edge:25565/")

    with subtest("backend egress reaches public addresses, not private or link-local ones"):
        backend.succeed("curl -fsS --max-time 5 http://198.51.100.10/metadata/v1.json")
        backend.fail("curl -fsS --max-time 3 http://${nodes.releases.networking.primaryIPAddress}/metadata/v1.json")

    with subtest("a config change applies live, without restarting HAProxy"):
        pid = edge.succeed("systemctl show -P MainPID haproxy-edge.service").strip()
        releases.succeed("ln -sfn ${v2} /srv/latest")
        edge.succeed("systemctl start edge-sync.service")
        client.wait_until_succeeds("curl -4fsS http://edge:25565/ | grep -x game")
        assert edge.succeed("systemctl show -P MainPID haproxy-edge.service").strip() == pid, "HAProxy was restarted"
        backend.succeed("ping -c 1 -W 1 10.77.0.1")

    with subtest("a bundle that fails halfway is rolled back"):
        releases.succeed("ln -sfn ${v3} /srv/latest")
        edge.succeed("systemctl start edge-sync.service")
        edge.succeed('test "$(cat /run/edge/current.sha256)" = "${sha bundle2}"')
        edge.fail("nft list ruleset | grep -q 25566")
        client.succeed("curl -4fsS http://edge:25565/ | grep -x game")
        backend.succeed("ping -c 1 -W 1 10.77.0.1")

    with subtest("a manifest that doesn't match its signature is ignored"):
        releases.succeed("ln -sfn ${tampered} /srv/latest")
        edge.succeed("systemctl start edge-sync.service")
        edge.succeed('test "$(cat /run/edge/current.sha256)" = "${sha bundle2}"')

    with subtest("the webhook hears when the backend stops answering, and when it's back"):
        posts = "/var/lib/webhook/posts"
        releases.wait_for_unit("webhook.service")
        edge.wait_for_unit("edge-watch.service")
        edge.wait_until_succeeds("curl -fsS -m 3 http://10.77.0.2:8099/health")
        seen = int(releases.succeed(f"cat {posts} 2>/dev/null | wc -l").strip())
        new = f"tail -n +{seen + 1} {posts}"
        backend.succeed("systemctl stop health")
        # 6 failed checks 5 s apart, so about 30 s.
        releases.wait_until_succeeds(
            f"{new} | grep -F 'backend unreachable over the tunnel for' | grep -qF 'http://10.77.0.2:8099/health'",
            timeout=timedelta(seconds=120),
        )
        backend.succeed("systemctl start health")
        releases.wait_until_succeeds(f"{new} | grep -qF 'backend reachable again after'", timeout=timedelta(seconds=60))
        releases.fail(f"grep -qF ${hookToken} {posts}")
        releases.fail(f"grep -qE '[A-Za-z0-9+/]{{43}}=' {posts}")
        edge.fail("journalctl -b | grep -qF ${hookToken}")

    with subtest("a new image is staged, kexec'd into, and the state carries over"):
        releases.succeed("ln -sfn ${v4} /srv/latest")
        edge.succeed("systemctl start edge-sync.service")
        edge.succeed("test -f /var/lib/edge/next/toplevel")
        key = edge.succeed("cat /run/edge/wg.key")
        # Nothing to fetch after the kexec: key, bundle and endpoint must come from the handoff.
        releases.succeed("systemctl stop nginx")
        edge.execute("edge-sync kexec >&2 &", check_return=False)
        edge.connected = False
        edge.connect()
        edge.succeed("grep -x next /etc/edge-marker")
        edge.wait_for_unit("haproxy-edge.service")
        assert edge.succeed("cat /run/edge/wg.key") == key, "WireGuard key changed"
        edge.succeed('test "$(cat /run/edge/current.sha256)" = "${sha bundle2}"')
        edge.succeed("wg show wg0 endpoints | grep -v '(none)' | grep -q .")
        client.wait_until_succeeds("curl -4fsS --max-time 2 http://edge:25565/ | grep -x game", timeout=timedelta(seconds=60))
        client.succeed(f"curl -4fsS http://edge:443/ | grep -x {client_ip}")
  '';
}
