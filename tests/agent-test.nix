# modules/agent-test.nix in two throwaway VMs: `server` carries the module,
# `client` plays the agent gate.
#  - ssh-ng: the client builds a derivation on the server as an untrusted
#    Nix client, with allowed-users as many hosts set it (root and @wheel,
#    not `*`); a path that is neither signed nor content-addressed is
#    refused; a fixed-output derivation (host network, wrong hash) reaches
#    the "internet" but not the LAN - the hash check alone would come too
#    late;
#  - ctest: an image from a local registry, by digest, answers on its port;
#    from inside it the "internet" (203.0.113.0/24 here) is reachable, the
#    LAN, the server's own address and its loopback are not;
#  - the lock: while a container test runs, nothing else may;
#  - hidden paths, the user slice's and nix-daemon's limits;
#  - the VM plumbing with a stand-in run script (no QEMU inside the test
#    VM): start, list, console, the VM limit, stop;
#  - a word that is not plain, a bad image reference or port, an unknown
#    command, a login without a command and a login from outside `from=`
#    are refused; clean empties the scratch.
# No secrets. Run with `nix build .#checks.x86_64-linux.agent-test`.
{ pkgs }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  # What the container does: probe, print, then serve.
  probe = pkgs.writeScriptBin "probe" ''
    #!/bin/sh
    probe() {
      if wget -q -T 3 -O /dev/null "$2"; then echo "$1-OPEN"; else echo "$1-BLOCKED"; fi
    }
    probe NET http://203.0.113.1:8000/
    probe LAN http://192.168.1.1:8000/
    probe SELF http://203.0.113.2:8001/
    probe HOSTLO http://host.containers.internal:8001/
    mkdir -p /tmp/www
    echo probe-ok > /tmp/www/index.html
    exec httpd -f -p 8080 -h /tmp/www
  '';
  image = pkgs.dockerTools.buildImage {
    name = "probe";
    tag = "1";
    copyToRoot = pkgs.buildEnv {
      name = "probe-root";
      paths = [
        pkgs.busybox
        probe
      ];
      pathsToLink = [ "/bin" ];
    };
    config.Cmd = [ "/bin/probe" ];
  };
  # Stands in for a VM's run script: prints what it was given, then waits.
  fakeVm = pkgs.writeShellScriptBin "run-fake-vm" ''
    echo "fake vm booted net=$QEMU_NET_OPTS key=''${QEMU_KERNEL_PARAMS:0:13}"
    exec sleep 600
  '';
  web = port: {
    wantedBy = [ "multi-user.target" ];
    serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString port} --directory /etc";
  };
in
pkgs.testers.runNixOSTest {
  name = "agent-test";
  nodes.server = {
    imports = [ ../modules/agent-test.nix ];
    # allowed-users as many hosts set it: root and @wheel, so the module
    # has to add its user (the default `*` would hide that).
    nix.settings.allowed-users = [
      "root"
      "@wheel"
    ];
    virtualisation = {
      memorySize = 4096;
      cores = 2;
      diskSize = 8192;
      writableStore = true;
    };
    networking.nftables.enable = true;
    networking.interfaces.eth1.ipv4.addresses = [
      {
        address = "203.0.113.2";
        prefixLength = 24;
      }
    ];
    networking.firewall.allowedTCPPorts = [ 8001 ];
    services.openssh.enable = true;
    services.dockerRegistry = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = 5000;
    };
    virtualisation.containers.registries.settings.registry = [
      {
        location = "127.0.0.1:5000";
        insecure = true;
      }
    ];
    systemd.services.web-self = web 8001;
    environment.systemPackages = [
      pkgs.curl
      pkgs.skopeo
    ];
    system.extraDependencies = [
      pkgs.busybox
      fakeVm
    ];
    systemd.tmpfiles.rules = [
      "d /data 0755 root root -"
      "f /data/secret 0644 root root - TOPSECRET"
    ];
    services.agentTest = {
      enable = true;
      authorizedKeys = [ keys.snakeOilPublicKey ];
      from = [ "192.168.1.1" ];
      scratchSize = "3G";
      memoryMax = "3G";
      allowLoopbackPorts = [ 5000 ];
      hiddenPaths = [ "/data" ];
      ctest.wait = 60;
    };
  };
  nodes.client = {
    networking.interfaces.eth1.ipv4.addresses = [
      {
        address = "203.0.113.1";
        prefixLength = 24;
      }
    ];
    networking.firewall.allowedTCPPorts = [ 8000 ];
    systemd.services.web = web 8000;
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    # On the client only: the server has neither a signature for it nor a
    # way to check its content.
    system.extraDependencies = [
      pkgs.busybox
      pkgs.hello
    ];
  };
  testScript = ''
    import re

    start_all()
    server.wait_for_unit("sshd.service")
    server.wait_for_unit("docker-registry.service")
    server.wait_for_unit("agent-test-dirs.service")
    server.wait_for_unit("user@2020.service")
    server.wait_for_unit("nftables.service")
    server.wait_for_unit("web-self.service")
    client.wait_for_unit("web.service")
    client.wait_for_open_port(8000)
    server.wait_for_open_port(5000)
    server.wait_for_open_port(8001)
    client.succeed(
      "mkdir -p /root/.ssh",
      "install -m 600 ${keys.snakeOilPrivateKey} /root/.ssh/id_ed25519",
      "printf 'Host *\\n  StrictHostKeyChecking no\\n  UserKnownHostsFile /dev/null\\n  BatchMode yes\\n  AddressFamily inet\\n' > /root/.ssh/config",
    )
    # -n: ssh must not read the test driver's own stdin.
    ssh = "ssh -n agent-test@server"
    store = "--store ssh-ng://agent-test@server"

    with subtest("ssh-ng: builds as an untrusted client"):
        info = client.succeed(f"nix store info --json {store}")
        assert re.search(r'"trusted":\s*(0|false)', info), info
        out = client.succeed(
          f"nix build --no-link --print-out-paths --impure --eval-store auto {store} --expr "
          + "'derivation { name = \"agent-test-build\"; system = \"x86_64-linux\"; "
          + "builder = builtins.storePath \"${pkgs.busybox}\" + \"/bin/sh\"; args = [ \"-c\" \"echo built > $out\" ]; }'"
        ).strip()
        assert server.succeed(f"cat {out}").strip() == "built"
        out = client.fail("nix copy --to ssh-ng://agent-test@server ${pkgs.hello} 2>&1")
        assert "signature" in out, out

    with subtest("ssh-ng: fixed-output builds reach the internet only"):
        def fod(name, url):
            return client.fail(
              f"nix build --no-link --impure --eval-store auto {store} --expr "
              + f"'derivation {{ name = \"{name}\"; system = \"x86_64-linux\"; "
              + "builder = builtins.storePath \"${pkgs.busybox}\" + \"/bin/sh\"; "
              + f"args = [ \"-c\" \"${pkgs.busybox}/bin/wget -T 5 -q -O $out {url} && echo FOD-OPEN || {{ echo FOD-BLOCKED; exit 1; }}\" ]; "
              + "outputHashMode = \"flat\"; outputHashAlgo = \"sha256\"; "
              + "outputHash = \"0000000000000000000000000000000000000000000000000000\"; }' 2>&1"
            )
        # The "internet": fetched, then only the (wrong) hash fails.
        out = fod("fod-net", "http://203.0.113.1:8000/hostname")
        assert "hash mismatch" in out and "FOD-BLOCKED" not in out, out
        # The LAN: refused before anything is fetched.
        out = fod("fod-lan", "http://192.168.1.1:8000/hostname")
        assert "FOD-BLOCKED" in out and "hash mismatch" not in out, out

    with subtest("hidden paths and limits"):
        server.fail("runuser -u agent-test -- cat /data/secret")
        server.fail("runuser -u agent-test -- ls /data")
        server.succeed("systemctl show user-2020.slice -p MemoryMax | grep -Fx MemoryMax=3221225472")
        server.succeed("systemctl show user-2020.slice -p CPUQuotaPerSecUSec | grep -Fx CPUQuotaPerSecUSec=8s")
        server.succeed("systemctl show nix-daemon.service -p MemoryMax | grep -Fx MemoryMax=3221225472")
        server.succeed("findmnt -n -o FSTYPE /var/lib/agent-test | grep -Fx ext4")

    with subtest("ctest: by digest from a registry, network rules"):
        server.succeed("skopeo copy --dest-tls-verify=false docker-archive:${image} docker://127.0.0.1:5000/probe:1")
        digest = server.succeed(
          "skopeo inspect --tls-verify=false --format '{{.Digest}}' docker://127.0.0.1:5000/probe:1"
        ).strip()
        ref = f"127.0.0.1:5000/probe@{digest}"
        out = client.succeed(f"{ssh} ctest {ref} 8080 index.html")
        print(out)
        assert "http: 200 GET /index.html" in out, out
        for line in ["NET-OPEN", "LAN-BLOCKED", "SELF-BLOCKED", "HOSTLO-BLOCKED"]:
            assert line in out, f"{line} missing:\n{out}"
        # The container is gone again.
        assert "agent-ctest" not in client.succeed(f"{ssh} status")
        # The user itself: no LAN, no mesh-like range, no own address.
        server.fail("runuser -u agent-test -- curl -fsS --max-time 5 http://192.168.1.1:8000/")
        server.fail("runuser -u agent-test -- curl -fsS --max-time 5 http://203.0.113.2:8001/")
        server.fail("runuser -u agent-test -- curl -fsS --max-time 5 http://127.0.0.1:8001/")
        server.succeed("runuser -u agent-test -- curl -fsS --max-time 5 http://203.0.113.1:8000/")

    with subtest("the lock"):
        server.succeed("runuser -u agent-test -- flock -x /var/lib/agent-test/run.lock sleep 10 >/dev/null 2>&1 &")
        server.sleep(1)
        out = client.fail(f"{ssh} ctest {ref} 2>&1")
        assert "busy" in out, out
        client.fail(f"nix store info {store}")
        assert "lock: held" in client.succeed(f"{ssh} status")
        server.wait_until_succeeds("flock -n /var/lib/agent-test/run.lock true", timeout=30)

    with subtest("VM plumbing"):
        out = client.succeed(f"{ssh} vm-start a fake ${fakeVm}")
        assert "SSH forward 127.0.0.1:40001" in out, out
        client.succeed(f"{ssh} vm-start b fake ${fakeVm}")
        out = client.fail(f"{ssh} vm-start c fake ${fakeVm} 2>&1")
        assert "at most 2 VMs" in out, out
        out = client.succeed(f"{ssh} vm-list")
        assert re.search(r"^a fake 127\.0\.0\.1:40001 active$", out, re.M), out
        assert re.search(r"^b fake 127\.0\.0\.1:40002 active$", out, re.M), out
        client.wait_until_succeeds(f"{ssh} vm a console | grep -F 'fake vm booted net=hostfwd=tcp:127.0.0.1:40001-:22 key=agent_vm_key='", timeout=30)
        server.succeed("systemctl --user -M agent-test@ show agent-vm-a.service -p RuntimeMaxUSec | grep -Fx RuntimeMaxUSec=2h")
        client.succeed(f"{ssh} vm-stop a")
        assert re.search(r"^a ", client.succeed(f"{ssh} vm-list"), re.M) is None
        # The freed port is handed out again.
        assert "127.0.0.1:40001" in client.succeed(f"{ssh} vm-start c fake ${fakeVm}")
        out = client.fail(f"{ssh} vm-start d fake /nix/store/{'a' * 32}-nothing 2>&1")
        assert "not in the store" in out, out
        out = client.fail(f"{ssh} vm-start d other ${fakeVm} 2>&1")
        assert "no bin/run-other-vm" in out, out
        out = client.fail(f"{ssh} vm-start start fake ${fakeVm} 2>&1")
        assert "invalid VM id" in out, out
        out = client.fail(f"{ssh} vm a version 2>&1")
        assert "no such VM" in out, out

    with subtest("refused requests"):
        for cmd, msg in [
          ("ctest 'a;id'", "invalid argument"),
          ("ctest docker.io/library/busybox:latest", "image must be"),
          (f"ctest {ref} 70000", "invalid port"),
          (f"ctest {ref} 8080 ..", "invalid argument"),
          ("vm b journal '\"x\"'", "invalid argument"),
          ("vm b http 80 a/b ok", "invalid argument"),
          ("bash", "not allowed"),
          ("'nix-daemon --stdio --trusted'", "invalid argument"),
        ]:
            out = client.fail(f"{ssh} {cmd} 2>&1")
            assert msg in out, f"{cmd}: {out}"
        out = client.fail(f"{ssh} </dev/null 2>&1")
        assert "not allowed" in out, out
        # A refused URL segment ends the request with 64 before any SSH to
        # the VM (b is the stand-in, it has no sshd: that would be 255).
        rc = client.execute(f"{ssh} vm b http 80 a/b ok")[0]
        assert rc == 64, rc
        # from= holds: the same key from the client's other address.
        client.fail("ssh -n -b 203.0.113.1 agent-test@203.0.113.2 selftest")
        assert "agent-test ok" in client.succeed(f"{ssh} selftest")

    with subtest("clean"):
        out = client.succeed(f"{ssh} clean")
        assert "cleaned" in out, out
        out = client.succeed(f"{ssh} status")
        assert " active" not in out, out
        server.fail("runuser -u agent-test -- test -e /var/lib/agent-test/home/vms/b")
  '';
}
