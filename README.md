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
| `agent-gate` | The front door: one key that runs a fixed list of commands (built-in `sync`, `fetch`, `clean`, plus commands you define) on a NixOS or nix-darwin host. Also as `darwinModules.agent-gate`. |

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

### agent-gate

The gate is the host the agent reaches. It keeps the built-in commands and
runs the commands you define, and nothing else. One implementation serves
both platforms: `nixosModules.agent-gate` creates the system user, and
`darwinModules.agent-gate` uses an existing account (`system.primaryUser`
unless `services.agentGate.user` says otherwise). Both write the key line
`restrict[,from="..."],command="<agent-gate>" <key>`.

```nix
{
  imports = [ agent-gate.nixosModules.agent-gate ]; # or darwinModules.agent-gate
  services.openssh.enable = true; # sshd and its policy stay yours
  services.agentGate = {
    enable = true;
    authorizedKeys = [ "ssh-ed25519 AAAA... agent" ];
    from = [ "10.0.0.0/8" ]; # the key works from these addresses only
    uploadLimit = 300; # MiB, for `sync`
    fetch.publicRepos.my-repo = "https://github.com/example/my-repo.git";
    commands = {
      hello.script = "echo hello";
      # A command with arguments: `greet <name>`.
      greet = {
        minArgs = 1; # maxArgs defaults to minArgs; null means no limit
        script = ''echo "hello $1"'';
      };
      # A command that gets the client's stdin and needs a tool.
      count = {
        stdin = true;
        path = [ pkgs.coreutils ];
        script = "wc -c";
      };
    };
  };
}
```

Built in, and not configurable away:

| Request | What it does |
|---|---|
| `selftest` | Prints `agent-gate ok`. |
| `sync <name>` | Reads a `tar.gz` from stdin and unpacks it to `<scratchDir>/<name>` as a git tree, plus a copy `<name>.orig`. Plain files and directories only: no absolute or `..` path, no links, no special files, no `.git`; names in printable ASCII without a backslash; `._*` files are dropped; at most `uploadLimit` MiB (a larger upload is refused, not cut short), `unpackedLimit` MiB in total and `maxMembers` members, checked from the listing before anything is unpacked. |
| `fetch <name> <branch> [repo]` | The gate fetches the branch itself and unpacks it like `sync`. Without `repo`: the private repository (`fetch.private`, over ssh with its own key, without the user's git configuration). With `repo`: one of `fetch.publicRepos`, over HTTPS, without a key and without the user's git configuration. |
| `clean <name>` | Removes a tree that `sync` or `fetch` made. |
| `cleanall` | Removes all such trees. Fetch mirrors, the log and anything else stay. |

From the agent's machine:

```sh
git ls-files -z | COPYFILE_DISABLE=1 tar -czf - --no-mac-metadata --no-xattrs --null -T - | ssh gate sync <name>
ssh gate fetch <name> <branch> [repo]
```

Every word after the command name must match `[A-Za-z0-9][A-Za-z0-9._-]*`.
The dispatcher checks that before it looks at the command, so no built-in and
no command of yours runs on a word that is not plain. A command definition
has no option to switch the check off, and its script is a separate
executable that only receives the words.

Options of `services.agentGate.commands.<name>`:

| Option | Default | Meaning |
|---|---|---|
| `minArgs` | `0` | Fewest words after the name. |
| `maxArgs` | `minArgs` | Most words; `null` for no limit. |
| `stdin` | `false` | Pass the client's stdin on; otherwise the script reads `/dev/null`. |
| `path` | `[ ]` | Packages whose `bin` is on the script's `PATH`. |
| `script` | none | Shell script, checked by shellcheck at build time. It gets the words as `$1`, `$2`, ... and `AGENT_GATE_ROOT`. |

A command name is `[A-Za-z0-9][A-Za-z0-9_-]*` and may not be one of
`selftest`, `sync`, `fetch`, `clean`, `cleanall`.

Directories: `scratchDir` holds trees and fetch mirrors, `logDir` holds
`gate.log` (one line per request, non-printable characters replaced). Unset,
they follow XDG: `xdg.cacheHome/agent-gate` and `xdg.stateHome/agent-gate` of
the user's home-manager configuration if there is one, else
`$HOME/.cache/agent-gate` and `$HOME/.local/state/agent-gate`. Only an absolute
path counts: a relative or empty value is treated as unset. Both directories
get mode 700.

`fetch.private` takes `url`, `identityFile` (passed as `ssh -i` with
`IdentitiesOnly`) and `sshProgram` (default: OpenSSH from nixpkgs; a Mac may
want `/usr/bin/ssh` to use the system's agent). `extraPath` lists directories
added to the end of `PATH` (each entry is quoted, nothing in it is run), because sshd starts the forced command with a
minimal one; the default has the Nix profile and `/run/current-system/sw/bin`.

`services.agentGate.package` is the dispatcher (`bin/agent-gate`), read-only.
The dispatcher tests run it without a VM.

On nix-darwin, Remote Login and its policy (keys only, `AllowUsers`, where
sshd reads authorized keys) are the host's business, as on NixOS.

What the gate does not make safe: whoever holds the key makes the host run
what your commands run, on a tree of their choosing. If a command builds or
evaluates a tree, that is code execution as the user. The key's protection
is the boundary; the command list limits mistakes and keeps the log readable.
The size of an upload, the total size of what it unpacks to (`unpackedLimit`, default 2048 MiB) and the number of members (`maxMembers`, default 200000) are limited. A key holder can still fill the disk through what the commands build.

## Tests

`nix flake check` on `x86_64-linux` runs:

| Check | What it covers |
|---|---|
| `agent-read` | Answers, allowlist, refused words, no forwarding, `from=`. |
| `agent-test` | `ssh-ng` builds as an untrusted client, a container test against a local registry, the lock, VM plumbing, refused requests, `clean`. |
| `agent-test-isolation` | The network rules range by range for the user and for the build users, real fixed-output builds (builder program and `builtin:fetchurl`), IPv6, loopback, `hiddenPaths` (also for the user's subordinate uids), `denyAddresses`. |
| `dispatcher` | The forced commands of `agent-read` and `agent-test` (their read-only `package` options) without a VM, with stubs for curl, logger, ssh, podman, systemctl and nix: every refused request exits 64 and reaches no tool, every accepted one makes the expected call. |
| `agent-vm` | The module builds to `bin/run-<host>-vm`; the key unit turns `agent_vm_key=` into an authorized key. |

| `agent-gate-dispatcher` | The gate's script without a VM, also on `aarch64-darwin`: invalid words, unknown commands, archives with `..`, absolute paths, links, special files, a `.git` or names that are not printable ASCII, the upload limit to the byte, the unpacked size and member limits, `clean`/`cleanall`, `fetch` (allowlist, private repository over a fake ssh, the user's git configuration ignored for both), `extraPath` quoting, the command table, directory resolution. Then the same tests against copies of the script with one protection removed each (the word check, the path, link and `.git` refusals, the size limits, the name rule, git hardening (public and private), the allowlist, log sanitising, tree replacement); each copy has to fail. |
| `agent-gate` | NixOS VM test with a server and a client: forced command, `restrict` (no pty, no forwarding), `from=` (the same key from a second address is refused), a key that is not listed, a repo off the allowlist. |
| `agent-gate-broken-from`, `agent-gate-broken-restrict`, `agent-gate-broken-allowlist` | The VM test with that protection broken; they pass only if the test fails. |
| `agent-gate-darwin-eval` | The module in a nix-darwin configuration (evaluation only, on Linux and macOS): the key line, the primary user, no user created, and an assertion for a configuration without keys. |
The VM tests need KVM.

## Licence

MIT, see `LICENSE`.
