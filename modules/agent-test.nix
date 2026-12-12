# Reusable module: an SSH user on which an AI agent may run tests - NixOS VM
# tests as an untrusted Nix client, OCI images as rootless Podman smoke
# tests, and throwaway VMs of your own hosts. One user, one forced
# command, a fixed list of requests; no shell, no sudo.
#
# The key line is `restrict,command="<agent-test>"` (no pty, no forwarding),
# optionally with `from=`. Whatever the client asks for arrives in
# SSH_ORIGINAL_COMMAND, and agent-test decides:
#
#   nix-daemon --stdio            the remote end of `nix ... --store
#                                 ssh-ng://<this user>`: builds run in the
#                                 host's nix-daemon as an UNTRUSTED client
#                                 (no own substituters, no unsigned paths
#                                 except content-addressed ones such as .drv
#                                 files and sources)
#   ctest <image>@sha256:<d> [port [segment ...]]
#                                 pull the image by digest, run it rootless,
#                                 wait for it, GET http://127.0.0.1:<port>/
#                                 <segment>/... in the container, print the
#                                 state, the HTTP status and the newest log
#                                 lines, remove it again
#   vm-start <id> <host> <path>   boot <path>/bin/run-<host>-vm (a store
#                                 path: the `system.build.vm` of a
#                                 configuration with the agent-vm module)
#                                 in a user unit that stops after
#                                 maxRuntime
#   vm-stop <id>, vm-list
#   vm <id> version|failed|active <unit>|container <name>|journal <unit>
#        |http <port> [segment ...]|console
#                                 questions to a running VM, through SSH on
#                                 its loopback forward with the VM's own
#                                 throwaway key
#   status, clean, selftest
#
# What keeps it in bounds, besides the word checks:
#   - everything of the user runs in its user slice (user-<uid>.slice):
#     CPU and memory caps for the SSH sessions, the containers and the VMs;
#     the nix-daemon gets the same caps (builds run there, not as the user);
#   - its home, the Podman storage and the VM disks live on a loop-mounted
#     ext4 image of scratchSize - the scratch cannot fill the host's disks;
#   - outgoing traffic of the user (and so of pasta and QEMU's user network,
#     which carry the containers' and VMs' packets) reaches the internet
#     only: no private, CGNAT, link-local or multicast range, none of the
#     host's own addresses, no IPv6, and on loopback only DNS (the resolved
#     stub) and the forward ports below;
#   - the same rules hold for the nix-daemon's build users (group nixbld):
#     a fixed-output derivation runs in the host's network, and its hash is
#     checked only after the build - by then a wrong-hash derivation sent
#     over ssh-ng would already have reached the LAN or a VPN. This also
#     covers the host's own fixed-output builds, which fetch from the
#     internet only;
#   - hiddenPaths get an ACL entry for the user without any rights and lose
#     the rights of "other": rootless Podman maps the user's subordinate
#     uids (setuid newuidmap), and code running as the user can act as
#     one of them; no ACL names those 65536 uids, so they count as "other".
# Whoever holds the key can run any code as this user (that is what running
# an image or a VM means) and any sandboxed build.
#
# Every request is logged to the journal (tag agent-test).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.agentTest;
  uid = toString cfg.uid;
  ports = cfg.ports;
  ctestPort = toString ports.first;
  vmPortFirst = ports.first + 1;
  portRange = "${toString ports.first}-${toString (ports.first + cfg.maxVms)}";
  scratch = "/var/lib/${cfg.user}";
  image = "/var/lib/${cfg.user}.img";

  script = pkgs.writeShellApplication {
    name = "agent-test";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gnugrep
      pkgs.openssh
      pkgs.util-linux # logger, flock
      config.nix.package
      config.virtualisation.podman.package
      config.systemd.package
    ];
    text = ''
      # die() in a $(...) must end the script, not only the subshell
      # (urlpath() -> word()).
      shopt -s inherit_errexit
      die() {
        echo "agent-test: $*" >&2
        exit 64
      }
      logger -t agent-test -- "request: ''${SSH_ORIGINAL_COMMAND:-}"
      # The one request that is not a word list: ssh-ng's remote program,
      # word for word.
      if [[ ''${SSH_ORIGINAL_COMMAND:-} == "nix-daemon --stdio" ]]; then
        # Shared lock: several Nix sessions may run side by side (a build can
        # open more than one), a container test excludes them all.
        exec 9>"${scratch}/run.lock"
        flock -s -n 9 || die "busy: a container test is running"
        exec timeout --kill-after=30 ${toString cfg.maxRuntime} nix-daemon --stdio
      fi
      read -r -a args <<<"''${SSH_ORIGINAL_COMMAND:-}"
      cmd="''${args[0]:-}"
      # A coarse check first: no quote, space, $, ;, |, & or the like in
      # any word (a leading / for vm-start's store path). Each command
      # checks its own arguments exactly below.
      for word in "''${args[@]:1}"; do
        [[ $word =~ ^[A-Za-z0-9/][A-Za-z0-9._@:/-]*$ ]] || die "invalid argument"
      done
      arg() {
        [[ ''${#args[@]} -gt $1 ]] || die "missing argument"
        printf '%s' "''${args[$1]}"
      }
      # A plain word, as the agent gate passes them.
      word() {
        local w
        w=$(arg "$1")
        [[ $w =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid argument"
        printf '%s' "$w"
      }
      port() {
        local p
        p=$(arg "$1")
        if ! [[ $p =~ ^[1-9][0-9]{0,4}$ ]] || ((p > 65535)); then
          die "invalid port: $p"
        fi
        printf '%s' "$p"
      }
      # Arguments from number $1 on as a URL path: /a/b/c.
      urlpath() {
        local i p=""
        for ((i = $1; i < ''${#args[@]}; i++)); do
          p+="/$(word "$i")"
        done
        printf '%s' "''${p:-/}"
      }
      vmid() {
        local id
        id=$(arg "$1")
        [[ $id =~ ^[a-z0-9][a-z0-9-]{0,15}$ ]] || die "invalid VM id: $id (a-z, 0-9, -, at most 16)"
        case "$id" in
          start | stop | list) die "invalid VM id: $id" ;;
        esac
        printf '%s' "$id"
      }
      cap() {
        head -c ${toString cfg.outputMaxBytes}
      }
      export HOME="${scratch}/home"
      # Per-user state under the scratch, whatever sshd's environment says
      # (an empty or relative XDG_* value would count as unset anyway).
      export XDG_CONFIG_HOME="$HOME/.config"
      export XDG_CACHE_HOME="$HOME/.cache"
      export XDG_DATA_HOME="$HOME/.local/share"
      export XDG_STATE_HOME="$HOME/.local/state"
      XDG_RUNTIME_DIR="/run/user/$(id -u)"
      export XDG_RUNTIME_DIR
      export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
      vms="${scratch}/home/vms"
      cd "$HOME"
      vm_running() {
        systemctl --user is-active -q "agent-vm-$1.service"
      }
      vm_list() {
        local d id
        for d in "$vms"/*/; do
          [[ -d $d ]] || continue
          id=$(basename "$d")
          printf '%s %s 127.0.0.1:%s %s\n' "$id" "$(cat "$d/host" 2>/dev/null)" \
            "$(cat "$d/port" 2>/dev/null)" "$(systemctl --user is-active "agent-vm-$id.service" || true)"
        done
      }
      vm_stop() {
        systemctl --user stop "agent-vm-$1.service" 2>/dev/null || true
        systemctl --user reset-failed "agent-vm-$1.service" 2>/dev/null || true
        rm -rf "''${vms:?}/$1"
      }
      vmssh() {
        local d=$vms/$1
        shift
        ssh -q -i "$d/id" -p "$(cat "$d/port")" -o BatchMode=yes -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 root@127.0.0.1 "$@"
      }
      case "$cmd" in
        selftest)
          echo "agent-test ok"
          ;;
        ctest)
          ref=$(arg 1)
          [[ $ref =~ ^[a-z0-9][a-z0-9.-]*(:[0-9]{1,5})?(/[a-z0-9][a-z0-9._-]*)+@sha256:[0-9a-f]{64}$ ]] ||
            die "image must be <registry>/<name>@sha256:<digest>"
          cport=""
          if [[ ''${#args[@]} -gt 2 ]]; then
            cport=$(port 2)
          fi
          path=$(urlpath 3)
          exec 9>"${scratch}/run.lock"
          flock -x -n 9 || die "busy: another test is running"
          name=agent-ctest
          cleanup() {
            podman rm -f -i -t 5 "$name" >/dev/null 2>&1 || true
          }
          trap cleanup EXIT
          cleanup
          echo "pull $ref"
          timeout ${toString cfg.ctest.pullTimeout} podman pull -q "$ref" >/dev/null
          publish=()
          if [[ -n $cport ]]; then
            publish=(-p "127.0.0.1:${ctestPort}:$cport")
          fi
          podman run -d --name "$name" --pull never "''${publish[@]}" "$ref" >/dev/null
          code=000
          deadline=$((SECONDS + ${toString cfg.ctest.wait}))
          while ((SECONDS < deadline)); do
            [[ $(podman inspect -f '{{.State.Status}}' "$name") == running ]] || break
            if [[ -n $cport ]]; then
              code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:${ctestPort}$path" || true)
              [[ $code != 000 ]] && break
            fi
            sleep 2
          done
          echo "state: $(podman inspect -f '{{.State.Status}} exit={{.State.ExitCode}}' "$name")"
          if [[ -n $cport ]]; then
            echo "http: $code GET $path (container port $cport)"
          fi
          echo "--- newest ${toString cfg.ctest.logLines} log lines"
          podman logs --tail ${toString cfg.ctest.logLines} "$name" 2>&1 | cap
          ;;
        vm-start)
          id=$(vmid 1)
          host=$(word 2)
          path=$(arg 3)
          [[ $path =~ ^/nix/store/[0-9a-z]{32}-[A-Za-z0-9._+-]+$ ]] || die "not a store path: $path"
          nix-store --check-validity "$path" 2>/dev/null || die "not in the store: $path"
          run="$path/bin/run-$host-vm"
          [[ -x $run ]] || die "no bin/run-$host-vm in $path"
          vm_running "$id" && die "already running: $id"
          used=()
          for d in "$vms"/*/; do
            [[ -d $d ]] || continue
            vm_running "$(basename "$d")" && used+=("$(cat "$d/port")")
          done
          [[ ''${#used[@]} -lt ${toString cfg.maxVms} ]] || die "at most ${toString cfg.maxVms} VMs at a time (vm-list, vm-stop)"
          vport=""
          for ((p = ${toString vmPortFirst}; p < ${toString (vmPortFirst + cfg.maxVms)}; p++)); do
            case " ''${used[*]} " in
              *" $p "*) ;;
              *)
                vport=$p
                break
                ;;
            esac
          done
          vm_stop "$id"
          d="$vms/$id"
          mkdir -p "$d/tmp"
          ssh-keygen -q -t ed25519 -N "" -C "agent-vm-$id" -f "$d/id"
          echo "$host" >"$d/host"
          echo "$vport" >"$d/port"
          systemd-run --user --quiet --unit "agent-vm-$id" \
            -p RuntimeMaxSec=${toString cfg.vm.maxRuntime} -p MemoryMax=${cfg.vm.memoryMax} \
            -p StandardOutput="truncate:$d/console.log" -p StandardError="append:$d/console.log" \
            --working-directory="$d" --setenv TMPDIR="$d/tmp" --setenv NIX_DISK_IMAGE="$d/disk.qcow2" \
            --setenv QEMU_NET_OPTS="hostfwd=tcp:127.0.0.1:$vport-:22" \
            --setenv QEMU_KERNEL_PARAMS="agent_vm_key=$(cut -d' ' -f2 "$d/id.pub")" \
            "$run"
          echo "started $id ($host), SSH forward 127.0.0.1:$vport, stops by itself after ${toString cfg.vm.maxRuntime} s"
          ;;
        vm-stop)
          id=$(vmid 1)
          [[ -d $vms/$id ]] || die "no such VM: $id"
          vm_stop "$id"
          echo "stopped $id"
          ;;
        vm-list)
          vm_list
          ;;
        vm)
          id=$(vmid 1)
          [[ -f $vms/$id/port ]] || die "no such VM: $id"
          case "$(arg 2)" in
            console)
              tail -n ${toString cfg.vm.consoleLines} "$vms/$id/console.log" | cap
              exit 0
              ;;
            version) remote="nixos-version" ;;
            failed) remote="systemctl --failed --no-legend" ;;
            active) remote="systemctl is-active -- $(word 3)" ;;
            container) remote="systemctl is-active -- container@$(word 3).service" ;;
            journal) remote="journalctl --no-pager -o short-iso -n ${toString cfg.vm.journalLines} -u $(word 3)" ;;
            http)
              remote="curl -sS -o /tmp/agent-vm-body -w 'http: %{http_code}\n' --max-time 10 http://127.0.0.1:$(port 3)$(urlpath 4); head -c ${toString cfg.outputMaxBytes} /tmp/agent-vm-body"
              ;;
            *) die "unknown query" ;;
          esac
          vm_running "$id" || die "not running: $id (vm-list)"
          vmssh "$id" "$remote" | cap
          ;;
        status)
          if flock -x -n "${scratch}/run.lock" true; then echo "lock: free"; else echo "lock: held"; fi
          echo "--- VMs"
          vm_list
          echo "--- containers"
          podman ps -a --format '{{.Names}} {{.Image}} {{.Status}}'
          echo "--- scratch"
          df -h --output=used,avail,pcent "${scratch}" | tail -n 1
          ;;
        clean)
          exec 9>"${scratch}/run.lock"
          flock -x -n 9 || die "busy: a test is running"
          for d in "$vms"/*/; do
            [[ -d $d ]] && vm_stop "$(basename "$d")"
          done
          podman rm -a -f -t 5 >/dev/null 2>&1 || true
          podman system reset --force >/dev/null 2>&1 || true
          echo "cleaned: $(df -h --output=used "${scratch}" | tail -n 1 | tr -d ' ') used"
          ;;
        *)
          die "not allowed: $cmd"
          ;;
      esac
    '';
  };

  fromOption = lib.optionalString (cfg.from != [ ]) '',from="${lib.concatStringsSep "," cfg.from}"'';
in
{
  options.services.agentTest = {
    enable = lib.mkEnableOption "an SSH user an agent runs VM tests, container smoke tests and throwaway VMs on";

    user = lib.mkOption {
      type = lib.types.str;
      default = "agent-test";
      description = "Name of the system user the key logs in as.";
    };

    uid = lib.mkOption {
      type = lib.types.int;
      default = 2020;
      description = "Fixed uid: the user slice and the nftables rules name it.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = script;
      defaultText = lib.literalMD "the forced command (`bin/agent-test`)";
      description = ''
        The script the key line runs, read-only. Tests run it without a VM
        (`SSH_ORIGINAL_COMMAND=... <package>/bin/agent-test`).
      '';
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.singleLineStr;
      default = [ ];
      description = ''
        Public keys allowed to log in. Each is written with
        `restrict,command="<agent-test>"` (and `from=`) in front.
      '';
    };

    from = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-fA-F.:/*?]+");
      default = [ ];
      example = [ "10.203.0.0/22" ];
      description = "Source address patterns for the key's `from=` option. Empty: no `from=`.";
    };

    cpuQuota = lib.mkOption {
      type = lib.types.strMatching "[1-9][0-9]*%";
      default = "800%";
      description = "CPUQuota of the user slice and of the nix-daemon (100% = one thread).";
    };

    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "24G";
      description = "MemoryMax of the user slice and of the nix-daemon.";
    };

    scratchSize = lib.mkOption {
      type = lib.types.strMatching "[1-9][0-9]*[MG]";
      default = "100G";
      description = ''
        Size of the sparse ext4 image mounted on /var/lib/<user>: home,
        Podman storage, VM disks. Read when the image is created; a new size
        needs `clean`, then removing the image by hand.
      '';
    };

    maxRuntime = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3600;
      description = "Seconds one Nix session (a VM test build) may take.";
    };

    maxVms = lib.mkOption {
      type = lib.types.ints.between 1 8;
      default = 2;
      description = "VMs running at the same time.";
    };

    ports.first = lib.mkOption {
      type = lib.types.port;
      default = 40000;
      description = ''
        First loopback port of the user: the container test's forward; the
        VMs' SSH forwards follow (first + 1 ... first + maxVms).
      '';
    };

    allowLoopbackPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      description = "Further loopback TCP ports the user may reach (tests: a local registry).";
    };

    hiddenPaths = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      example = [ "/data" ];
      description = ''
        Paths the user gets no rights on: an ACL entry `u:<user>:---` and
        `o::---`. The second part matters: code running as the user can act
        as one of its subordinate uids (rootless Podman, `newuidmap`), which
        no ACL entry names, so they get the rights of "other". Other users
        therefore lose access to these paths unless they own them, are in
        their group or have an ACL entry. Applied to the path itself (a
        directory hides its content); set by systemd-tmpfiles.
      '';
    };

    denyAddresses = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9]{1,3}(\\.[0-9]{1,3}){3}(/[0-9]{1,2})?");
      default = [ ];
      example = [
        "198.51.100.7"
        "198.51.100.0/28"
      ];
      description = ''
        IPv4 addresses or ranges the user and the build users may not reach,
        on top of the private ranges. Use it for the host's own public
        address and the network's: a router that does NAT reflection
        (hairpin) sends a connection to the public address back into the LAN.
      '';
    };

    allowAllNixUsers = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        The module sets `nix.settings.allowed-users = [ "<user>" ]`. That
        replaces the NixOS default `[ "*" ]`, so on a host without a list
        of its own every other non-trusted user loses access to the
        nix-daemon. Set this to add `"*"` again. (A host that defines its
        own `allowed-users` has its entries merged with the module's and
        needs nothing.)
      '';
    };

    outputMaxBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 262144;
      description = "Each answer is cut after this many bytes.";
    };

    ctest = {
      wait = lib.mkOption {
        type = lib.types.ints.between 1 1800;
        default = 120;
        description = "Seconds a container test waits for an HTTP answer (without a port: how long it lets the container run).";
      };
      pullTimeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 900;
        description = "Seconds `podman pull` may take.";
      };
      logLines = lib.mkOption {
        type = lib.types.ints.between 1 5000;
        default = 200;
        description = "Newest log lines a container test prints.";
      };
    };

    vm = {
      maxRuntime = lib.mkOption {
        type = lib.types.ints.positive;
        default = 7200;
        description = "Seconds after which a VM stops by itself (RuntimeMaxSec).";
      };
      memoryMax = lib.mkOption {
        type = lib.types.str;
        default = "10G";
        description = "MemoryMax of one VM's unit (QEMU and its guest RAM).";
      };
      journalLines = lib.mkOption {
        type = lib.types.ints.between 1 5000;
        default = 200;
        description = "Lines `vm <id> journal <unit>` returns.";
      };
      consoleLines = lib.mkOption {
        type = lib.types.ints.between 1 5000;
        default = 200;
        description = "Lines `vm <id> console` returns.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.authorizedKeys != [ ];
        message = "services.agentTest: no authorizedKeys - nobody could log in";
      }
      {
        assertion = config.networking.nftables.enable;
        message = "services.agentTest: the network rules need networking.nftables.enable";
      }
      {
        # With auto-allocate-uids the builds run under uids and gids from an
        # automatic range, not as nixbld: the build-user rule would match
        # nothing and a fixed-output build would reach the LAN.
        assertion = (config.nix.settings."auto-allocate-uids" or false) != true;
        message = "services.agentTest: nix.settings.auto-allocate-uids must be off - the build-user network rule matches the group nixbld only";
      }
      {
        assertion = (config.nix.settings."build-users-group" or "nixbld") == "nixbld";
        message = "services.agentTest: nix.settings.build-users-group must be nixbld - the network rule matches that group";
      }
    ];

    users.groups.${cfg.user} = { };
    users.users.${cfg.user} = {
      inherit (cfg) uid;
      isSystemUser = true;
      group = cfg.user;
      # QEMU with KVM for the VMs.
      extraGroups = [ "kvm" ];
      description = "agent tests - VM tests, containers, VMs (nixos-agent-gate agent-test)";
      home = "${scratch}/home";
      # sshd runs the forced command through the login shell.
      useDefaultShell = true;
      # The user manager runs without a session: the VMs' units, rootless
      # Podman's cgroups.
      linger = true;
      # Rootless Podman; far from the ranges NixOS gives normal users.
      subUidRanges = [
        {
          startUid = 1000000;
          count = 65536;
        }
      ];
      subGidRanges = [
        {
          startGid = 1000000;
          count = 65536;
        }
      ];
      openssh.authorizedKeys.keys = map (
        key: ''restrict${fromOption},command="${script}/bin/agent-test" ${key}''
      ) cfg.authorizedKeys;
    };

    virtualisation.podman.enable = true;

    # The scratch: a sparse image, so a full scratch is the user's problem,
    # not the host's. No copy-on-write for the image on btrfs (chattr +C
    # works on an empty file only).
    systemd.services."${cfg.user}-scratch" = {
      description = "Scratch image of ${cfg.user}";
      unitConfig.ConditionPathExists = "!${image}";
      serviceConfig.Type = "oneshot";
      path = [
        pkgs.coreutils
        pkgs.e2fsprogs
      ];
      script = ''
        touch ${image}.new
        chattr +C ${image}.new 2>/dev/null || true
        truncate -s ${cfg.scratchSize} ${image}.new
        mkfs.ext4 -q -F -m 0 ${image}.new
        mv ${image}.new ${image}
      '';
    };
    systemd.mounts = [
      {
        what = image;
        where = scratch;
        type = "ext4";
        options = "loop,nosuid,nodev";
        # Not part of local-fs.target: the image is made by a normal
        # service (after basic.target), which would be an ordering cycle
        # and systemd breaks those by dropping some job (tmpfiles-setup,
        # seen in the VM test).
        unitConfig.DefaultDependencies = false;
        requires = [ "${cfg.user}-scratch.service" ];
        after = [
          "local-fs.target"
          "${cfg.user}-scratch.service"
        ];
        before = [ "umount.target" ];
        conflicts = [ "umount.target" ];
        wantedBy = [ "multi-user.target" ];
      }
    ];
    systemd.services."${cfg.user}-dirs" = {
      description = "Directories on the scratch of ${cfg.user}";
      unitConfig.RequiresMountsFor = scratch;
      before = [ "user@${uid}.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root ${scratch}
        ${pkgs.coreutils}/bin/install -d -m 0700 -o ${cfg.user} -g ${cfg.user} ${scratch}/home ${scratch}/home/vms
        ${pkgs.coreutils}/bin/touch ${scratch}/run.lock
        ${pkgs.coreutils}/bin/chown ${cfg.user}:${cfg.user} ${scratch}/run.lock
      '';
    };
    # The user manager needs its home.
    systemd.services."user@${uid}" = {
      overrideStrategy = "asDropin";
      after = [ "${cfg.user}-dirs.service" ];
      wants = [ "${cfg.user}-dirs.service" ];
    };

    # Everything of the user: SSH sessions, containers, VMs.
    systemd.slices."user-${uid}" = {
      overrideStrategy = "asDropin";
      sliceConfig = {
        CPUQuota = cfg.cpuQuota;
        MemoryMax = cfg.memoryMax;
        TasksMax = 8192;
      };
    };
    # ssh-ng's `nix-daemon --stdio` runs as the user and forwards to the
    # daemon's socket, so the user must be among allowed-users (merged with
    # a host's own list, e.g. root and @wheel). Allowed
    # to connect, not trusted: trusted-users stays as it is.
    # Careful: a definition replaces the NixOS default [ "*" ] (see
    # allowAllNixUsers).
    nix.settings.allowed-users = [ cfg.user ] ++ lib.optional cfg.allowAllNixUsers "*";

    # Builds of an ssh-ng client run in the daemon, not as the user. The
    # same caps hold for the host's own builds: no cost while its system
    # comes from the cache, slower rebuilds when something is built locally.
    systemd.services.nix-daemon.serviceConfig = {
      CPUQuota = cfg.cpuQuota;
      MemoryMax = cfg.memoryMax;
    };

    systemd.tmpfiles.settings."10-${cfg.user}-hidden" = lib.genAttrs cfg.hiddenPaths (_: {
      "a+".argument = "u:${cfg.user}:---,o::---";
    });

    # Internet only, for the user and so for pasta (containers) and QEMU's
    # user network (VMs), which send their guests' packets as the user - and
    # for the build users, whose fixed-output builds run in the host's
    # network (see the header).
    networking.nftables.tables."${cfg.user}" = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${uid} jump agent
          meta skgid ${toString config.ids.gids.nixbld} jump agent
        }
        chain agent {
          ct state established,related accept
          oifname "lo" ip daddr { 127.0.0.53, 127.0.0.54 } meta l4proto { tcp, udp } th dport 53 accept
          oifname "lo" tcp dport { ${portRange}${
            lib.concatMapStrings (p: ", ${toString p}") cfg.allowLoopbackPorts
          } } accept
          oifname "lo" reject
          meta nfproto ipv6 reject
          fib daddr type local reject
          ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3${
            lib.concatMapStrings (a: ", ${a}") cfg.denyAddresses
          } } reject
        }
      '';
    };
  };
}
