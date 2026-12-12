# Changelog

## Unreleased

First version, taken from a private NixOS configuration and made generic.

- `agent-read`, `agent-test` and `agent-vm` as `nixosModules`.
- `agent-test` sets `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME` and `XDG_STATE_HOME` under the user's scratch home.
- `agent-vm` is new as a module: the generic part of a host's VM extension (QEMU import, the runner's throwaway key from the kernel command line, root logins on QEMU's address, `curl`).
- `checks.x86_64-linux`: `agent-read`, `agent-test`, `agent-test-isolation` (every refused range for the user and for the build users, fixed-output builds, IPv6, loopback, `hiddenPaths`) and `agent-vm`.
- `agent-test`: `hiddenPaths` also sets `o::---`, so the user's subordinate uids (rootless Podman) cannot read them either.
- `agent-test`: new options `denyAddresses` (extra refused IPv4 addresses and ranges, e.g. the host's public address against NAT reflection) and `allowAllNixUsers` (keeps `"*"` in `nix.settings.allowed-users`).
- `agent-test`: assertions that `nix.settings.auto-allocate-uids` is off and `build-users-group` is `nixbld`.
- `nixpkgs` follows `nixos-26.11`; the container test registry uses `virtualisation.containers.registries.settings`.
- `agent-read` and `agent-test`: read-only option `package`, the forced command the key line runs.
- `checks.x86_64-linux.dispatcher`: both forced commands run without a VM, against stubs for the tools they call.
- `agent-test-isolation`: a `builtin:fetchurl` fixed-output build is refused the VPN range and the host's own address, as the builder-program one is.
