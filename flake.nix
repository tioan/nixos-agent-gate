{
  description = "SSH users for an AI agent on NixOS: read-only questions to VictoriaMetrics, VictoriaLogs and vmalert, and a sandboxed place for VM tests, container smoke tests and throwaway VMs";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # Only for the nix-darwin check of agent-gate. nix-darwin follows its own
    # release branch, and that wants the nixpkgs channel whose Hydra gate
    # includes the Darwin builds rather than nixos-26.11, which only waits for
    # the NixOS tests. Neither touches the NixOS modules.
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.11";
    nix-darwin.url = "github:nix-darwin/nix-darwin/nix-darwin-26.11";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs-darwin";
  };
  outputs =
    {
      nixpkgs,
      nixpkgs-darwin,
      nix-darwin,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      forSystems = systems: f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
    in
    {
      nixosModules = {
        agent-read = ./modules/agent-read.nix;
        agent-test = ./modules/agent-test.nix;
        agent-vm = ./modules/agent-vm.nix;
        agent-gate = ./modules/agent-gate/nixos.nix;
      };
      darwinModules.agent-gate = ./modules/agent-gate/darwin.nix;
      checks.x86_64-linux = {
        # NixOS VM tests.
        agent-read = import ./tests/agent-read.nix { inherit pkgs; };
        agent-test = import ./tests/agent-test.nix { inherit pkgs; };
        agent-test-isolation = import ./tests/agent-test-isolation.nix { inherit pkgs; };
        # No VM: the forced commands of agent-read and agent-test against stubs.
        dispatcher = import ./tests/dispatcher.nix { inherit pkgs nixpkgs; };
        # No VM: the module builds to a run script, the key unit works.
        agent-vm = import ./tests/agent-vm.nix { inherit pkgs nixpkgs; };
        # agent-gate: a NixOS VM test with two nodes; the dispatcher without
        # a VM; the module in a nix-darwin configuration, evaluated only.
        agent-gate = import ./tests/agent-gate.nix { inherit pkgs; };
        # The same VM test with one protection broken on purpose: it has to
        # fail, so these pass only if the test catches the break.
        agent-gate-broken-from = pkgs.testers.testBuildFailure (
          (import ./tests/agent-gate.nix {
            inherit pkgs;
            mutation = "nofrom";
          }).config.rawTestDerivation
        );
        agent-gate-broken-restrict = pkgs.testers.testBuildFailure (
          (import ./tests/agent-gate.nix {
            inherit pkgs;
            mutation = "norestrict";
          }).config.rawTestDerivation
        );
        agent-gate-broken-allowlist = pkgs.testers.testBuildFailure (
          (import ./tests/agent-gate.nix {
            inherit pkgs;
            mutation = "allowlist";
          }).config.rawTestDerivation
        );
        agent-gate-dispatcher = import ./tests/agent-gate-dispatcher.nix { inherit pkgs; };
        agent-gate-darwin-eval = import ./tests/agent-gate-darwin.nix { inherit pkgs nix-darwin; };
      };
      checks.aarch64-darwin = {
        agent-gate-dispatcher = import ./tests/agent-gate-dispatcher.nix {
          pkgs = nixpkgs-darwin.legacyPackages.aarch64-darwin;
        };
        agent-gate-darwin-eval = import ./tests/agent-gate-darwin.nix {
          pkgs = nixpkgs-darwin.legacyPackages.aarch64-darwin;
          inherit nix-darwin;
        };
      };
      formatter = forSystems [ "x86_64-linux" "aarch64-darwin" ] (pkgs: pkgs.nixfmt-tree);
    };
}
