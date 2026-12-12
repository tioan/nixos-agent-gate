# The dispatcher of modules/agent-gate/common.nix without a VM, on Linux and
# macOS: the module is evaluated on its own (lib.evalModules, no NixOS or
# nix-darwin) and the resulting `bin/agent-gate` is run the way sshd runs it,
# with SSH_ORIGINAL_COMMAND:
#  - invalid words, unknown commands, usage errors;
#  - archives with `..`, absolute paths, links, hard links, fifos, devices,
#    a .git: refused, and nothing is written; `._*` dropped; the size limit
#    to the byte;
#  - clean and cleanall touch trees only;
#  - fetch: the allowlist, the private repository, and that git's own
#    configuration of the user is ignored;
#  - the command table (argument counts, stdin, path, AGENT_GATE_ROOT);
#  - directories: XDG defaults, home-manager's, absolute, relative or empty
#    counting as unset;
#  - assertions and the build failure for a command named like a built-in.
# Then the same tests run against copies of the gate with one protection
# removed each; they have to fail (tests/agent-gate-dispatcher.sh).
# Run with `nix build .#checks.<system>.agent-gate-dispatcher`.
{ pkgs }:
let
  inherit (pkgs) lib;

  # The module only needs `assertions`, which NixOS and nix-darwin declare.
  assertionsStub = {
    options.assertions = lib.mkOption {
      type = lib.types.listOf lib.types.unspecified;
      default = [ ];
    };
  };
  # What home-manager would add: its users' XDG directories.
  homeManagerStub = xdg: {
    options.home-manager = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
    config.home-manager.users.tester.xdg = xdg;
  };
  evalGate =
    extraModules: settings:
    (lib.evalModules {
      modules = [
        assertionsStub
        ../modules/agent-gate/common.nix
        { _module.args.pkgs = pkgs; }
        { services.agentGate = settings; }
      ]
      ++ extraModules;
    }).config;

  # Placeholder: the paths are baked into the scripts at eval time, the test
  # replaces it with a directory of the build itself (no fixed /tmp path).
  scratchRoot = "/agent-gate-test-root";
  srcDir = "${scratchRoot}/src";

  base = {
    enable = true;
    user = "tester";
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDemoDemoDemoDemoDemoDemoDemoDemoDemoDemoDemo0 test"
    ];
    uploadLimit = 1;
    fetch.publicRepos.demo = "https://127.0.0.1:1/demo.git";
  };
  commands = {
    echo2 = {
      minArgs = 2;
      script = ''echo "$1 $2"'';
    };
    rest = {
      minArgs = 1;
      maxArgs = null;
      script = ''echo "$#"'';
    };
    hello = {
      path = [ pkgs.hello ];
      script = "hello";
    };
    showroot = {
      script = ''echo "$AGENT_GATE_ROOT"'';
    };
    reads = {
      stdin = true;
      script = "cat";
    };
    noin = {
      script = "cat";
    };
  };

  main = evalGate [ ] (base // { inherit commands; });
  private = evalGate [ ] (
    base
    // {
      fetch = base.fetch // {
        private = {
          url = "file://${srcDir}/src.git";
          identityFile = "/nonexistent/key";
        };
      };
    }
  );
  relative = evalGate [ ] (
    base
    // {
      scratchDir = "relative";
      logDir = "";
    }
  );
  absolute = evalGate [ ] (
    base
    // {
      scratchDir = "${scratchRoot}/scratch";
      logDir = "${scratchRoot}/log";
    }
  );
  hm = evalGate [
    (homeManagerStub {
      cacheHome = "${scratchRoot}/xdg-cache";
      stateHome = "${scratchRoot}/xdg-state";
    })
  ] base;
  hmRelative = evalGate [
    (homeManagerStub {
      cacheHome = ".cache";
      stateHome = "";
    })
  ] base;

  gateOf = c: "${c.services.agentGate.package}/bin/agent-gate";

  # A configuration that breaks every rule: a command named like a built-in
  # and one that is no plain word, a repo name with a slash, no key, and
  # maxArgs below minArgs.
  broken = evalGate [ ] {
    enable = true;
    commands = {
      sync.script = "true";
      "a;b".script = "true";
      swapped = {
        minArgs = 2;
        maxArgs = 1;
        script = "true";
      };
    };
    fetch.publicRepos."a/b" = "https://example.invalid/x.git";
  };
  brokenMessages = map (a: a.message) (lib.filter (a: !a.assertion) broken.assertions);
  mainMessages = map (a: a.message) (lib.filter (a: !a.assertion) main.assertions);
  mentions = what: lib.any (m: lib.hasInfix what m) brokenMessages;
in
assert lib.assertMsg (
  mainMessages == [ ]
) "a good configuration trips an assertion: ${toString mainMessages}";
assert lib.assertMsg (
  lib.length brokenMessages == 4
) "expected four failed assertions for the broken configuration, got: ${toString brokenMessages}";
assert lib.assertMsg (
  mentions "reserved"
  && mentions "no authorizedKeys"
  && mentions "plain words"
  && mentions "smaller than"
) "assertions do not name the problems: ${toString brokenMessages}";
# Even without the assertions (a host that does not evaluate them), the
# dispatcher is not built for a name that could break out of its `case`.
assert lib.assertMsg (
  !(builtins.tryEval (builtins.seq broken.services.agentGate.package.drvPath true)).success
) "the dispatcher was built for invalid command names";
pkgs.runCommand "agent-gate-dispatcher"
  {
    nativeBuildInputs = with pkgs; [
      coreutils
      diffutils
      git
      gnugrep
      gnused
      gnutar
      gzip
      python3
    ];
    gate_main = gateOf main;
    gate_private = gateOf private;
    gate_relative = gateOf relative;
    gate_abs = gateOf absolute;
    gate_hm = gateOf hm;
    gate_hmrel = gateOf hmRelative;
    placeholder = scratchRoot;
    dir_src = srcDir;
    dir_abs_scratch = "${scratchRoot}/scratch";
    dir_abs_log = "${scratchRoot}/log";
    dir_hm_cache = "${scratchRoot}/xdg-cache";
    dir_hm_state = "${scratchRoot}/xdg-state";
    fixtures = ./agent-gate-fixtures.py;
  }
  ''
    bash ${./agent-gate-dispatcher.sh}
  ''
