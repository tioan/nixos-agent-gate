# modules/agent-gate/nixos.nix in two throwaway VMs, a server with the gate
# and a client that holds the key, over a real network:
#  - the key runs the gate's commands (built-in and from the table) and
#    nothing else: `id`, `bash`, a login without a command run no shell;
#  - `restrict` holds: no pty, no port forwarding;
#  - `from=` holds: the same key from a second address of the client is
#    turned away, while the first address works in the same test;
#  - a key that is not listed is turned away;
#  - `fetch` with a repo that is not on the allowlist is refused, and the
#    request shows up in the gate's log.
# The dispatcher's own cases (words, archives, limits) are in
# agent-gate-dispatcher.nix, without a VM.
#
# `mutation` breaks one protection on purpose; the test must then fail (the
# flake wraps those runs in testers.testBuildFailure):
#   "nofrom"      the key line has no `from=`
#   "norestrict"  the key line has no `restrict`
#   "allowlist"   the repo the test expects to be refused is allowed
# No secrets (the key is nixpkgs' public snake-oil key).
# Run with `nix build .#checks.x86_64-linux.agent-gate`.
{
  pkgs,
  mutation ? null,
}:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  # A second address of the client, to be refused by `from=`.
  otherAddress = "192.168.1.101";
in
pkgs.testers.runNixOSTest {
  name = "agent-gate" + (if mutation == null then "" else "-broken-${mutation}");
  nodes.server =
    {
      config,
      lib,
      nodes,
      pkgs,
      ...
    }:
    {
      imports = [ ../modules/agent-gate/nixos.nix ];
      services.openssh.enable = true;
      services.agentGate = {
        enable = true;
        authorizedKeys = [ keys.snakeOilPublicKey ];
        # Only the client's own address; mutation "nofrom" drops it.
        from = lib.mkIf (mutation != "nofrom") [ nodes.client.networking.primaryIPAddress ];
        uploadLimit = 1;
        fetch.publicRepos = {
          demo = "https://127.0.0.1:1/demo.git";
        }
        // lib.optionalAttrs (mutation == "allowlist") {
          notlisted = "https://127.0.0.1:1/notlisted.git";
        };
        commands.hello.script = "echo hello from the table";
        # Writes what its stdin is (a pty or not) for the `restrict` check.
        commands.ttycheck = {
          stdin = true;
          script = ''
            tty >"$AGENT_GATE_ROOT/ttycheck" || true
          '';
        };
      };
      users.users.agent-gate.openssh.authorizedKeys.keys = lib.mkIf (mutation == "norestrict") (
        lib.mkForce (
          map (
            key: ''command="${config.services.agentGate.package}/bin/agent-gate" ${key}''
          ) config.services.agentGate.authorizedKeys
        )
      );
      # Something on the server's loopback for the forwarding check to reach.
      systemd.services.probe = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8080 --bind 127.0.0.1";
      };
    };
  nodes.client = { };
  testScript =
    { nodes, ... }:
    ''
      server_ip = "${nodes.server.networking.primaryIPAddress}"
      state = "/var/lib/agent-gate/.local/state/agent-gate"
      cache = "/var/lib/agent-gate/.cache/agent-gate"
      start_all()
      server.wait_for_unit("sshd.service")
      server.wait_for_unit("probe.service")
      server.wait_for_open_port(22)
      server.wait_for_open_port(8080)
      client.wait_for_unit("multi-user.target")
      client.succeed(
        "install -m 600 ${keys.snakeOilPrivateKey} /root/key",
        "ssh-keygen -q -t ed25519 -N ''' -f /root/wrongkey",
        "printf 'Host *\\n  IdentityFile /root/key\\n  IdentitiesOnly yes\\n  StrictHostKeyChecking no\\n  UserKnownHostsFile /dev/null\\n  BatchMode yes\\n  User agent-gate\\n' > /root/.ssh-config",
        "ip addr add ${otherAddress}/24 dev eth1",
      )
      ssh = "ssh -F /root/.ssh-config"
      gate = f"{ssh} {server_ip}"

      with subtest("the key runs the gate's commands"):
          out = client.succeed(f"{gate} selftest")
          assert "agent-gate ok" in out, out
          out = client.succeed(f"{gate} hello")
          assert "hello from the table" in out, out
          client.succeed("mkdir -p /root/tree && echo hi > /root/tree/f && tar -czf - -C /root/tree . | " + gate + " sync t1")
          server.succeed(f"test \"$(cat {cache}/t1/f)\" = hi", f"test -d {cache}/t1/.git", f"test -f {cache}/t1.orig/f")
          out = client.fail("head -c 2000000 /dev/zero | " + gate + " sync big 2>&1")
          assert "upload larger than 1 MiB" in out, out
          server.fail(f"test -e {cache}/big")
          client.succeed(f"{gate} clean t1")
          server.fail(f"test -e {cache}/t1")

      with subtest("forced command: no shell"):
          for request in ["id", "bash", "'selftest; id'", "'sh -c id'"]:
              out = client.fail(f"{gate} {request} 2>&1")
              assert "agent-gate:" in out and "uid=" not in out, (request, out)
          # A login without a command gets the gate, not a shell.
          out = client.fail(f"{gate} </dev/null 2>&1")
          assert "not allowed" in out, out
          out = client.fail(f"{gate} 'selftest ;id' 2>&1")
          assert "invalid argument" in out and "uid=" not in out, out

      with subtest("restrict: no pty"):
          # Checked on the server: `ttycheck` writes what its stdin is. The
          # client's side varies (ssh -tt exits 255 when the pty is refused,
          # or keeps the session open on the test driver's stdin), so it
          # gets /dev/null and a timeout, and only the server's view counts.
          client.execute(f"timeout 30 {ssh} -tt {server_ip} ttycheck </dev/null 2>&1")
          out = server.succeed(f"cat {cache}/ttycheck 2>/dev/null || echo 'did not run'")
          assert "/dev/pts" not in out, out
          # Control: without -tt the command runs, without a pty.
          client.succeed(f"timeout 30 {ssh} {server_ip} ttycheck </dev/null")
          out = server.succeed(f"cat {cache}/ttycheck")
          assert "not a tty" in out, out

      with subtest("restrict: no port forwarding"):
          # The local end of -L opens on the client either way; sshd's refusal
          # shows when a connection goes through it.
          server.succeed("curl -fsS --max-time 5 http://127.0.0.1:8080/ >/dev/null")
          client.succeed(f"{ssh} -f -N -L 18080:127.0.0.1:8080 {server_ip}")
          client.wait_for_open_port(18080)
          client.fail("curl -fsS --max-time 5 http://127.0.0.1:18080/")

      with subtest("from= is enforced"):
          # The same key from the client's first address works (above); from
          # its second address it is turned away.
          out = client.fail(f"{ssh} -b ${otherAddress} {server_ip} selftest 2>&1")
          assert "Permission denied" in out, out
          server.succeed("journalctl -u sshd.service | grep -F 'not from a permitted host'")
          out = client.succeed(f"{gate} selftest")
          assert "agent-gate ok" in out, out

      with subtest("a key that is not listed is turned away"):
          out = client.fail(
              f"ssh -F none -o IdentitiesOnly=yes -i /root/wrongkey -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null agent-gate@{server_ip} selftest 2>&1"
          )
          assert "Permission denied" in out, out

      with subtest("fetch with a repo that is not on the allowlist"):
          out = client.fail(f"{gate} fetch x main notlisted 2>&1")
          assert "repo not allowed: notlisted" in out, out
          server.fail(f"test -e {cache}/x")
          server.succeed(f"grep -F 'fetch x main notlisted' {state}/gate.log")
    '';
}
