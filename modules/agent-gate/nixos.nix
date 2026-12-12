# agent-gate on NixOS: the options and the dispatcher of ./common.nix, the
# system user, and the key lines. sshd itself (services.openssh.enable and
# its policy) stays the host's concern.
{ config, lib, ... }:
let
  cfg = config.services.agentGate;
  fromOption = lib.optionalString (cfg.from != [ ]) '',from="${lib.concatStringsSep "," cfg.from}"'';
in
{
  imports = [ ./common.nix ];

  config = lib.mkIf cfg.enable {
    users.groups.${cfg.user} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      description = "agent gate (nixos-agent-gate agent-gate)";
      # The default scratch and log directories live below the home.
      home = "/var/lib/${cfg.user}";
      createHome = true;
      # sshd runs the forced command through the login shell, so it needs a
      # real one; the key line never lets the client choose what it runs.
      useDefaultShell = true;
      openssh.authorizedKeys.keys = map (
        key: ''restrict${fromOption},command="${cfg.package}/bin/agent-gate" ${key}''
      ) cfg.authorizedKeys;
    };
  };
}
