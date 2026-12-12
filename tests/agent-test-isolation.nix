# What keeps modules/agent-test.nix's user, and the Nix build users, in
# bounds: the network rules, one range at a time, and hiddenPaths.
#
# Two VMs: `server` carries the module, `client` has an address in every
# range the rules refuse and serves HTTP on all of them. A rule that rejects
# is told apart from a missing route by a control: root reaches the same
# address, and the refused user gets "connection refused" at once (curl
# exit 7), not a timeout (28).
#  - for the user (skuid) and for a build user (skgid nixbld, whose
#    fixed-output builds run in the host's network, their hash being checked
#    only afterwards): refused are 10/8, 172.16/12, 192.168/16, 100.64/10
#    (CGNAT, where many VPNs live), 169.254/16, 198.18/15, 192.0.0/24, every
#    own address of the server, its loopback (except DNS and the forward
#    ports) and all of IPv6; allowed is the internet (203.0.113.0/24 here);
#  - real fixed-output builds, as the build users run them (a builder
#    program, and `builtin:fetchurl` inside the daemon): one to the VPN range,
#    one to the server's own address, and a control to the "internet" that
#    fails on the wrong hash only;
#  - ranges nothing can listen on (0/8, 224/3) are checked in the loaded
#    ruleset;
#  - denyAddresses: a single address and a range in the "internet" are
#    refused, a neighbour address stays open;
#  - hiddenPaths: a directory, a nested directory and a file, a file created
#    later; their owner reads them, so the ACL entry is what stops the
#    agent's user - and so does `o::---` for the user's
#    subordinate uids (rootless Podman's `newuidmap`), which no ACL names.
# No secrets. Run with `nix build .#checks.x86_64-linux.agent-test-isolation`.
{ pkgs }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  # One row per range the rules refuse: a name, the client's address in it
  # and the server's (same /24).
  ranges = [
    {
      name = "10/8";
      net = "10.20.0";
    }
    {
      name = "172.16/12";
      net = "172.16.5";
    }
    {
      name = "192.168/16";
      net = "192.168.50";
    }
    {
      name = "100.64/10";
      net = "100.64.1";
    }
    {
      name = "169.254/16";
      net = "169.254.1";
    }
    {
      name = "198.18/15";
      net = "198.18.0";
    }
    {
      name = "192.0.0/24";
      net = "192.0.0";
    }
  ];
  addrs = r: n: [
    {
      address = "${r.net}.${toString n}";
      prefixLength = 24;
    }
  ];
  serve =
    {
      port,
      bind,
    }:
    {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString port} --bind ${bind} --directory /etc";
    };
in
pkgs.testers.runNixOSTest {
  name = "agent-test-isolation";

  nodes.server = {
    imports = [ ../modules/agent-test.nix ];
    virtualisation.memorySize = 2048;
    networking.nftables.enable = true;
    services.resolved.enable = true;
    services.openssh.enable = true;
    networking.firewall.enable = false;
    networking.interfaces.eth1 = {
      ipv4.addresses = [
        {
          address = "203.0.113.2";
          prefixLength = 24;
        }
        {
          address = "203.0.113.9";
          prefixLength = 24;
        }
        {
          address = "198.51.100.2";
          prefixLength = 24;
        }
        {
          address = "198.51.101.2";
          prefixLength = 24;
        }
      ]
      ++ pkgs.lib.concatMap (r: addrs r 2) ranges;
      ipv6.addresses = [
        {
          address = "fd00:1::2";
          prefixLength = 64;
        }
        {
          address = "2001:db8:1::2";
          prefixLength = 64;
        }
      ];
    };
    systemd.services = {
      # Reached through the server's own addresses and its loopback.
      own = serve {
        port = 8001;
        bind = "0.0.0.0";
      };
      # 40001 is inside the user's forward ports, 5000 is added by
      # allowLoopbackPorts, 5001 is neither.
      lo-forward = serve {
        port = 40001;
        bind = "127.0.0.1";
      };
      lo-allowed = serve {
        port = 5000;
        bind = "127.0.0.1";
      };
      lo-other = serve {
        port = 5001;
        bind = "127.0.0.1";
      };
    };
    system.extraDependencies = [ pkgs.busybox ];
    # A world-readable file outside hiddenPaths: proves a subuid process
    # works at all before it is refused the hidden ones.
    environment.etc."agent-open".text = "OPEN";
    # Owns the hidden paths: the control that reads them.
    users.users.keeper = {
      isSystemUser = true;
      group = "keeper";
    };
    users.groups.keeper = { };
    environment.systemPackages = [
      pkgs.acl
      pkgs.curl
    ];
    systemd.tmpfiles.rules = [
      "d /data 0755 keeper keeper -"
      "f /data/secret 0644 keeper keeper - TOPSECRET"
      "d /srv/vault 0755 keeper keeper -"
      "f /srv/vault/key 0644 keeper keeper - SECRET2"
      "f /var/hidden.txt 0644 keeper keeper - SECRET3"
    ];
    services.agentTest = {
      enable = true;
      authorizedKeys = [ keys.snakeOilPublicKey ];
      scratchSize = "1G";
      memoryMax = "1G";
      allowLoopbackPorts = [ 5000 ];
      denyAddresses = [
        "198.51.100.1"
        "198.51.101.0/24"
      ];
      hiddenPaths = [
        "/data"
        "/srv/vault"
        "/var/hidden.txt"
      ];
    };
  };

  nodes.client = {
    networking.firewall.enable = false;
    networking.interfaces.eth1 = {
      ipv4.addresses = [
        {
          address = "203.0.113.1";
          prefixLength = 24;
        }
        {
          address = "198.51.100.1";
          prefixLength = 24;
        }
        {
          address = "198.51.100.3";
          prefixLength = 24;
        }
        {
          address = "198.51.101.1";
          prefixLength = 24;
        }
      ]
      ++ pkgs.lib.concatMap (r: addrs r 1) ranges;
      ipv6.addresses = [
        {
          address = "fd00:1::1";
          prefixLength = 64;
        }
        {
          address = "2001:db8:1::1";
          prefixLength = 64;
        }
      ];
    };
    systemd.services = {
      web4 = serve {
        port = 8000;
        bind = "0.0.0.0";
      };
      web6 = serve {
        port = 8006;
        bind = "::";
      };
    };
  };

  testScript = ''
    import json

    ranges = json.loads('${builtins.toJSON ranges}')
    users = ["agent-test", "nixbld1"]

    start_all()
    server.wait_for_unit("multi-user.target")
    server.wait_for_unit("nftables.service")
    server.wait_for_unit("agent-test-dirs.service")
    for unit in ["own", "lo-forward", "lo-allowed", "lo-other"]:
        server.wait_for_unit(f"{unit}.service")
    client.wait_for_unit("web4.service")
    client.wait_for_unit("web6.service")
    client.wait_for_open_port(8000)

    def curl(user, url):
        # The exit code only: 0 reached, 7 refused at once, 28 timed out.
        return server.execute(
          f"runuser -u {user} -- curl -sS -o /dev/null --max-time 5 '{url}'"
        )[0]

    def refused(user, url):
        rc = curl(user, url)
        assert rc == 7, f"{user} -> {url}: want 7 (refused), got {rc}"

    def reached(user, url):
        rc = curl(user, url)
        assert rc == 0, f"{user} -> {url}: want 0 (reached), got {rc}"

    with subtest("the paths work for root (the control)"):
        reached("root", "http://203.0.113.1:8000/")
        for r in ranges:
            reached("root", f"http://{r['net']}.1:8000/")
        reached("root", "http://[fd00:1::1]:8006/")
        reached("root", "http://[2001:db8:1::1]:8006/")
        for own in ["203.0.113.2", "203.0.113.9", "127.0.0.1"]:
            reached("root", f"http://{own}:8001/")

    with subtest("the internet is open"):
        for user in users:
            reached(user, "http://203.0.113.1:8000/")

    with subtest("private, CGNAT, link-local and benchmark ranges are refused"):
        for user in users:
            for r in ranges:
                refused(user, f"http://{r['net']}.1:8000/")

    with subtest("own addresses and loopback are refused"):
        for user in users:
            for own in ["203.0.113.2", "203.0.113.9", "127.0.0.1"]:
                refused(user, f"http://{own}:8001/")
            # The server's addresses inside the refused ranges, too.
            for r in ranges:
                refused(user, f"http://{r['net']}.2:8001/")

    with subtest("loopback: the forward ports and DNS only"):
        for user in users:
            refused(user, "http://127.0.0.1:5001/")
        reached("agent-test", "http://127.0.0.1:40001/")
        reached("agent-test", "http://127.0.0.1:5000/")
        # DNS: the resolved stub, TCP 53 (opened, not spoken to).
        for user in users:
            rc = server.execute(f"runuser -u {user} -- bash -c 'exec 3<>/dev/tcp/127.0.0.53/53'")[0]
            assert rc == 0, f"{user}: DNS stub unreachable ({rc})"
        # Root is not under the rules.
        reached("root", "http://127.0.0.1:5001/")

    with subtest("denyAddresses: a single address and a range, not the neighbour"):
        for user in users:
            refused(user, "http://198.51.100.1:8000/")
            refused(user, "http://198.51.101.1:8000/")
            reached(user, "http://198.51.100.3:8000/")
        reached("root", "http://198.51.100.1:8000/")
        reached("root", "http://198.51.101.1:8000/")

    with subtest("IPv6 is refused"):
        for user in users:
            refused(user, "http://[fd00:1::1]:8006/")
            refused(user, "http://[2001:db8:1::1]:8006/")

    with subtest("the loaded ruleset names what nothing can listen on"):
        ruleset = server.succeed("nft list table inet agent-test")
        for part in ["0.0.0.0/8", "224.0.0.0/3", "skuid 2020", "skgid", "reject with icmpv6", "fib daddr type local reject"]:
            assert part in ruleset, f"{part} not in the ruleset:\n{ruleset}"

    with subtest("fixed-output builds run as build users: VPN range and own address refused"):
        server.succeed(
          "cat > /tmp/fod.nix <<'EOF'\n"
          "{ url }: derivation {\n"
          "  name = \"fod-probe\"; system = \"x86_64-linux\";\n"
          "  builder = builtins.storePath \"${pkgs.busybox}\" + \"/bin/sh\";\n"
          "  args = [ \"-c\" \"${pkgs.busybox}/bin/wget -T 5 -q -O $out ${"$"}{url} && echo FOD-OPEN || { echo FOD-BLOCKED; exit 1; }\" ];\n"
          "  outputHashMode = \"flat\"; outputHashAlgo = \"sha256\";\n"
          "  outputHash = \"0000000000000000000000000000000000000000000000000000\";\n"
          "}\n"
          "EOF"
        )
        def fod(url):
            return server.fail(f"nix-build --no-out-link /tmp/fod.nix --argstr url '{url}' 2>&1")
        # The control: fetched, then only the wrong hash fails.
        out = fod("http://203.0.113.1:8000/hostname")
        assert "hash mismatch" in out and "FOD-BLOCKED" not in out, out
        for url in ["http://100.64.1.1:8000/hostname", "http://203.0.113.2:8001/hostname"]:
            out = fod(url)
            assert "FOD-BLOCKED" in out and "hash mismatch" not in out, f"{url}:\n{out}"

    with subtest("builtin:fetchurl runs as a build user, too"):
        # What fetchurl does in a stdenv-less bootstrap and nixpkgs' fetchurlBoot:
        # the daemon fetches inside the build, no builder program of ours.
        server.succeed(
          "cat > /tmp/fodb.nix <<'EOF'\n"
          "{ url }: import <nix/fetchurl.nix> {\n"
          "  inherit url;\n"
          "  sha256 = \"0000000000000000000000000000000000000000000000000000\";\n"
          "}\n"
          "EOF"
        )
        def fodb(url):
            return server.fail(f"nix-build --option download-attempts 1 --no-out-link /tmp/fodb.nix --argstr url '{url}' 2>&1")
        # The control: downloaded, then only the wrong hash fails.
        out = fodb("http://203.0.113.1:8000/hostname")
        assert "hash mismatch" in out, out
        for url in ["http://100.64.1.1:8000/hostname", "http://203.0.113.2:8001/hostname"]:
            out = fodb(url)
            assert "hash mismatch" not in out and "unable to download" in out, f"{url}:\n{out}"

    with subtest("hiddenPaths: the ACL entry is what stops the agent's user"):
        server.succeed("echo LATER > /data/later")
        for path in ["/data/secret", "/data/later", "/srv/vault/key", "/var/hidden.txt"]:
            server.succeed(f"runuser -u keeper -- cat {path}")
            server.fail(f"runuser -u agent-test -- cat {path}")
        for d in ["/data", "/srv/vault"]:
            server.succeed(f"runuser -u keeper -- ls {d}")
            server.fail(f"runuser -u agent-test -- ls {d}")
        for path in ["/data", "/srv/vault", "/var/hidden.txt"]:
            server.succeed(f"getfacl -p {path} | grep -Fx 'user:agent-test:---'")
            server.succeed(f"getfacl -p {path} | grep -Fx 'other::---'")

    with subtest("hiddenPaths: the user's subordinate uids are refused, too"):
        # Code running as agent-test can map uid 1000000+ with the setuid
        # newuidmap (rootless Podman does) and act as it; no ACL names it.
        server.wait_for_unit("user@2020.service")
        env = "HOME=/var/lib/agent-test/home XDG_RUNTIME_DIR=/run/user/2020"
        def subuid(cmd):
            return (
              f"runuser -u agent-test -- env {env} podman unshare "
              f"setpriv --reuid=1 --regid=1 --clear-groups {cmd}"
            )
        # The control: inside the namespace the process is uid 1 (host uid 1000000) and reads an open file.
        assert server.succeed(subuid("id -u")).strip() == "1"
        server.succeed(subuid("cat /etc/agent-open"))
        for path in ["/data/secret", "/data/later", "/srv/vault/key", "/var/hidden.txt"]:
            server.fail(subuid(f"cat {path}"))
  '';
}
