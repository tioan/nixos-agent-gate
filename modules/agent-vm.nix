# Turns a NixOS configuration into a throwaway QEMU VM that agent-test can
# boot (`vm-start <id> <host> <path>`): add this module to the configuration
# and build `config.system.build.vm`, e.g.
#
#   (host.extendModules { modules = [ inputs.agent-gate.nixosModules.agent-vm ]; }).config.system.build.vm
#
# This is the contract with modules/agent-test.nix:
#   - the run script is <path>/bin/run-<hostName>-vm (qemu-vm.nix);
#   - the way in is SSH as root on QEMU's user network (10.0.2.15), forwarded
#     by the runner to its loopback (QEMU_NET_OPTS=hostfwd=...);
#   - the runner's throwaway key arrives on the kernel command line
#     (QEMU_KERNEL_PARAMS=agent_vm_key=<base64 blob of an ssh-ed25519 key>)
#     and is written to /run/agent-vm/root before sshd starts;
#   - `vm <id> http` needs curl in the VM.
#
# Only what that contract needs is set here, mostly as defaults a host can
# override. What else a host needs to boot in QEMU (no disk encryption, no
# secure boot, its own provider networking, units that need real hardware)
# stays in the host's own extension module.
#
# Network: QEMU's user network, without restrict=on - the guest reaches the
# internet, but only as far as the runner's rules for its user let it (see
# agent-test: no private ranges, no VPN, no LAN).
{
  lib,
  pkgs,
  modulesPath,
  ...
}:
{
  imports = [ "${modulesPath}/virtualisation/qemu-vm.nix" ];

  # Two of these fit into agent-test's defaults (24G, 8 threads; vm.memoryMax
  # 10G per VM).
  virtualisation = {
    cores = lib.mkDefault 4;
    memorySize = lib.mkDefault 8192;
    diskSize = lib.mkDefault 16384;
    graphics = lib.mkDefault false;
  };

  # QEMU's user network hands out 10.0.2.15 by DHCP.
  networking.useDHCP = lib.mkDefault true;

  services.openssh.enable = true;
  # Root logins only on QEMU's address: the runner's forward ends there.
  services.openssh.extraConfig = ''
    Match LocalAddress 10.0.2.15
      PermitRootLogin prohibit-password
  '';

  environment.systemPackages = [ pkgs.curl ];

  # The runner's throwaway key, agent_vm_key=<base64 blob> on the kernel
  # command line.
  services.openssh.authorizedKeysFiles = [ "/run/agent-vm/%u" ];
  systemd.services.agent-vm-ssh-key = {
    wantedBy = [ "sshd.service" ];
    before = [ "sshd.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      mkdir -p /run/agent-vm
      for arg in $(cat /proc/cmdline); do
        case "$arg" in
          agent_vm_key=*) echo "ssh-ed25519 ''${arg#agent_vm_key=}" > /run/agent-vm/root ;;
        esac
      done
    '';
  };
}
