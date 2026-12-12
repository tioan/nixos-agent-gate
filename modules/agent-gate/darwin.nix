# agent-gate on nix-darwin: the options and the dispatcher of ./common.nix
# and the key lines. The user is not created: it is an existing account,
# `system.primaryUser` unless services.agentGate.user says otherwise. Remote
# Login and sshd's policy (keys only, AllowUsers, ...) stay the host's
# concern.
{ config, lib, ... }:
let
  cfg = config.services.agentGate;
  fromOption = lib.optionalString (cfg.from != [ ]) '',from="${lib.concatStringsSep "," cfg.from}"'';
in
{
  imports = [ ./common.nix ];

  config = lib.mkMerge [
    (lib.mkIf (config.system.primaryUser != null) {
      services.agentGate.user = lib.mkDefault config.system.primaryUser;
    })
    (lib.mkIf cfg.enable {
      users.users.${cfg.user}.openssh.authorizedKeys.keys = map (
        key: ''restrict${fromOption},command="${cfg.package}/bin/agent-gate" ${key}''
      ) cfg.authorizedKeys;
    })
  ];
}
