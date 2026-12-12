{
  description = "SSH users for an AI agent on NixOS: read-only questions to VictoriaMetrics, VictoriaLogs and vmalert, and a sandboxed place for VM tests, container smoke tests and throwaway VMs";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  outputs =
    { nixpkgs, ... }:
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
      };
      checks.x86_64-linux = {
        # NixOS VM tests.
        agent-read = import ./tests/agent-read.nix { inherit pkgs; };
        agent-test = import ./tests/agent-test.nix { inherit pkgs; };
        agent-test-isolation = import ./tests/agent-test-isolation.nix { inherit pkgs; };
        # No VM: the forced commands of agent-read and agent-test against stubs.
        dispatcher = import ./tests/dispatcher.nix { inherit pkgs nixpkgs; };
        # No VM: the module builds to a run script, the key unit works.
        agent-vm = import ./tests/agent-vm.nix { inherit pkgs nixpkgs; };
      };
      formatter = forSystems [ "x86_64-linux" "aarch64-darwin" ] (pkgs: pkgs.nixfmt-tree);
    };
}
