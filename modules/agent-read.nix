# Reusable module: a read-only SSH user for an AI agent's questions about
# metrics, alerts and logs. One user, one forced command, a fixed list of
# requests; nothing that writes and no shell.
#
# The key line is `restrict,command="<agent-read>"` (no pty, no forwarding),
# optionally with `from=`. Whatever the client asks for arrives in
# SSH_ORIGINAL_COMMAND, and agent-read decides:
#
#   query                         stdin: one PromQL/MetricsQL expression
#                                 (at most queryMaxBytes); an instant query
#   query_range <range> <step>    stdin as above; from now-<range> to now,
#                                 <range>/<step> like 30m, 6h, 7d
#   alerts                        the alerts of every vmalert in alerts.urls
#   journal <host> <unit>         the newest lines of that unit's log and
#                                 of systemd's messages about it (as
#                                 journalctl -u), from VictoriaLogs; host
#                                 and unit must be in
#                                 logs.hosts / logs.units
#
# Every request goes to a fixed path: /api/v1/query, /api/v1/query_range,
# /api/v1/alerts, /select/logsql/query. VictoriaMetrics serves admin
# endpoints (delete_series and others) on the same port, and nothing here
# can reach them. Every argument is a plain word; the expression on stdin is
# sent URL-encoded as a form value, never through a shell.
#
# Logs: allowlist, not denylist. A journal can hold secrets (a tool that
# prints a key, a URL with a token), so only the units named in logs.units
# are readable - a new unit is readable only once someone has looked at
# what it logs and added it. Metrics have no such list: they hold names,
# addresses and numbers, no secrets.
#
# Every request is logged to the journal (tag agent-read) with the user's
# command line; the expression on stdin is logged too.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.agentRead;

  # Shell-safe lists for the script: the words are checked by the options'
  # types below.
  words = lib.concatStringsSep " ";

  script = pkgs.writeShellApplication {
    name = "agent-read";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.util-linux # logger
    ];
    text = ''
      die() {
        echo "agent-read: $*" >&2
        exit 64
      }

      read -r -a args <<<"''${SSH_ORIGINAL_COMMAND:-}"
      cmd="''${args[0]:-}"
      logger -t agent-read -- "request: ''${SSH_ORIGINAL_COMMAND:-}"

      # Every argument is a plain word: no path, no option, no quote.
      for word in "''${args[@]:1}"; do
        [[ $word =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*$ ]] || die "invalid argument"
      done

      arg() {
        [[ ''${#args[@]} -gt $1 ]] || die "missing argument"
        printf '%s' "''${args[$1]}"
      }

      # A duration like 30m, 6h, 7d as seconds.
      seconds() {
        [[ $1 =~ ^([1-9][0-9]{0,5})([smhdw])$ ]] || die "invalid duration: $1"
        local n=''${BASH_REMATCH[1]}
        case ''${BASH_REMATCH[2]} in
          s) echo "$n" ;;
          m) echo $((n * 60)) ;;
          h) echo $((n * 3600)) ;;
          d) echo $((n * 86400)) ;;
          w) echo $((n * 604800)) ;;
        esac
      }

      # The expression from stdin, at most ${toString cfg.queryMaxBytes} bytes.
      expression() {
        local q
        q=$(head -c ${toString (cfg.queryMaxBytes + 1)})
        [[ -n $q ]] || die "empty expression on stdin"
        [[ ''${#q} -le ${toString cfg.queryMaxBytes} ]] || die "expression longer than ${toString cfg.queryMaxBytes} bytes"
        logger -t agent-read -- "expression: $q"
        printf '%s' "$q"
      }

      # GET <url> with the remaining arguments as form values, the answer cut
      # at ${toString cfg.outputMaxBytes} bytes.
      fetch() {
        local url=$1
        shift
        curl --silent --show-error --fail-with-body --get \
          --max-time ${toString cfg.timeout} "$@" -- "$url" |
          head -c ${toString cfg.outputMaxBytes}
        echo
      }

      in_list() {
        case " $2 " in
          *" $1 "*) return 0 ;;
          *) return 1 ;;
        esac
      }

      case "$cmd" in
        ${lib.optionalString (cfg.metrics.url != null) ''
          query)
            [[ ''${#args[@]} -eq 1 ]] || die "usage: query (expression on stdin)"
            # Read and checked first: a refused expression must not reach
            # curl as an empty one.
            q=$(expression)
            printf '%s' "$q" | fetch ${lib.escapeShellArg "${cfg.metrics.url}/api/v1/query"} \
              --data-urlencode "query@-"
            ;;

          query_range)
            [[ ''${#args[@]} -eq 3 ]] || die "usage: query_range <range> <step> (expression on stdin)"
            range=$(seconds "$(arg 1)")
            step=$(seconds "$(arg 2)")
            [[ $((range / step)) -le ${toString cfg.metrics.maxPoints} ]] || die "more than ${toString cfg.metrics.maxPoints} points"
            now=$(date +%s)
            q=$(expression)
            printf '%s' "$q" | fetch ${lib.escapeShellArg "${cfg.metrics.url}/api/v1/query_range"} \
              --data-urlencode "query@-" \
              --data-urlencode "start=$((now - range))" \
              --data-urlencode "end=$now" \
              --data-urlencode "step=$step"
            ;;
        ''}
        ${lib.optionalString (cfg.alerts.urls != { }) ''
          alerts)
            [[ ''${#args[@]} -eq 1 ]] || die "usage: alerts"
            ${lib.concatStrings (
              lib.mapAttrsToList (name: url: ''
                echo ${lib.escapeShellArg "# ${name}"}
                fetch ${lib.escapeShellArg "${url}/api/v1/alerts"}
              '') cfg.alerts.urls
            )}
            ;;
        ''}
        ${lib.optionalString (cfg.logs.url != null) ''
          journal)
            [[ ''${#args[@]} -eq 3 ]] || die "usage: journal <host> <unit>"
            host=$(arg 1)
            unit=$(arg 2)
            in_list "$host" ${lib.escapeShellArg (words cfg.logs.hosts)} || die "host not allowed: $host"
            allowed=
            # Patterns from the configuration, matched as globs on purpose
            # (restic-backups-*.service); the unit itself is a checked word.
            for pattern in ${lib.escapeShellArgs cfg.logs.units}; do
              # shellcheck disable=SC2053
              if [[ $unit == $pattern ]]; then
                allowed=1
                break
              fi
            done
            [[ -n $allowed ]] || die "unit not allowed: $unit"
            # host and unit are checked words without quotes, so they can sit
            # inside the quoted LogsQL strings as they are. Like
            # `journalctl -u`: the unit's own lines and what systemd (PID 1,
            # init.scope) logs about it - Started, Finished, Failed with
            # result - which carry the unit in UNIT. A oneshot that prints
            # nothing has only the latter.
            fetch ${lib.escapeShellArg "${cfg.logs.url}/select/logsql/query"} \
              --data-urlencode "query=_stream:{host=\"$host\",_SYSTEMD_UNIT in (\"$unit\",\"init.scope\")} _time:${cfg.logs.maxAge} (_SYSTEMD_UNIT:=\"$unit\" or UNIT:=\"$unit\") | sort by (_time desc) | limit ${toString cfg.logs.maxLines} | fields _time, level, _msg"
            ;;
        ''}
        *)
          die "not allowed: $cmd"
          ;;
      esac
    '';
  };

  fromOption = lib.optionalString (cfg.from != [ ]) '',from="${lib.concatStringsSep "," cfg.from}"'';
in
{
  options.services.agentRead = {
    enable = lib.mkEnableOption "a read-only SSH user for an agent's questions about metrics, alerts and logs";

    user = lib.mkOption {
      type = lib.types.str;
      default = "agent-read";
      description = "Name of the system user the key logs in as.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = script;
      defaultText = lib.literalMD "the forced command (`bin/agent-read`)";
      description = ''
        The script the key line runs, read-only. Tests run it without a VM
        (`SSH_ORIGINAL_COMMAND=... <package>/bin/agent-read`).
      '';
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.singleLineStr;
      default = [ ];
      description = ''
        Public keys allowed to log in. Each is written with
        `restrict,command="<agent-read>"` (and `from=`, see below) in front.
      '';
    };

    from = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-fA-F.:/*?]+");
      default = [ ];
      example = [ "10.203.0.0/22" ];
      description = ''
        Source address patterns for the key's `from=` option (CIDR or
        sshd patterns). Empty: no `from=`, the key works from anywhere sshd
        listens.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.ints.between 1 300;
      default = 30;
      description = "Seconds each upstream request may take.";
    };

    queryMaxBytes = lib.mkOption {
      type = lib.types.ints.between 1 65536;
      default = 4096;
      description = "Longest expression accepted on stdin.";
    };

    outputMaxBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1048576;
      description = "Each answer is cut after this many bytes.";
    };

    metrics = {
      url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "http://127.0.0.1:8428";
        description = "Base URL of the Prometheus-compatible query API (VictoriaMetrics). null: no `query`/`query_range`.";
      };
      maxPoints = lib.mkOption {
        type = lib.types.ints.positive;
        default = 11000;
        description = "Most points per series a `query_range` may ask for (range / step).";
      };
    };

    alerts.urls = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        metrics = "http://127.0.0.1:8880";
      };
      description = "vmalert instances by name, base URLs. Empty: no `alerts`.";
    };

    logs = {
      url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "http://127.0.0.1:9428";
        description = "Base URL of VictoriaLogs. null: no `journal`.";
      };
      hosts = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*");
        default = [ ];
        description = "Values of the `host` stream field `journal` may ask for.";
      };
      units = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._@*-]*");
        default = [ ];
        example = [
          "nixos-upgrade.service"
          "restic-backups-*.service"
        ];
        description = ''
          Units (`_SYSTEMD_UNIT`) whose log `journal` may read, globs
          allowed. Allowlist: add a unit only after checking that its log
          holds no secrets.
        '';
      };
      maxLines = lib.mkOption {
        type = lib.types.ints.between 1 5000;
        default = 200;
        description = "Most lines one `journal` returns, newest first.";
      };
      maxAge = lib.mkOption {
        type = lib.types.strMatching "[1-9][0-9]*[mhdw]";
        default = "7d";
        description = "How far back `journal` looks (LogsQL `_time:` filter).";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.authorizedKeys != [ ];
        message = "services.agentRead: no authorizedKeys - nobody could log in";
      }
      {
        assertion = cfg.metrics.url != null || cfg.alerts.urls != { } || cfg.logs.url != null;
        message = "services.agentRead: neither metrics.url, alerts.urls nor logs.url is set - nothing to read";
      }
    ];

    users.groups.${cfg.user} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      description = "read-only agent queries (nixos-agent-gate agent-read)";
      home = "/var/empty";
      # sshd runs the forced command through the login shell, so it needs a
      # real one; the key line never lets the client choose what it runs.
      useDefaultShell = true;
      openssh.authorizedKeys.keys = map (
        key: ''restrict${fromOption},command="${script}/bin/agent-read" ${key}''
      ) cfg.authorizedKeys;
    };
  };
}
