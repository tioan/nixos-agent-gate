# The forced commands of agent-read and agent-test (their `package`
# options), run without a VM and without the tools they would call: curl,
# logger, flock, ssh, podman, systemctl, nix-daemon ... are stubs that write
# their command line to a log. What the tests prove:
#  - every refused request ends with exit 64 and a reason, and none of them
#    reaches a tool (curl, podman, ssh, nix-daemon, systemd-run);
#  - every accepted request reaches exactly the tool call it should, with
#    the arguments it should (URL, form values, container name, SSH target).
# The stubs only record; what the real tools do is the VM tests' job.
# Run with `nix build .#checks.x86_64-linux.dispatcher`.
{ pkgs, nixpkgs }:
let
  inherit (pkgs) lib;

  # A package whose binaries log "<name> [arg] [arg] ..." to $STUB_LOG and
  # then run `body` (shell, with the arguments).
  stub =
    name: bins:
    pkgs.runCommand "stub-${name}" { } ''
      mkdir -p $out/bin
      ${lib.concatStrings (
        lib.mapAttrsToList (bin: body: ''
          cat > $out/bin/${bin} <<'EOF'
          #!${pkgs.runtimeShell}
          {
            printf '%s' ${bin}
            for a in "$@"; do printf ' [%s]' "$a"; done
            echo
          } >>"$STUB_LOG"
          ${body}
          EOF
          chmod +x $out/bin/${bin}
        '') bins
      )}
    '';

  stubs = {
    # stdin ends up in the log, too (the expression goes through curl's stdin).
    curl = stub "curl" {
      curl = ''
        printf 'stdin: %s\n' "$(cat)" >>"$STUB_LOG"
        echo '{"status":"ok"}'
      '';
    };
    util-linux = stub "util-linux" {
      logger = "true";
      flock = "true";
    };
    openssh = stub "openssh" {
      ssh = "echo 26.11-stub";
      ssh-keygen = "exit 1";
    };
    nix = stub "nix" {
      nix-daemon = "echo daemon-stub";
      # Valid only when the test says so.
      nix-store = ''[ "''${STUB_STORE_VALID:-}" = 1 ]'';
    };
    podman = stub "podman" {
      podman = ''
        case "$1" in
          inspect) echo exited ;;
          logs) echo "log line" ;;
        esac
      '';
    };
    systemd = stub "systemd" {
      systemctl = ''
        if [ "''${STUB_ACTIVE:-}" = 1 ]; then echo active; else echo inactive; exit 3; fi
      '';
      systemd-run = "true";
    };
  };

  host = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      ../modules/agent-read.nix
      ../modules/agent-test.nix
      (
        { lib, ... }:
        {
          # Not an overlay: that would rebuild everything that depends on
          # curl or util-linux. The module's `pkgs` argument itself.
          _module.args.pkgs = lib.mkForce (
            pkgs
            // {
              inherit (stubs) curl util-linux openssh;
            }
          );
          nix.package = lib.mkForce stubs.nix;
          # The podman module calls .override on its package.
          virtualisation.podman.package = lib.mkForce (stubs.podman // { override = _: stubs.podman; });
          systemd.package = lib.mkForce stubs.systemd;
          system.stateVersion = "26.05";
          services.agentRead = {
            enable = true;
            authorizedKeys = [ "ssh-ed25519 AAAA test" ];
            metrics.url = "http://metrics.test:8428";
            alerts.urls.metrics = "http://alerts.test:8880";
            logs = {
              url = "http://logs.test:9428";
              hosts = [ "web1" ];
              units = [
                "nixos-upgrade.service"
                "restic-backups-*.service"
              ];
            };
            queryMaxBytes = 16;
          };
          services.agentTest = {
            enable = true;
            authorizedKeys = [ "ssh-ed25519 AAAA test" ];
          };
          networking.nftables.enable = true;
        }
      )
    ];
  };
  inherit (host) config;
in
pkgs.runCommand "dispatcher"
  {
    reader = config.services.agentRead.package;
    tester = config.services.agentTest.package;
  }
  ''
    export STUB_LOG=$PWD/stub.log
    export HOME=$PWD
    mkdir -p scratch/home/vms/demo
    echo demo-host >scratch/home/vms/demo/host
    echo 2222 >scratch/home/vms/demo/port

    # agent-test keeps everything under /var/lib/agent-test: here, a directory
    # of its own.
    sed "s|/var/lib/agent-test|$PWD/scratch|g" $tester/bin/agent-test >agent-test
    cp $reader/bin/agent-read agent-read
    chmod +x agent-test agent-read

    fail() {
      echo "FAIL: $*" >&2
      echo "--- output:" >&2
      printf '%s\n' "$answer" >&2
      echo "--- stub log:" >&2
      cat stub.log >&2
      exit 1
    }

    # run <script> <request line> [stdin]: rc, answer and stub.log.
    run() {
      : >stub.log
      printf '%s' "''${3:-}" >stdin
      if answer=$(SSH_ORIGINAL_COMMAND="$2" ./$1 <stdin 2>&1); then rc=0; else rc=$?; fi
    }
    # No tool that does anything was called: logger, and the read-only
    # questions nix-store --check-validity and systemctl is-active, only.
    untouched() {
      if grep -vE '^(logger|stdin:|nix-store |systemctl )' stub.log | grep -q .; then
        fail "a tool was called for a refused request"
      fi
    }
    refused() {
      run "$1" "$2" "''${4:-}"
      [ "$rc" -eq 64 ] || fail "$2: want exit 64, got $rc"
      case "$answer" in *"$3"*) ;; *) fail "$2: want '$3' in the answer" ;; esac
      untouched
    }
    # ok <script> <request line> <text in the answer> [stdin]
    ok() {
      run "$1" "$2" "''${4:-}"
      [ "$rc" -eq 0 ] || fail "$2: want exit 0, got $rc"
      case "$answer" in *"$3"*) ;; *) fail "$2: want '$3' in the answer" ;; esac
    }
    # logged <text>: the stub log has the text.
    logged() {
      grep -qF -- "$1" stub.log || fail "stub log lacks: $1"
    }
    notlogged() {
      if grep -qF -- "$1" stub.log; then fail "stub log has: $1"; fi
    }

    ref=registry.test/team/app@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    storepath=/nix/store/0123456789abcdfghijklmnpqrsvwxyz-vm

    ### agent-read: refused
    refused agent-read "" "not allowed"
    refused agent-read "bogus" "not allowed: bogus"
    refused agent-read "rm -rf" "invalid argument" # first word is the command: not allowed
    refused agent-read "query a;b" "invalid argument" up
    refused agent-read 'query $(id)' "invalid argument" up
    refused agent-read "query ../x" "invalid argument" up
    refused agent-read "query extra" "usage: query" up
    refused agent-read "query" "empty expression"
    refused agent-read "query" "longer than 16 bytes" 12345678901234567
    refused agent-read "query_range 6h" "usage: query_range" up
    refused agent-read "query_range 6x 1m" "invalid duration" up
    refused agent-read "query_range 7d 1s" "more than 11000 points" up
    refused agent-read "query_range 0h 1m" "invalid duration" up
    refused agent-read "alerts extra" "usage: alerts"
    refused agent-read "journal web1" "usage: journal"
    refused agent-read "journal web1 sshd.service" "unit not allowed"
    refused agent-read "journal db9 nixos-upgrade.service" "host not allowed"
    refused agent-read "journal web1 nixos-upgrade.service/x" "invalid argument"
    refused agent-read "journal web1 nixos-upgrade.service;id" "invalid argument"
    # The request is logged even when it is refused.
    logged "logger [-t] [agent-read] [--] [request: journal web1 nixos-upgrade.service;id]"

    ### agent-read: accepted
    ok agent-read "query" '"status":"ok"' "up == 0"
    logged "curl [--silent] [--show-error] [--fail-with-body] [--get] [--max-time] [30] [--data-urlencode] [query@-] [--] [http://metrics.test:8428/api/v1/query]"
    logged "stdin: up == 0"
    ok agent-read "query_range 6h 30s" '"status":"ok"' "up"
    logged "[http://metrics.test:8428/api/v1/query_range]"
    logged "[step=30]"
    logged "stdin: up"
    ok agent-read "alerts" "# metrics" ""
    logged "[http://alerts.test:8880/api/v1/alerts]"
    ok agent-read "journal web1 nixos-upgrade.service" '"status":"ok"' ""
    logged "[http://logs.test:9428/select/logsql/query]"
    logged '_SYSTEMD_UNIT in ("nixos-upgrade.service","init.scope")'
    logged 'host="web1"'
    # A glob of the allowlist.
    ok agent-read "journal web1 restic-backups-main.service" '"status":"ok"' ""
    logged '"restic-backups-main.service"'

    ### agent-test: refused
    refused agent-test "" "not allowed"
    refused agent-test "bogus" "not allowed: bogus"
    refused agent-test "selftest;id" "not allowed"
    refused agent-test "nix-daemon" "not allowed: nix-daemon"
    refused agent-test "nix-daemon --stdio --x" "invalid argument"
    refused agent-test "ctest" "missing argument"
    refused agent-test "ctest nginx" "image must be"
    refused agent-test "ctest registry.test/app:latest" "image must be"
    refused agent-test "ctest Registry.test/app@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" "image must be"
    refused agent-test "ctest $ref 99999" "invalid port"
    refused agent-test "ctest $ref 0" "invalid port"
    refused agent-test "ctest $ref 8080 ../x" "invalid argument"
    refused agent-test "ctest $ref 8080 a;b" "invalid argument"
    refused agent-test 'ctest $(id)' "invalid argument"
    refused agent-test "vm-start demo2 h /etc/passwd" "not a store path"
    refused agent-test "vm-start demo2 h /nix/store/short-vm" "not a store path"
    refused agent-test "vm-start demo2 h $storepath/../x" "not a store path"
    refused agent-test "vm-start Bad h $storepath" "invalid VM id"
    refused agent-test "vm-start list h $storepath" "invalid VM id"
    refused agent-test "vm-start demo2 h $storepath" "not in the store"
    STUB_STORE_VALID=1 refused agent-test "vm-start demo2 h $storepath" "no bin/run-h-vm"
    refused agent-test "vm-stop nosuch" "no such VM"
    refused agent-test "vm nosuch version" "no such VM"
    refused agent-test "vm demo bogus" "unknown query"
    refused agent-test "vm demo active" "missing argument"
    refused agent-test "vm demo active a;b" "invalid argument"
    refused agent-test "vm demo http 99999" "invalid port"
    refused agent-test "vm demo http 8080 ../x" "invalid argument"
    # A VM that is not running is not asked.
    refused agent-test "vm demo version" "not running: demo"
    logged "systemctl [--user] [is-active] [-q] [agent-vm-demo.service]"

    ### agent-test: accepted
    ok agent-test "selftest" "agent-test ok"
    ok agent-test "nix-daemon --stdio" "daemon-stub"
    logged "nix-daemon [--stdio]"
    ok agent-test "vm-list" "demo demo-host 127.0.0.1:2222 inactive"
    STUB_ACTIVE=1 ok agent-test "vm demo version" "26.11-stub"
    logged "ssh [-q] [-i] [$PWD/scratch/home/vms/demo/id] [-p] [2222]"
    logged "[root@127.0.0.1] [nixos-version]"
    STUB_ACTIVE=1 ok agent-test "vm demo journal app.service" "26.11-stub"
    logged "[journalctl --no-pager -o short-iso -n 200 -u app.service]"
    STUB_ACTIVE=1 ok agent-test "vm demo http 8080 health ready" "26.11-stub"
    logged "http://127.0.0.1:8080/health/ready"
    STUB_ACTIVE=1 ok agent-test "vm demo container web" "26.11-stub"
    logged "[systemctl is-active -- container@web.service]"

    # A container test: pulled by digest, run under a fixed name, removed.
    ok agent-test "ctest $ref" "state: exited"
    logged "podman [pull] [-q] [$ref]"
    logged "podman [run] [-d] [--name] [agent-ctest] [--pull] [never] [$ref]"
    logged "podman [rm] [-f] [-i] [-t] [5] [agent-ctest]"
    ok agent-test "ctest $ref 8080 health" "GET /health (container port 8080)"
    logged "[-p] [127.0.0.1:40000:8080]"

    touch $out
  ''
