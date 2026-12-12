# nixos-agent-gate

SSH users for an AI coding agent on NixOS. Each user has one key, and the key
line is `restrict,command="<script>"`: no pty, no forwarding, no shell. Whatever
the client asks for arrives in `SSH_ORIGINAL_COMMAND`, and the script runs a
request from a fixed list or refuses. Every argument is a plain word.

| Module | What the agent can do |
|---|---|
| `agent-read` | Read-only questions to VictoriaMetrics (`query`, `query_range`), vmalert (`alerts`) and VictoriaLogs (`journal <host> <unit>`, allowlisted units only). |
| `agent-test` | Run NixOS VM tests as an untrusted Nix client over `ssh-ng`, OCI images as rootless Podman smoke tests (`ctest`), and throwaway VMs (`vm-start`, `vm`, `vm-stop`). |
| `agent-vm` | Turns a NixOS configuration into the QEMU VM that `agent-test` boots. |

The modules are the two ends of a gate: a host the agent can reach (it has the
agent's key and forwards each request over SSH) and the hosts behind it. They
do not depend on any particular gate.

## Use

```nix
{
  inputs.agent-gate.url = "github:tioan/nixos-agent-gate";
  # ...
  modules = [ agent-gate.nixosModules.agent-read ];
}
```

### agent-read

```nix
services.agentRead = {
  enable = true;
  authorizedKeys = [ "ssh-ed25519 AAAA... agent" ];
  from = [ "10.0.0.0/8" ]; # the key works from these addresses only
  metrics.url = "http://127.0.0.1:8428";
  alerts.urls.metrics = "http://127.0.0.1:8880";
  logs = {
    url = "http://127.0.0.1:9428";
    hosts = [ "web1" "db1" ];
    # Allowlist, not denylist: add a unit only after checking its log
    # holds no secrets.
    units = [ "nixos-upgrade.service" "acme-*.service" ];
  };
};
```

Requests go to fixed paths (`/api/v1/query`, `/api/v1/query_range`,
`/api/v1/alerts`, `/select/logsql/query`); VictoriaMetrics' admin endpoints on the
same port stay out of reach. Every request, and the expression on stdin, is
logged to the journal (tag `agent-read`).

### agent-test

```nix
services.agentTest = {
  enable = true;
  authorizedKeys = [ "ssh-ed25519 AAAA... agent-test" ];
  from = [ "10.0.0.0/8" ];
  hiddenPaths = [ "/srv/private" ]; # no rights for the user, none for "other"
  # denyAddresses = [ "198.51.100.7" ]; # the host's own public address, see below
};
networking.nftables.enable = true; # required: the network rules
```

What keeps the user in bounds, besides the word checks:

- Everything of the user runs in its user slice with CPU and memory caps; the
  `nix-daemon` gets the same caps.
- Its home, the Podman storage and the VM disks live on a loop-mounted ext4
  image of `scratchSize`.
- Its outgoing traffic (and so that of pasta and QEMU's user network) reaches the
  internet only: no private, CGNAT, link-local or multicast range, none of the
  host's own addresses, no IPv6, and on loopback only DNS and the forward ports.
- The same rules hold for the nix-daemon's build users (`nixbld`): a
  fixed-output build runs in the host's network, and its hash is checked only
  afterwards.
- One container test at a time, none while a VM test builds; at most `maxVms`
  VMs, each stopped after `vm.maxRuntime`.

Things to know before you enable it:
- `hiddenPaths` sets `u:<user>:---` and `o::---` on each path. The second part
  is needed: code running as the user can act as one of its subordinate uids
  (rootless Podman, setuid `newuidmap`), and no ACL names those 65536 uids, so
  they count as "other". Other users lose access to a hidden path unless they
  own it, share its group or have an ACL entry.
- `denyAddresses` takes IPv4 addresses or ranges that are refused on top of
  the private ranges. Put the host's own public address and the network's
  there: a router that does NAT reflection (hairpin) sends a connection to the
  public address back into the LAN, which counts as "internet" otherwise. Do not
  list addresses inside the built-in ranges; nftables rejects overlapping
  intervals.
- The build-user rule matches the group `nixbld`. The module asserts that
  `nix.settings.auto-allocate-uids` is off and `build-users-group` is `nixbld`.
- The module sets `nix.settings.allowed-users = [ "<user>" ]`, which replaces
  the NixOS default `[ "*" ]`: on a host without a list of its own, other
  non-trusted users lose access to the nix-daemon. Set
  `services.agentTest.allowAllNixUsers = true` to add `"*"` again.

Whoever holds the key can run any code as this user (that is what running an
image or a VM means) and any sandboxed build. The key's protection is the
boundary; the request list limits mistakes.

### agent-vm

```nix
vm = (host.extendModules { modules = [ agent-gate.nixosModules.agent-vm ]; }).config.system.build.vm;
```

Build that on the test host's store (`nix build --store ssh-ng://agent-test`)
and pass the store path to `vm-start <id> <host> <path>`. The module sets only what
the contract needs (see its header); disk encryption, secure boot, provider
networking and units that need hardware stay in the host's own extension module.

## Tests

`nix flake check` on `x86_64-linux` runs:

| Check | What it covers |
|---|---|
| `agent-read` | Answers, allowlist, refused words, no forwarding, `from=`. |
| `agent-test` | `ssh-ng` builds as an untrusted client, a container test against a local registry, the lock, VM plumbing, refused requests, `clean`. |
| `agent-test-isolation` | The network rules range by range for the user and for the build users, real fixed-output builds (builder program and `builtin:fetchurl`), IPv6, loopback, `hiddenPaths` (also for the user's subordinate uids), `denyAddresses`. |
| `dispatcher` | The forced commands of `agent-read` and `agent-test` (their read-only `package` options) without a VM, with stubs for curl, logger, ssh, podman, systemctl and nix: every refused request exits 64 and reaches no tool, every accepted one makes the expected call. |
| `agent-vm` | The module builds to `bin/run-<host>-vm`; the key unit turns `agent_vm_key=` into an authorized key. |

The VM tests need KVM.

## Licence

MIT, see `LICENSE`.
