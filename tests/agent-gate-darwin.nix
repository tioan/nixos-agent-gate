# modules/agent-gate/darwin.nix in a nix-darwin configuration, evaluated and
# not built (no Mac needed, no darwin builder): the key line that lands in
# `users.users.<user>.openssh.authorizedKeys.keys` is the one the module
# promises, the user is the primary user, and the module creates no user.
# A configuration without a key must fail to evaluate.
# `pkgs` is only used to run the comparison, on any system.
# Run with `nix build .#checks.<system>.agent-gate-darwin-eval`.
{ pkgs, nix-darwin }:
let
  inherit (pkgs) lib;
  # A throwaway key, public half only.
  key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPxL/66Nszj3+4wiF4Q1Hi0u69ra9C+pfUssLePfBOt9 agent-gate-test";
  darwin =
    agentGate:
    nix-darwin.lib.darwinSystem {
      system = "aarch64-darwin";
      modules = [
        ../modules/agent-gate/darwin.nix
        {
          system.stateVersion = 6;
          system.primaryUser = "demo";
          users.users.demo.home = "/Users/demo";
          services.agentGate = {
            enable = true;
            commands.hello.script = "echo hi";
          }
          // agentGate;
        }
      ];
    };
  good = darwin {
    authorizedKeys = [ key ];
    from = [ "192.0.2.0/24" ];
  };
  # Broken on purpose: nobody could log in.
  noKey = darwin { authorizedKeys = [ ]; };
  failedAssertions =
    system: map (a: a.message) (lib.filter (a: !a.assertion) system.config.assertions);
  # The strings carry a dependency on the darwin dispatcher; dropped, so the
  # check builds on any system (it only compares text).
  noContext = builtins.unsafeDiscardStringContext;
  keyLines = map noContext good.config.users.users.demo.openssh.authorizedKeys.keys;
  gate = noContext "${good.config.services.agentGate.package}/bin/agent-gate";
  expected = [ ''restrict,from="192.0.2.0/24",command="${gate}" ${key}'' ];
in
assert lib.assertMsg (
  failedAssertions good == [ ]
) "assertions fail: ${toString (failedAssertions good)}";
assert lib.assertMsg (lib.any (lib.hasInfix "no authorizedKeys") (
  failedAssertions noKey
)) "a configuration without a key does not trip the assertion";
assert lib.assertMsg (good.config.services.agentGate.user == "demo") "user is not the primary user";
assert lib.assertMsg (
  !(good.config.users.users ? "agent-gate")
) "the module made a user of its own";
assert lib.assertMsg (
  lib.hasPrefix "/nix/store/" gate && lib.hasSuffix "-agent-gate/bin/agent-gate" gate
) "the key line does not run the dispatcher: ${gate}";
assert lib.assertMsg (
  keyLines == expected
) "key line differs: ${toString keyLines}, expected ${toString expected}";
pkgs.runCommand "agent-gate-darwin-eval" { } ''
  echo ${lib.escapeShellArg (toString keyLines)} > $out
''
