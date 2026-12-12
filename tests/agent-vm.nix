# modules/agent-vm.nix without booting a VM (the build sandbox has no KVM):
# the configuration evaluates and builds to the run
# script agent-test boots (bin/run-<hostName>-vm), sshd takes root logins on
# QEMU's address only, and the unit that turns the kernel command line's
# agent_vm_key into an authorized key does exactly that - run here with a
# command line of its own.
# Run with `nix build .#checks.x86_64-linux.agent-vm`.
{ pkgs, nixpkgs }:
let
  host = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      ../modules/agent-vm.nix
      {
        networking.hostName = "demo";
        system.stateVersion = "26.05";
      }
    ];
  };
  inherit (host) config;
in
pkgs.runCommand "agent-vm"
  {
    vm = config.system.build.vm;
    extraConfig = config.services.openssh.extraConfig;
    keyScript = config.systemd.services.agent-vm-ssh-key.script;
    authorizedKeysFiles = builtins.toJSON config.services.openssh.authorizedKeysFiles;
    nativeBuildInputs = [ pkgs.openssh ];
  }
  ''
    # What agent-test runs.
    test -x "$vm/bin/run-demo-vm"

    # Root may log in on QEMU's address only.
    grep -Fx 'Match LocalAddress 10.0.2.15' <<<"$extraConfig"
    grep -E '^ +PermitRootLogin prohibit-password$' <<<"$extraConfig"
    grep -F '/run/agent-vm/%u' <<<"$authorizedKeysFiles"

    # The key unit, against a command line and a directory of its own.
    mkdir run
    ssh-keygen -q -t ed25519 -N "" -f key
    blob=$(cut -d' ' -f2 key.pub)
    printf '%s\n' "$keyScript" |
      sed -e "s|/proc/cmdline|$PWD/cmdline|g" -e "s|/run/agent-vm|$PWD/run|g" >script.sh

    printf 'console=ttyS0 quiet agent_vm_key=%s loglevel=4\n' "$blob" >cmdline
    bash script.sh
    test "$(cat run/root)" = "ssh-ed25519 $blob"
    ssh-keygen -l -f run/root | grep -F ED25519

    # No key on the command line: no authorized key, and nothing left over.
    rm run/root
    echo 'console=ttyS0 quiet' >cmdline
    bash script.sh
    test ! -e run/root

    touch $out
  ''
