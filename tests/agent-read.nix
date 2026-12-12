# modules/agent-read.nix in a throwaway VM, with VictoriaMetrics,
# VictoriaLogs and vmalert on loopback like on a monitoring host:
#  - query, query_range, alerts and journal answer;
#  - journal refuses a unit or host outside the allowlist, and the refused
#    unit's line never shows up; it brings systemd's messages about the
#    unit (UNIT= on init.scope), not those about other units;
#  - a word that is not plain, an over-long or empty expression, an unknown
#    command and a login without a command are refused;
#  - the key gives no port forwarding, and `from=` holds (127.0.0.1 only,
#    so the same key over ::1 is turned away).
# No secrets. Run with `nix build .#checks.x86_64-linux.agent-read`.
{ pkgs }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
in
pkgs.testers.runNixOSTest {
  name = "agent-read";

  nodes.machine = {
    imports = [ ../modules/agent-read.nix ];

    networking.useDHCP = false;

    services.openssh.enable = true;

    services.victoriametrics = {
      enable = true;
      listenAddress = "127.0.0.1:8428";
    };
    services.victorialogs = {
      enable = true;
      listenAddress = "127.0.0.1:9428";
    };
    services.vmalert.instances.metrics = {
      enable = true;
      settings = {
        "datasource.url" = "http://127.0.0.1:8428";
        httpListenAddr = "127.0.0.1:8880";
        "notifier.blackhole" = true;
        "evaluationInterval" = "5s";
      };
      rules.groups = [
        {
          name = "test";
          rules = [
            {
              alert = "AgentReadTest";
              expr = "vector(1)";
            }
          ];
        }
      ];
    };

    services.agentRead = {
      enable = true;
      authorizedKeys = [ keys.snakeOilPublicKey ];
      from = [ "127.0.0.1" ];
      metrics.url = "http://127.0.0.1:8428";
      alerts.urls.metrics = "http://127.0.0.1:8880";
      logs = {
        url = "http://127.0.0.1:9428";
        hosts = [ "testhost" ];
        units = [
          "allowed.service"
          "glob-*.service"
        ];
      };
      queryMaxBytes = 64;
    };
  };

  testScript = ''
    machine.wait_for_unit("sshd.service")
    machine.wait_for_unit("victoriametrics.service")
    machine.wait_for_unit("victorialogs.service")
    machine.wait_for_unit("vmalert-metrics.service")
    machine.wait_for_open_port(22)
    machine.wait_for_open_port(8428)
    machine.wait_for_open_port(9428)
    machine.wait_for_open_port(8880)

    machine.succeed(
      "install -m 600 ${keys.snakeOilPrivateKey} /root/key",
      "printf 'Host *\\n  IdentityFile /root/key\\n  IdentitiesOnly yes\\n  StrictHostKeyChecking no\\n  UserKnownHostsFile /dev/null\\n  BatchMode yes\\n  User agent-read\\n' > /root/.ssh-config",
    )
    ssh = "ssh -F /root/.ssh-config 127.0.0.1"

    # Test data: one series, one line in an allowed unit, one in a refused one.
    machine.succeed(
      "curl -fsS -d 'agent_read_test{x=\"1\"} 42' http://127.0.0.1:8428/api/v1/import/prometheus",
      "curl -fsS -H 'Content-Type: application/stream+json' "
      + "'http://127.0.0.1:9428/insert/jsonline?_stream_fields=host,_SYSTEMD_UNIT&_msg_field=message' "
      + "--data-binary $'{\"host\":\"testhost\",\"_SYSTEMD_UNIT\":\"allowed.service\",\"message\":\"hello agent\",\"level\":\"info\"}\\n"
      + "{\"host\":\"testhost\",\"_SYSTEMD_UNIT\":\"glob-one.service\",\"message\":\"hello glob\"}\\n"
      + "{\"host\":\"testhost\",\"_SYSTEMD_UNIT\":\"secret.service\",\"message\":\"TOPSECRET\"}\\n"
      # systemd's own lines: about an allowed unit, and about a refused one.
      + "{\"host\":\"testhost\",\"_SYSTEMD_UNIT\":\"init.scope\",\"UNIT\":\"allowed.service\",\"message\":\"Finished allowed\"}\\n"
      + "{\"host\":\"testhost\",\"_SYSTEMD_UNIT\":\"init.scope\",\"UNIT\":\"secret.service\",\"message\":\"Failed SECRETUNIT\"}\\n'",
    )

    with subtest("query and query_range"):
        machine.wait_until_succeeds(f"echo 'agent_read_test' | {ssh} query | grep -F '\"42\"'", timeout=60)
        machine.succeed(f"echo 'agent_read_test' | {ssh} query_range 10m 1m | grep -F '\"resultType\":\"matrix\"'")

    with subtest("alerts"):
        machine.wait_until_succeeds(f"{ssh} alerts | grep -F AgentReadTest", timeout=60)

    with subtest("journal: allowlisted units only"):
        machine.wait_until_succeeds(f"{ssh} journal testhost allowed.service | grep -F 'hello agent'", timeout=60)
        machine.succeed(f"{ssh} journal testhost glob-one.service | grep -F 'hello glob'")
        # systemd's messages about the unit come along, those about others not.
        out = machine.succeed(f"{ssh} journal testhost allowed.service")
        assert "Finished allowed" in out and "SECRETUNIT" not in out, out
        out = machine.fail(f"{ssh} journal testhost secret.service 2>&1")
        assert "unit not allowed" in out and "TOPSECRET" not in out, out
        out = machine.fail(f"{ssh} journal otherhost allowed.service 2>&1")
        assert "host not allowed" in out, out

    with subtest("refused requests"):
        out = machine.fail(f"echo up | {ssh} query_range 1h \"'1m;id'\" 2>&1")
        assert "invalid argument" in out, out
        out = machine.fail(f"{ssh} journal testhost '\"allowed.service\\\" or *\"' 2>&1")
        assert "invalid argument" in out, out
        out = machine.fail(f"yes x | head -c 200 | {ssh} query 2>&1")
        assert "longer than 64 bytes" in out, out
        out = machine.fail(f"{ssh} query </dev/null 2>&1")
        assert "empty expression" in out, out
        out = machine.fail(f"{ssh} 'api/v1/admin/tsdb/delete_series' 2>&1")
        assert "not allowed" in out, out
        out = machine.fail(f"{ssh} bash 2>&1")
        assert "not allowed" in out, out
        out = machine.fail(f"{ssh} </dev/null 2>&1")
        assert "not allowed" in out, out
        # The series is still there: nothing above deleted it.
        machine.succeed(f"echo 'agent_read_test' | {ssh} query | grep -F '\"42\"'")

    with subtest("no forwarding, from= holds"):
        # The local end of -L opens on the client either way; sshd's refusal
        # shows when a connection goes through it.
        machine.succeed(
          "ssh -F /root/.ssh-config -f -N -L 18428:127.0.0.1:8428 127.0.0.1"
        )
        machine.wait_for_open_port(18428)
        machine.fail("curl -fsS --max-time 5 'http://127.0.0.1:18428/api/v1/query?query=up'")
        machine.fail("ssh -F /root/.ssh-config ::1 alerts")
  '';
}
