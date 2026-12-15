# Changelog

## v0.1.0 – 2026-12-13

First version, taken from a private NixOS configuration and made generic.

- `agent-read`, `agent-test` and `agent-vm` as `nixosModules`.
- `agent-test` sets `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME` and `XDG_STATE_HOME` under the user's scratch home.
- `agent-vm` is new as a module: the generic part of a host's VM extension (QEMU import, the runner's throwaway key from the kernel command line, root logins on QEMU's address, `curl`).
- `checks.x86_64-linux`: `agent-read`, `agent-test`, `agent-test-isolation` (every refused range for the user and for the build users, fixed-output builds, IPv6, loopback, `hiddenPaths`) and `agent-vm`.
- `agent-test`: `hiddenPaths` also sets `o::---`, so the user's subordinate uids (rootless Podman) cannot read them either.
- `agent-test`: new options `denyAddresses` (extra refused IPv4 addresses and ranges, e.g. the host's public address against NAT reflection) and `allowAllNixUsers` (keeps `"*"` in `nix.settings.allowed-users`).
- `agent-test`: assertions that `nix.settings.auto-allocate-uids` is off and `build-users-group` is `nixbld`.
- `nixpkgs` follows `nixos-26.11`; the container test registry uses `virtualisation.containers.registries.settings`.
- `agent-gate` as `nixosModules.agent-gate` and `darwinModules.agent-gate`: one SSH key that runs `selftest`, `sync`, `fetch`, `clean`, `cleanall` and the commands defined in `services.agentGate.commands`, and nothing else. The word check on every argument comes first and cannot be turned off.
- `agent-gate`: options `user`, `authorizedKeys`, `from`, `scratchDir`/`logDir` (XDG defaults, home-manager's directories if present, relative or empty counts as unset), `uploadLimit`, `extraPath`, `fetch.publicRepos`, `fetch.private`, and the read-only `package` (the dispatcher; the dispatcher tests need it).
- `agent-gate`: an upload over the limit is refused instead of cut short, a request's non-printable characters are replaced in the log, `sync` and `fetch` replace only trees of their own, and an archive with a `.git` is refused.
- `agent-gate`: `sync` and `fetch` refuse archive names that are not printable ASCII (or contain a backslash) and limit the total unpacked size (`unpackedLimit`) and the number of members (`maxMembers`) from the listing, before unpacking.
- `agent-gate`: the private branch of `fetch` ignores the user's global and system git configuration and allows ssh only, like the public branch; `extraPath` entries are quoted.
- `agent-gate`: a command of the table no longer gets `SSH_ORIGINAL_COMMAND`; it sees the checked words only, so a script cannot read the raw request and bypass the word check.
- `checks`: `agent-gate` (VM test, two nodes), `agent-gate-dispatcher` (no VM, `x86_64-linux` and `aarch64-darwin`, with removed-protection copies that must fail), `agent-gate-darwin-eval` and `agent-gate-broken-from`, `-restrict`, `-allowlist` (the VM test with a protection broken on purpose).
- New inputs `nixpkgs-darwin` and `nix-darwin` (`nix-darwin-26.11`), used by the nix-darwin check only.
- `agent-read` and `agent-test`: read-only option `package`, the forced command the key line runs.
- `checks.x86_64-linux.dispatcher`: both forced commands run without a VM, against stubs for the tools they call.
- `agent-test-isolation`: a `builtin:fetchurl` fixed-output build is refused the VPN range and the host's own address, as the builder-program one is.
