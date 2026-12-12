# Changelog

## Unreleased

First version, taken from a private NixOS configuration and made generic.

- `agent-read`, `agent-test` and `agent-vm` as `nixosModules`.
- `agent-test` sets `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME` and `XDG_STATE_HOME` under the user's scratch home.
- `agent-vm` is new as a module: the generic part of a host's VM extension (QEMU import, the runner's throwaway key from the kernel command line, root logins on QEMU's address, `curl`).
- `checks.x86_64-linux`: `agent-read`, `agent-test`, `agent-test-isolation` (every refused range for the user and for the build users, fixed-output builds, IPv6, loopback, `hiddenPaths`) and `agent-vm`.
