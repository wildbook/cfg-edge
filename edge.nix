# Forwards, WireGuard peers and egress sources. CI turns this into a config bundle, and the VPS
# applies it live (nftables swap, HAProxy reload, `wg syncconf`).
#
# Peers have no `endpoint`: they connect in, and the VPS learns their address from the handshake.
{
  wireguard = {
    listenPort = 51820;
    address = "10.77.0.1/29";
    peers = [
      {
        name = "backend";
        publicKey = "oRRZGuS++Iaxy0jcax8PrxBPsEjJ2utHOcSvMhDqHCg=";
        allowedIPs = [ "10.77.0.2/32" ];
      }
      {
        name = "nas";
        publicKey = "ScbABw+KAxsXr/+g9JHTb443kkuWKi/ZPNbeKGUYpGw=";
        allowedIPs = [ "10.77.0.3/32" ];
      }
    ];
  };

  # Tunnel sources that may use the VPS as their internet exit (stellar and Owncast federation
  # egress; each backend SNATs those containers to its tunnel address).
  egressFrom = [
    "10.77.0.2/32"
    "10.77.0.3/32"
  ];

  # Polled every 5 s over the tunnel by edge-watch, which posts to the Discord webhook from
  # user-data when it stops answering for 30 s, and again when it's back.
  watch.url = "http://10.77.0.2:8099/health";

  # proto "tcp" goes through HAProxy (proxyProtocol = true sends PROXY v2 with the client IP);
  # proto "udp" is an nftables DNAT, and the backend sees the VPS's tunnel address as the source.
  forwards = [
    {
      name = "https";
      proto = "tcp";
      port = 443;
      to = "10.77.0.2:8443";
      proxyProtocol = true;
    }
    {
      name = "http";
      proto = "tcp";
      port = 80;
      to = "10.77.0.2:8080";
      proxyProtocol = true;
    }
    {
      # Owncast's RTMP ingest; Owncast doesn't take PROXY headers.
      name = "rtmp";
      proto = "tcp";
      port = 1935;
      to = "10.77.0.2:1935";
    }
    {
      # Stellar DHT peer ports (stellar-dht.wildbook.me:7867/7868); the nodes don't take PROXY
      # headers.
      name = "stellar";
      proto = "tcp";
      port = 7867;
      to = "10.77.0.3:7867";
    }
    {
      name = "stellar-ox";
      proto = "tcp";
      port = 7868;
      to = "10.77.0.3:7868";
    }
    {
      # Temporary: the NAS's edge entrypoints and RTMP, for testing before the cutover.
      name = "nas-test-https";
      proto = "tcp";
      port = 9443;
      to = "10.77.0.3:8443";
      proxyProtocol = true;
    }
    {
      name = "nas-test-http";
      proto = "tcp";
      port = 9080;
      to = "10.77.0.3:8080";
      proxyProtocol = true;
    }
    {
      name = "nas-test-rtmp";
      proto = "tcp";
      port = 9935;
      to = "10.77.0.3:1935";
    }
  ];

  # Public addresses the leak check allows in this repo.
  publicAddresses = [ ];
}
