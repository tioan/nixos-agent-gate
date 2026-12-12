# The platform-free part of the agent gate: options, the dispatcher and the
# scripts of the commands. The NixOS and nix-darwin wrappers (./nixos.nix,
# ./darwin.nix) add the user and the authorized key line.
#
# Why it exists: an AI coding agent often sits on a machine that has the
# repository checkout and little else. The gate is the one SSH key that can
# run `agent-gate` on a machine that has more (Nix, builders, other keys) and
# nothing else. The key line is `restrict,command="<agent-gate>"` (no pty, no
# forwarding, no shell, optionally `from=`): whatever the client asks for
# arrives in SSH_ORIGINAL_COMMAND, and the dispatcher decides.
#
# Built in, not configurable away (arguments are [A-Za-z0-9][A-Za-z0-9._-]*
# only):
#   selftest                      prints "agent-gate ok"
#   sync <name>                   stdin: tar.gz of a tree, plain files and
#                                 directories only (no absolute or .. path,
#                                 no links, no special files, no .git, names
#                                 in printable ASCII without backslash,
#                                 `._*` dropped), at most uploadLimit MiB,
#                                 unpackedLimit MiB in total and maxMembers
#                                 members;
#                                 unpacked to <scratchDir>/<name>, a git tree
#                                 (a flake sees tracked files only) plus a
#                                 copy <name>.orig
#   fetch <name> <branch> [repo]  the gate fetches <branch> itself and
#                                 unpacks it like `sync`. Without repo: the
#                                 private repository (fetch.private, own
#                                 key). With repo: one of fetch.publicRepos,
#                                 over HTTPS, without a key and without any
#                                 git configuration of the user
#   clean <name>                  removes a tree `sync` or `fetch` made
#   cleanall                      removes all such trees; fetch mirrors, the
#                                 log and anything else stay
# Everything else is a services.agentGate.commands.<name>: how many words it
# takes, whether it gets stdin, and its script.
#
# Order of the dispatcher, which is the argument for its safety: the word
# check on every word after the command comes first, then the `case` over
# the command. No built-in and no command of the table runs before it, and a
# command's script is a separate executable that gets the words after they
# passed. A command definition has no option to skip the check.
#
# What this does NOT make safe: whoever can use the key makes the host run
# whatever the commands run, on a tree of their choosing. If a command builds
# or evaluates the tree (a flake check, say), that is code execution as the
# user. The key's protection is the boundary here; the fixed command list
# limits mistakes and keeps the log readable (<logDir>/gate.log), it does
# not stop a holder of the key. The size of an upload, the total size of
# what it unpacks to and the number of members are limited, from the tar
# listing and before anything is unpacked.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.agentGate;

  wordPattern = "[A-Za-z0-9][A-Za-z0-9._-]*";
  commandNamePattern = "[A-Za-z0-9][A-Za-z0-9_-]*";
  builtinNames = [
    "selftest"
    "sync"
    "fetch"
    "clean"
    "cleanall"
  ];
  commandNameOk = n: builtins.match commandNamePattern n != null && !(builtins.elem n builtinNames);
  repoNameOk = n: builtins.match wordPattern n != null;
  badCommandNames = lib.filter (n: !(commandNameOk n)) (lib.attrNames cfg.commands);
  badRepoNames = lib.filter (n: !(repoNameOk n)) (lib.attrNames cfg.fetch.publicRepos);

  # A directory counts only if it is absolute: relative or empty is unset.
  isAbsolute = s: builtins.isString s && lib.hasPrefix "/" s;
  # XDG directory of the user's home-manager, if there is one (absent on
  # hosts without home-manager, and in a bare evalModules).
  hmDir =
    attr:
    let
      v = lib.attrByPath [ "home-manager" "users" cfg.user "xdg" attr ] null config;
    in
    if isAbsolute v then v else null;
  # The shell word for a directory: the option, else home-manager's XDG
  # directory, else a path below $HOME, decided when the script runs.
  dirWord =
    configured: xdg: fallback:
    if isAbsolute configured then
      lib.escapeShellArg configured
    else if xdg != null then
      lib.escapeShellArg "${xdg}/agent-gate"
    else
      ''"''${HOME:?}/${fallback}/agent-gate"'';
  scratchWord = dirWord cfg.scratchDir (hmDir "cacheHome") ".cache";
  logWord = dirWord cfg.logDir (hmDir "stateHome") ".local/state";

  # One executable per command. It is not part of the dispatcher, so it
  # cannot touch the dispatcher's state, and it only sees the words after
  # they passed the check.
  commandScripts = lib.mapAttrs (
    n: c:
    pkgs.writeShellApplication {
      name = "agent-gate-${n}";
      runtimeInputs = c.path;
      text = c.script;
    }
  ) cfg.commands;

  maxCheck =
    c:
    lib.optionalString (
      c.maxArgs != null
    ) ''[[ ''${#args[@]} -le ${toString (c.maxArgs + 1)} ]] || die "too many arguments"'';

  commandArms = lib.concatStrings (
    lib.mapAttrsToList (n: c: ''
      ${n})
        [[ ''${#args[@]} -ge ${toString (c.minArgs + 1)} ]] || die "missing argument"
        ${maxCheck c}
        export AGENT_GATE_ROOT="$root"
        # The script gets the checked words only, not the raw request.
        unset SSH_ORIGINAL_COMMAND
        exec ${lib.getExe commandScripts.${n}} "''${args[@]:1}"${
          lib.optionalString (!c.stdin) " </dev/null"
        }
        ;;
    '') cfg.commands
  );

  repoCases = lib.concatStrings (
    lib.mapAttrsToList (n: u: ''
      ${n}) url=${lib.escapeShellArg u} ;;
    '') cfg.fetch.publicRepos
  );

  privateSsh = lib.concatStringsSep " " (
    [
      cfg.fetch.private.sshProgram
      "-o BatchMode=yes"
      "-o ConnectTimeout=10"
    ]
    ++ lib.optionals (cfg.fetch.private.identityFile != null) [
      "-i ${cfg.fetch.private.identityFile}"
      "-o IdentitiesOnly=yes"
    ]
  );

  gate =
    lib.throwIf (badCommandNames != [ ])
      "services.agentGate.commands: invalid or reserved name(s): ${lib.concatStringsSep ", " badCommandNames}"
      (
        lib.throwIf (badRepoNames != [ ])
          "services.agentGate.fetch.publicRepos: name(s) that are not plain words: ${lib.concatStringsSep ", " badRepoNames}"
          (
            pkgs.writeShellApplication {
              name = "agent-gate";
              runtimeInputs = [
                pkgs.coreutils
                pkgs.git
                pkgs.gnugrep
                pkgs.gnutar
                pkgs.gzip
              ];
              text = ''
                # Bytes, not locale: the checks below and the log depend on it.
                export LC_ALL=C
                # sshd starts the forced command with a minimal PATH; the
                # tools above come first, these are for the commands.
                # The entries are single-quoted on purpose, whatever they hold.
                # shellcheck disable=SC2016
                export PATH="$PATH"${lib.concatMapStrings (d: ":" + lib.escapeShellArg d) cfg.extraPath}
                root=${scratchWord}
                logdir=${logWord}
                log="$logdir/gate.log"
                mkdir -p "$root" "$logdir"
                chmod 700 "$root" "$logdir"
                max_upload=$((${toString cfg.uploadLimit} * 1024 * 1024))
                max_unpacked=$((${toString cfg.unpackedLimit} * 1024 * 1024))
                die() {
                  echo "agent-gate: $*" >&2
                  exit 64
                }
                read -r -a args <<<"''${SSH_ORIGINAL_COMMAND:-}"
                # Anything that is not printable ASCII becomes ?, so a request
                # cannot forge a second log line.
                safe=''${SSH_ORIGINAL_COMMAND:-}
                safe=''${safe//[^ -~]/?}
                printf '%s %s\n' "$(date -u +%FT%TZ)" "$safe" >>"$log"
                cmd="''${args[0]:-}"
                # Every argument is a plain word: no path, no option, nothing
                # a shell or nix would read as more. This runs before the
                # `case`, so nothing below runs without it.
                for word in "''${args[@]:1}"; do
                  [[ $word =~ ^${wordPattern}$ ]] || die "invalid argument"
                done
                # Argument number $1 (the command is number 0).
                arg() {
                  [[ ''${#args[@]} -gt $1 ]] || die "missing argument"
                  printf '%s' "''${args[$1]}"
                }
                # Unpack the tar.gz $2 as the tree $1: plain files and
                # directories only, then a git tree like the repo (a flake
                # sees tracked files only) and a copy of it.
                install_tree() {
                  local name=$1 archive=$2 names kinds
                  # Only a tree of ours may be replaced: not an upload being
                  # written, not the log, not a directory someone else made.
                  if [[ -e $root/$name || -L $root/$name ]]; then
                    [[ -d $root/$name/.git && ! -L $root/$name ]] || die "not a synced tree: $name"
                  fi
                  # Listings go through a variable: `tar | grep -q` would let
                  # grep close the pipe early, and with pipefail that reads as
                  # "no match".
                  names=$(tar -tzf "$archive")
                  kinds=$(tar -tvzf "$archive")
                  if grep -Eq '(^/|(^|/)\.\.(/|$))' <<<"$names"; then
                    die "archive has an absolute or .. path"
                  fi
                  # A link in the tree could redirect a later file anywhere
                  # the user can write.
                  if grep -Evq '^[-d]' <<<"$kinds"; then
                    die "archive has links or special files"
                  fi
                  # Printable ASCII names only. tar lists anything else as a
                  # backslash escape, so a backslash is refused too. A name
                  # with a code point some file systems ignore (HFS+) could
                  # otherwise pass for another one, a disguised .git say.
                  if grep -Eq '[^ -~]|[\]' <<<"$names"; then
                    die "archive has a name that is not plain printable ASCII"
                  fi
                  # The size of what it unpacks to, and the number of
                  # members, before anything is written. Fail closed: a
                  # line whose size cannot be read refuses the archive.
                  members=0
                  total=0
                  while IFS= read -r line; do
                    [[ $line =~ \ ([0-9]+)\ [0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}\  ]] ||
                      die "cannot read the archive listing"
                    # 15 digits keep the sum far from an overflow.
                    [[ ''${#BASH_REMATCH[1]} -le 15 ]] || die "archive has a member that is too large"
                    members=$((members + 1))
                    total=$((total + BASH_REMATCH[1]))
                    [[ $members -le ${toString cfg.maxMembers} ]] || die "archive has more than ${toString cfg.maxMembers} members"
                    [[ $total -le $max_unpacked ]] || die "archive unpacks to more than ${toString cfg.unpackedLimit} MiB"
                  done <<<"$kinds"
                  # The tree gets its own .git below; one from the archive
                  # could carry git configuration that runs programs. Case-insensitive:
                  # on APFS `.GIT` is the same directory.
                  if grep -Eiq '(^|/)\.git(/|$)' <<<"$names"; then
                    die "archive has a .git"
                  fi
                  rm -rf "''${root:?}/$name" "''${root:?}/$name.orig"
                  mkdir -p "$root/$name"
                  tar -xzf "$archive" -C "$root/$name" --no-same-owner --no-same-permissions --exclude='._*'
                  git -C "$root/$name" init -q
                  git -C "$root/$name" -c core.fsmonitor=false -c core.hooksPath=/dev/null add -A
                  cp -R "$root/$name" "$root/$name.orig"
                }
                case "$cmd" in
                  selftest)
                    [[ ''${#args[@]} -eq 1 ]] || die "usage: selftest"
                    echo "agent-gate ok"
                    ;;
                  sync)
                    [[ ''${#args[@]} -eq 2 ]] || die "usage: sync <name> (tar.gz on stdin)"
                    name=$(arg 1)
                    tmp=$(mktemp "$root/upload.XXXXXX")
                    trap 'rm -f "$tmp"' EXIT
                    # One byte more than the limit: a longer upload is refused,
                    # not cut short.
                    head -c $((max_upload + 1)) >"$tmp"
                    size=$(wc -c <"$tmp")
                    [[ $size -le $max_upload ]] || die "upload larger than ${toString cfg.uploadLimit} MiB"
                    install_tree "$name" "$tmp"
                    echo "synced $root/$name"
                    ;;
                  fetch)
                    [[ ''${#args[@]} -ge 3 && ''${#args[@]} -le 4 ]] || die "usage: fetch <name> <branch> [repo]"
                    name=$(arg 1)
                    branch=$(arg 2)
                    repo=''${args[3]:-}
                    if [[ -z $repo ]]; then
                      url=${lib.escapeShellArg (toString cfg.fetch.private.url)}
                      [[ -n $url ]] || die "no private repo configured"
                      # A bare mirror kept between calls.
                      mirror="$root/.mirror.git"
                    else
                      case "$repo" in
                        ${repoCases}*) die "repo not allowed: $repo" ;;
                      esac
                      mirror="$root/.mirror-$repo.git"
                    fi
                    [[ -d $mirror ]] || git init -q --bare "$mirror"
                    refspec="+refs/heads/$branch:refs/heads/$branch"
                    if [[ -z $repo ]]; then
                      # Like the public branch: no global or system git
                      # configuration (an insteadOf there could redirect the
                      # URL), ssh and nothing else. The key comes from
                      # GIT_SSH_COMMAND.
                      GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
                        GIT_SSH_COMMAND=${lib.escapeShellArg privateSsh} GIT_TERMINAL_PROMPT=0 \
                        timeout 300 git -c credential.helper= -c protocol.allow=never -c protocol.ssh.allow=always \
                        -c transfer.fsckObjects=true -C "$mirror" fetch -q --no-tags --depth 1 "$url" "$refspec"
                    else
                      # HTTPS and nothing else: no global or system git
                      # configuration (an insteadOf there could turn the URL
                      # into ssh with the user's identity), no credential
                      # helper, no other protocol.
                      GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_TERMINAL_PROMPT=0 \
                        timeout 300 git -c credential.helper= -c protocol.allow=never -c protocol.https.allow=always \
                        -c transfer.fsckObjects=true -C "$mirror" fetch -q --no-tags --depth 1 "$url" "$refspec"
                    fi
                    rev=$(git -C "$mirror" rev-parse --verify "refs/heads/$branch^{commit}")
                    tmp=$(mktemp "$root/fetch.XXXXXX")
                    trap 'rm -f "$tmp"' EXIT
                    git -C "$mirror" archive --format=tar.gz "$rev" >"$tmp"
                    install_tree "$name" "$tmp"
                    echo "fetched $branch at $rev into $root/$name"
                    ;;
                  clean)
                    [[ ''${#args[@]} -eq 2 ]] || die "usage: clean <name>"
                    name=$(arg 1)
                    # Trees only (they hold a .git): not the log, not an
                    # upload being written; the mirrors are hidden.
                    [[ -d $root/$name/.git && ! -L $root/$name ]] || die "not synced: $name"
                    rm -rf "''${root:?}/$name" "''${root:?}/$name.orig"
                    echo "removed $root/$name"
                    ;;
                  cleanall)
                    [[ ''${#args[@]} -eq 1 ]] || die "usage: cleanall"
                    for d in "$root"/*/; do
                      [[ -d $d.git && ! -L ''${d%/} ]] || continue
                      rm -rf "''${d:?}"
                      echo "removed ''${d%/}"
                    done
                    ;;
                  ${commandArms}*)
                    die "not allowed: ''${cmd//[^ -~]/?}"
                    ;;
                esac
              '';
            }
          )
      );

  shellSafe = "[^[:space:]'\"\\\\$`]+";
in
{
  options.services.agentGate = {
    enable = lib.mkEnableOption "an SSH key that can run the agent gate's commands and nothing else";
    user = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z_][A-Za-z0-9_-]*";
      default = "agent-gate";
      description = ''
        The user the key logs in as and whose files the gate uses. On NixOS
        the module creates it; on nix-darwin it must exist, and the default
        is `system.primaryUser` when that is set.
      '';
    };
    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.singleLineStr;
      default = [ ];
      description = ''
        Public keys allowed to log in. Each is written with
        `restrict,command="<agent-gate>"` (and `from=`, see below) in front.
      '';
    };
    from = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-fA-F.:/*?]+");
      default = [ ];
      example = [ "192.0.2.0/24" ];
      description = ''
        Source address patterns for the key's `from=` option (CIDR or
        sshd patterns). Empty: no `from=`, the key works from anywhere sshd
        listens.
      '';
    };
    scratchDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/cache/agent-gate";
      description = ''
        Where trees and fetch mirrors live; they can be thrown away at any
        time. Only an absolute path counts, a relative or empty value is
        treated as unset. Unset: `xdg.cacheHome/agent-gate` of the user's
        home-manager configuration if there is one, else
        `$HOME/.cache/agent-gate`.
      '';
    };
    logDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/log/agent-gate";
      description = ''
        Where `gate.log` lives, one line per request. Only an absolute path
        counts, a relative or empty value is treated as unset. Unset:
        `xdg.stateHome/agent-gate` of the user's home-manager configuration
        if there is one, else `$HOME/.local/state/agent-gate`.
      '';
    };
    uploadLimit = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Largest upload `sync` takes, in MiB. A larger one is refused.";
    };
    unpackedLimit = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2048;
      description = ''
        Largest total size of the members of an archive (`sync` and `fetch`),
        in MiB, checked from the listing before anything is unpacked.
      '';
    };
    maxMembers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 200000;
      description = "Most members (files and directories) an archive may have.";
    };
    extraPath = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "/nix/var/nix/profiles/default/bin"
        "/run/current-system/sw/bin"
      ];
      description = ''
        Directories added to the end of PATH: sshd starts the forced command
        with a minimal one, and the commands' scripts may need `nix`.
      '';
    };
    fetch = {
      publicRepos = lib.mkOption {
        type = lib.types.attrsOf (lib.types.strMatching "https://[^[:space:]'\"]+");
        default = { };
        example = {
          nixos-agent-gate = "https://github.com/tioan/nixos-agent-gate.git";
        };
        description = ''
          Repositories `fetch` takes as third word: short name to HTTPS URL.
          The name must be a plain word. Only what is listed is fetched, over
          HTTPS, without a key.
        '';
      };
      private = {
        url = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "git@github.com:example/private.git";
          description = "Repository `fetch` takes without a third word, over SSH. null: none.";
        };
        identityFile = lib.mkOption {
          type = lib.types.nullOr (lib.types.strMatching shellSafe);
          default = null;
          description = ''
            Private key (or, with an ssh agent, its public half) for the
            private repository, passed as `ssh -i` with `IdentitiesOnly`. null:
            ssh picks the key from its own configuration.
          '';
        };
        sshProgram = lib.mkOption {
          type = lib.types.strMatching shellSafe;
          default = "${pkgs.openssh}/bin/ssh";
          defaultText = lib.literalExpression ''"''${pkgs.openssh}/bin/ssh"'';
          description = "The ssh used for the private repository; a Mac may want `/usr/bin/ssh`.";
        };
      };
    };
    commands = lib.mkOption {
      default = { };
      description = ''
        Commands the key may run besides the built-in ones. A name is
        `[A-Za-z0-9][A-Za-z0-9_-]*` and may not be a built-in. Every word
        after the name has passed the word check by the time the script
        runs; the check cannot be turned off.
      '';
      example = lib.literalExpression ''
        {
          hello = {
            script = "echo hello";
          };
          greet = {
            minArgs = 1;
            script = "echo hello \"$1\"";
          };
        }
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options = {
              minArgs = lib.mkOption {
                type = lib.types.ints.unsigned;
                default = 0;
                description = "Fewest words after the command name.";
              };
              maxArgs = lib.mkOption {
                type = lib.types.nullOr lib.types.ints.unsigned;
                default = config.minArgs;
                defaultText = lib.literalExpression "minArgs";
                description = "Most words after the command name. Default: exactly `minArgs`. null: no limit.";
              };
              stdin = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Whether the script gets the client's stdin. If not, it reads /dev/null.";
              };
              path = lib.mkOption {
                type = lib.types.listOf lib.types.package;
                default = [ ];
                description = "Packages whose `bin` is on the script's PATH.";
              };
              script = lib.mkOption {
                type = lib.types.lines;
                description = ''
                  Shell script (checked by shellcheck at build time). It gets
                  the words as `$1`, `$2`, ... and `AGENT_GATE_ROOT`, the
                  scratch directory.
                '';
              };
            };
          }
        )
      );
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = gate;
      defaultText = lib.literalMD "the dispatcher, `bin/agent-gate`";
      description = ''
        The dispatcher the key line runs. Read-only: tests run it without
        a VM.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.authorizedKeys != [ ];
        message = "services.agentGate: no authorizedKeys - nobody could log in";
      }
      {
        assertion = badCommandNames == [ ];
        message = "services.agentGate.commands: invalid or reserved name(s) (built-ins are ${lib.concatStringsSep ", " builtinNames}): ${lib.concatStringsSep ", " badCommandNames}";
      }
      {
        assertion = badRepoNames == [ ];
        message = "services.agentGate.fetch.publicRepos: name(s) that are not plain words: ${lib.concatStringsSep ", " badRepoNames}";
      }
      {
        assertion = lib.all (c: c.maxArgs == null || c.maxArgs >= c.minArgs) (lib.attrValues cfg.commands);
        message = "services.agentGate.commands: maxArgs is smaller than minArgs";
      }
    ];
  };
}
