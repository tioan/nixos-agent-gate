#!/usr/bin/env bash
# The dispatcher of agent-gate without a VM (runs on Linux and macOS).
# Called from tests/agent-gate-dispatcher.nix, which sets:
#   gate_main      the gate configured like the README's example
#   gate_private   a gate with a private repository (a local file:// URL)
#   gate_relative  scratchDir "relative", logDir "" (both count as unset)
#   gate_abs       absolute scratchDir and logDir
#   gate_hm        scratchDir/logDir unset, home-manager's XDG dirs set
#   gate_hmrel     like gate_hm, but the XDG dirs are relative (unset)
#   dir_*          the directories those gates were built with
#   fixtures       tests/agent-gate-fixtures.py
# First the real gate must pass `suite`; then each mutated copy of it (one
# check removed) must fail, which shows the tests can fail.
set -u

work=$PWD/work
mkdir -p "$work"
unset XDG_CACHE_HOME XDG_STATE_HOME XDG_CONFIG_HOME
# Git of the test itself: a local identity. Its configuration is not touched,
# the hardening test needs the gate to see a real $HOME/.gitconfig.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

fx=$work/fx
mkdir -p "$fx"
limit=$((1024 * 1024))
# Must match unpackedLimit (MiB) and maxMembers in tests/agent-gate-dispatcher.nix.
unpacked=$((2 * 1024 * 1024))
members=50
python3 "$fixtures" "$fx" "$limit" "$unpacked" "$members" || exit 1

# The gates with absolute directories were built with a placeholder root.
# Point them (and the dir_* variables) at a directory of this build.
troot=$work/dirs
mkdir -p "$troot"
for v in dir_src dir_abs_scratch dir_abs_log dir_hm_cache dir_hm_state; do
  eval "$v=\${$v/#\$placeholder/\$troot}"
done
patch_gate() { # <variable holding the gate path>
  eval "src=\$$1"
  sed "s|$placeholder|$troot|g" "$src" >"$work/patched-$1"
  chmod +x "$work/patched-$1"
  if grep -q "$placeholder" "$work/patched-$1"; then
    echo "patch_gate: placeholder left in $1"
    exit 1
  fi
  eval "$1=$work/patched-$1"
}
patch_gate gate_private
patch_gate gate_abs
patch_gate gate_hm
# A repository with one branch, for fetch (and for the control of the
# hardening test). Built where the gates expect it: $dir_src.
rm -rf "$dir_src"
mkdir -p "$dir_src" "$work/githome"
export HOME=$work/githome
git init -q -b main "$dir_src/work"
echo hello >"$dir_src/work/f.txt"
git -C "$dir_src/work" add f.txt
git -C "$dir_src/work" commit -q -m first
git clone -q --bare "$dir_src/work" "$dir_src/src.git"
src_rev=$(git -C "$dir_src/src.git" rev-parse main)

failed=0
bad() {
  echo "FAIL: $*"
  failed=1
}

n=0
# A fresh $HOME per group of checks; $root and $logdir are where the gate puts
# its files when nothing is configured.
newhome() {
  n=$((n + 1))
  export HOME=$work/home$n
  rm -rf "$HOME"
  mkdir -p "$HOME"
  root=$HOME/.cache/agent-gate
  logdir=$HOME/.local/state/agent-gate
}

# run <command line> [stdin file]: the gate as sshd starts it.
run() {
  SSH_ORIGINAL_COMMAND=$1 "$gate" <"${2:-/dev/null}" >"$work/out" 2>"$work/err"
  rc=$?
}
# refused <command line> <text on stderr> [stdin file]
refused() {
  run "$1" "${3:-}"
  if [ "$rc" -ne 64 ] || ! grep -qF -- "$2" "$work/err"; then
    bad "'$1' should be refused with '$2' (exit 64); exit $rc: $(head -c 300 "$work/err")"
  fi
}
# accepted <command line> <text on stdout> [stdin file]
accepted() {
  run "$1" "${3:-}"
  if [ "$rc" -ne 0 ] || ! grep -qF -- "$2" "$work/out"; then
    bad "'$1' should succeed printing '$2'; exit $rc: $(head -c 300 "$work/out") $(head -c 300 "$work/err")"
  fi
}
absent() {
  [ ! -e "$1" ] && [ ! -L "$1" ] || bad "$1 exists: $2"
}
present() {
  [ -e "$1" ] || bad "$1 is missing: $2"
}

# Everything the group `suite` is about; $gate is the gate under test.
suite() {
  failed=0

  newhome
  accepted "selftest" "agent-gate ok"
  for c in "" "bash" "id" "SELFTEST" "selftest;id" "sh" "api/v1/admin"; do
    refused "$c" "not allowed"
  done
  refused "selftest extra" "usage: selftest"
  refused "sync" "usage: sync"
  refused "fetch x" "usage: fetch"
  refused "clean" "usage: clean"
  refused "cleanall x" "usage: cleanall"

  # The word check comes before everything: builtins, the table, and a
  # command whose script would echo the word.
  newhome
  for w in ';' '$(id)' 'a/b' '.hidden' '-x' "a'b" 'a"b' '`id`' 'a&b' 'a|b' '../x' '/etc/passwd' 'a=b' 'a*' 'a>b' 'a\x'; do
    refused "sync $w" "invalid argument"
    refused "clean $w" "invalid argument"
    refused "fetch x $w" "invalid argument"
    refused "fetch x main $w" "invalid argument"
    refused "echo2 $w ok" "invalid argument"
    refused "echo2 ok $w" "invalid argument"
    refused "rest ok $w" "invalid argument"
    refused "selftest $w" "invalid argument"
    [ ! -s "$work/out" ] || bad "'$w' reached a command: $(head -c 200 "$work/out")"
  done
  absent "$root/;" "sync with an invalid word made a tree"

  # A table command must not see the raw request (it would bypass the word
  # check): SSH_ORIGINAL_COMMAND is gone in its script.
  newhome
  accepted "showorig" "unset"

  # A newline in the request does not make a second log line, and the
  # request after it does not run.
  newhome
  run "$(printf 'selftest\nclean x\n2000-01-01T00:00:00Z forged')"
  [ "$(wc -l <"$logdir/gate.log")" -eq 1 ] || bad "a newline made a second log line: $(cat "$logdir/gate.log")"
  grep -qF "forged" "$logdir/gate.log" || bad "log lost the request: $(cat "$logdir/gate.log")"
  run "$(printf 'selftest\001\033[31m')"
  [ "$(wc -l <"$logdir/gate.log")" -eq 2 ] || bad "a control character reached the log"
  ! grep -q "$(printf '\033')" "$logdir/gate.log" || bad "an escape sequence reached the log"

  # sync: a good tree.
  newhome
  accepted "sync t1" "synced $root/t1" "$fx/good.tgz"
  [ "$(cat "$root/t1/a.txt")" = alpha ] || bad "a.txt not unpacked"
  [ "$(cat "$root/t1/d/b.txt")" = beta ] || bad "d/b.txt not unpacked"
  absent "$root/t1/._junk" "._ file kept"
  absent "$root/t1/d/._b.txt" "._ file kept in a directory"
  present "$root/t1/.git" "no git tree"
  present "$root/t1.orig/a.txt" "no .orig copy"
  [ "$(git -C "$root/t1" ls-files | sort | tr '\n' ' ')" = "a.txt d/b.txt run.sh " ] ||
    bad "tracked files: $(git -C "$root/t1" ls-files)"
  [ -x "$root/t1/run.sh" ] || bad "mode of run.sh lost"
  accepted "sync t1" "synced" "$fx/good.tgz"
  # sync: what must be refused leaves no tree (and nothing outside it).
  for f in dotdot:"absolute or .." dotdot-nested:"absolute or .." dotdot-dir:"absolute or .." \
    absolute:"absolute or .." symlink:"links or special" hardlink:"links or special" \
    fifo:"links or special" chardev:"links or special" dotgit:"has a .git" dotgit-upper:"has a .git" dotgit-nested:"has a .git"; do
    a=${f%%:*}
    refused "sync bad" "${f#*:}" "$fx/$a.tgz"
    absent "$root/bad" "$a.tgz left a tree"
    absent "$root/bad.orig" "$a.tgz left a copy"
    absent "$root/escape" "$a.tgz wrote outside the tree"
    absent "$root/../escape" "$a.tgz wrote outside the tree"
    absent "$root/escape-absolute" "$a.tgz wrote outside the tree"
  done
  run "sync garbage" "$fx/garbage.tgz"
  [ "$rc" -ne 0 ] || bad "garbage was accepted"
  absent "$root/garbage" "garbage left a tree"
  # Only a tree of ours is replaced.
  mkdir "$root/plain"
  echo keep >"$root/plain/f"
  : >"$root/someupload"
  refused "sync plain" "not a synced tree" "$fx/good.tgz"
  refused "sync someupload" "not a synced tree" "$fx/good.tgz"
  [ "$(cat "$root/plain/f")" = keep ] || bad "sync replaced a plain directory"
  # sync: the size limit.
  accepted "sync exact" "synced" "$fx/exact.tgz"
  refused "sync over" "upload larger than 1 MiB" "$fx/over-by-one.tgz"
  refused "sync huge" "upload larger than 1 MiB" "$fx/huge.bin"
  absent "$root/over" "an over-limit upload left a tree"
  absent "$root/huge" "an over-limit upload left a tree"
  accepted "sync below" "synced" "$fx/below.tgz"
  ls "$root"/upload.* >/dev/null 2>&1 && bad "upload files left behind: $(ls "$root")"
  # sync: names, total unpacked size and number of members, all from the
  # listing: a refused archive leaves nothing.
  for f in nonascii:"not plain printable ASCII" backslash:"not plain printable ASCII" \
    unpacked-over:"unpacks to more than 2 MiB" unpacked-split-over:"unpacks to more than 2 MiB" \
    members-over:"more than 50 members"; do
    a=${f%%:*}
    refused "sync lim" "${f#*:}" "$fx/$a.tgz"
    absent "$root/lim" "$a.tgz left a tree"
    absent "$root/lim.orig" "$a.tgz left a copy"
  done
  accepted "sync lim" "synced" "$fx/unpacked-exact.tgz"
  accepted "sync lim" "synced" "$fx/members-exact.tgz"
  [ "$(ls "$root/lim" | wc -l)" -eq 50 ] || bad "members-exact.tgz not unpacked completely"

  # fetch: the allowlist, the private repository, git's configuration.
  newhome
  refused "fetch x main notlisted" "repo not allowed: notlisted"
  refused "fetch x main notlisted extra" "usage: fetch"
  absent "$root/.mirror-notlisted.git" "refused repo left a mirror"
  absent "$root/x" "refused repo left a tree"
  refused "fetch x main" "no private repo configured"
  run "fetch x main demo"
  [ "$rc" -ne 0 ] || bad "fetch of an unreachable repo succeeded"
  ! grep -qF "repo not allowed" "$work/err" || bad "demo is on the allowlist: $(cat "$work/err")"
  absent "$root/x" "failed fetch left a tree"
  # Hardening: the user's git configuration rewrites the URL to a local
  # repository and allows file://. The gate must not read it. Control first:
  # without the gate, git follows the rewrite.
  mkdir -p "$HOME"
  cat >"$HOME/.gitconfig" <<EOF
[url "file://$dir_src/src.git"]
	insteadOf = https://127.0.0.1:1/demo.git
[protocol "file"]
	allow = always
EOF
  if ! git ls-remote https://127.0.0.1:1/demo.git >/dev/null 2>&1; then
    bad "control: the insteadOf rewrite does not work, the hardening test proves nothing"
  fi
  run "fetch hard main demo"
  if [ "$rc" -eq 0 ] || [ -e "$root/hard" ]; then
    bad "fetch read the user's git configuration: $(cat "$work/out")"
  fi

  return "$failed"
}

# The private fetch must not read the user's git configuration either: here
# it rewrites the (ssh) URL of the private repository to nothing. Control:
# git itself follows the rewrite, and without it the fetch works. The gate
# under test is $gate; the private repository is reached through a fake ssh
# that runs the command locally (fake_ssh).
private_hardening() {
  newhome
  url=ssh://localhost$dir_src/src.git
  if ! GIT_SSH_COMMAND=$fake_ssh git ls-remote "$url" >/dev/null 2>&1; then
    bad "control: the fake ssh does not reach the repository"
  fi
  cat >"$HOME/.gitconfig" <<EOF
[url "file:///nonexistent/"]
	insteadOf = ssh://localhost/
EOF
  if GIT_SSH_COMMAND=$fake_ssh git ls-remote "$url" >/dev/null 2>&1; then
    bad "control: the insteadOf rewrite does not work, the private hardening test proves nothing"
  fi
  run "fetch h main"
  if [ "$rc" -ne 0 ] || [ ! -e "$root/h/f.txt" ]; then
    bad "private fetch read the user's git configuration: $(head -c 300 "$work/err")"
  fi
  return 0
}

# Things that need a different configuration: run once, with the real gates.
extras() {
  failed=0

  # The command table.
  gate=$gate_main
  newhome
  accepted "echo2 a b" "a b"
  refused "echo2 a" "missing argument"
  refused "echo2" "missing argument"
  refused "echo2 a b c" "too many arguments"
  accepted "rest x" "1"
  accepted "rest x y z" "3"
  refused "rest" "missing argument"
  accepted "hello" "Hello, world!"
  accepted "showroot" "$root"
  echo SECRET >"$work/in"
  accepted "reads" "SECRET" "$work/in"
  run "noin" "$work/in"
  [ ! -s "$work/out" ] || bad "a command without stdin read the client's: $(cat "$work/out")"

  # extraPath: every entry is one quoted word, nothing in it is run.
  newhome
  accepted "selftest" "agent-gate ok"
  ! grep -qF pwned "$work/err" || bad "an extraPath entry was run: $(cat "$work/err")"
  accepted "showpath" ':/nonexistent/odd dir:/nonexistent/$(echo pwned >&2)x'
  ! grep -qF pwned "$work/err" || bad "an extraPath entry was run: $(cat "$work/err")"

  # clean and cleanall.
  newhome
  accepted "sync a" "synced" "$fx/good.tgz"
  accepted "sync b" "synced" "$fx/good.tgz"
  accepted "sync c" "synced" "$fx/good.tgz"
  mkdir "$root/plain"
  echo keep >"$root/plain/f"
  : >"$root/someupload"
  git init -q --bare "$root/.mirror.git"
  git init -q --bare "$root/.mirror-demo.git"
  ln -s "$root/b" "$root/lnk"
  accepted "clean a" "removed $root/a"
  absent "$root/a" "clean left the tree"
  absent "$root/a.orig" "clean left the copy"
  present "$root/b/.git" "clean a touched b"
  refused "clean a" "not synced: a"
  refused "clean plain" "not synced: plain"
  refused "clean someupload" "not synced: someupload"
  refused "clean gate.log" "not synced: gate.log"
  refused "clean lnk" "not synced: lnk"
  refused "clean .mirror.git" "invalid argument"
  refused "clean .." "invalid argument"
  refused "clean a b" "usage: clean"
  refused "clean" "usage: clean"
  present "$root/plain/f" "clean touched a plain directory"
  present "$root/someupload" "clean touched a file"
  present "$root/.mirror.git" "clean touched a mirror"
  present "$logdir/gate.log" "clean touched the log"
  run "cleanall"
  [ "$rc" -eq 0 ] || bad "cleanall failed: $(cat "$work/err")"
  for t in b c; do
    absent "$root/$t" "cleanall left tree $t"
    absent "$root/$t.orig" "cleanall left the copy of $t"
  done
  present "$root/plain/f" "cleanall removed a plain directory"
  present "$root/someupload" "cleanall removed a file"
  present "$root/.mirror.git" "cleanall removed a mirror"
  present "$root/.mirror-demo.git" "cleanall removed a mirror"
  present "$logdir/gate.log" "cleanall removed the log"
  [ -L "$root/lnk" ] || bad "cleanall removed a link"
  run "cleanall" # nothing left, still fine
  [ "$rc" -eq 0 ] || bad "cleanall with no tree left failed: $(cat "$work/err")"

  # The private repository: fetched like sync, the tree is a git tree.
  gate=$gate_private
  newhome
  accepted "fetch p main" "fetched main at $src_rev into $root/p"
  [ "$(cat "$root/p/f.txt")" = hello ] || bad "fetch did not unpack f.txt"
  present "$root/p/.git" "fetched tree is no git tree"
  present "$root/p.orig/f.txt" "fetched tree has no copy"
  present "$root/.mirror.git" "no mirror kept"
  run "fetch q nobranch"
  [ "$rc" -ne 0 ] || bad "fetch of a missing branch succeeded"
  absent "$root/q" "failed fetch left a tree"
  refused "fetch q main notlisted" "repo not allowed: notlisted"
  gate=$gate_private
  private_hardening || failed=1

  # Directories.
  gate=$gate_relative
  newhome
  mkdir -p "$work/cwd"
  (cd "$work/cwd" && SSH_ORIGINAL_COMMAND=selftest "$gate" >/dev/null 2>&1)
  absent "$work/cwd/relative" "a relative scratchDir was used"
  absent "$work/cwd/gate.log" "an empty logDir was used"
  present "$logdir/gate.log" "unset logDir: no log in the XDG default"
  [ "$(stat -c %a "$root")" = 700 ] || bad "scratch dir mode $(stat -c %a "$root")"
  [ "$(stat -c %a "$logdir")" = 700 ] || bad "log dir mode $(stat -c %a "$logdir")"

  gate=$gate_abs
  newhome
  rm -rf "$dir_abs_scratch" "$dir_abs_log"
  accepted "selftest" "agent-gate ok"
  present "$dir_abs_log/gate.log" "absolute logDir not used"
  present "$dir_abs_scratch" "absolute scratchDir not used"
  absent "$root" "default scratch used next to an absolute scratchDir"
  absent "$logdir" "default log used next to an absolute logDir"
  accepted "sync abs" "synced $dir_abs_scratch/abs" "$fx/good.tgz"
  present "$dir_abs_scratch/abs/.git" "tree not in scratchDir"

  gate=$gate_hm
  newhome
  rm -rf "$dir_hm_cache" "$dir_hm_state"
  accepted "selftest" "agent-gate ok"
  present "$dir_hm_state/agent-gate/gate.log" "home-manager stateHome not used"
  present "$dir_hm_cache/agent-gate" "home-manager cacheHome not used"
  absent "$root" "default scratch used next to home-manager's"

  gate=$gate_hmrel
  newhome
  accepted "selftest" "agent-gate ok"
  present "$logdir/gate.log" "relative XDG dir of home-manager was not treated as unset"
  present "$root" "relative XDG dir of home-manager was not treated as unset"

  return "$failed"
}

gate=$gate_main
echo "== real gate"
if ! suite >"$work/suite.log" 2>&1; then
  cat "$work/suite.log"
  echo "the real gate fails its own tests"
  exit 1
fi
if ! extras >"$work/extras.log" 2>&1; then
  cat "$work/extras.log"
  echo "the real gate fails its own tests (extras)"
  exit 1
fi
echo "suite and extras pass"

# Mutations: the same suite on a gate with one protection removed must fail.
mutate() { # <label> <sed expression>
  m=$work/mutant-$1
  cp --no-preserve=mode "$gate_main" "$m"
  chmod +x "$m"
  sed -i -e "$2" "$m"
  if cmp -s "$gate_main" "$m"; then
    echo "mutation ($1) changed nothing: the pattern no longer matches the gate"
    exit 1
  fi
  gate=$m
  if suite >"$work/mutant-$1.log" 2>&1; then
    echo "mutation ($1) SURVIVED: the suite passes without: $3"
    exit 1
  fi
  echo "mutation ($1) rejected: $3 ($(grep -c '^FAIL' "$work/mutant-$1.log") failures)"
}
mutate word 's/|| die "invalid argument"/|| true/' "the word check"
mutate dotdot 's/die "archive has an absolute or \.\. path"/true/' "the .. and absolute path refusal"
mutate links 's/die "archive has links or special files"/true/' "the links and special files refusal"
mutate dotgit 's/die "archive has a \.git"/true/' "the .git refusal"
mutate limit 's/head -c \$((max_upload + 1))/head -c "$max_upload"/' "reading one byte over the limit (silent truncation)"
mutate gitconfig 's/GIT_CONFIG_GLOBAL=\/dev\/null //' "ignoring the user's git configuration in fetch"
mutate allowlist 's/\*) die "repo not allowed: \$repo" ;;/*) url=https:\/\/127.0.0.1:1\/other.git ;;/' "the repo allowlist"
mutate log 's/safe=\${safe\/\/\[^ -~\]\/?}/true/' "sanitising the log line"
mutate rawrequest 's/unset SSH_ORIGINAL_COMMAND/true/' "hiding the raw request from table commands"
mutate ascii 's/die "archive has a name that is not plain printable ASCII"/true/' "the printable ASCII names rule"
mutate unpacked 's/\[\[ \$total -le \$max_unpacked \]\]/true/' "the limit on the unpacked size"
mutate members 's/\[\[ \$members -le [0-9]* \]\]/true/' "the limit on the number of members"
mutate overwrite 's/die "not a synced tree: \$name"/true/' "only replacing trees of our own"
# The same for the private branch of fetch: the gate for the private
# repository with only its git configuration line removed.
m=$work/mutant-privgitconfig
cp --no-preserve=mode "$gate_private" "$m"
chmod +x "$m"
sed -i -e 's/GIT_CONFIG_GLOBAL=\/dev\/null GIT_CONFIG_SYSTEM=\/dev\/null \\$/X_UNUSED=1 \\/' "$m"
if cmp -s "$gate_private" "$m"; then
  echo "mutation (privgitconfig) changed nothing: the pattern no longer matches the gate"
  exit 1
fi
gate=$m
failed=0
private_hardening >"$work/mutant-privgitconfig.log" 2>&1
if [ "$failed" -eq 0 ] && ! grep -q '^FAIL' "$work/mutant-privgitconfig.log"; then
  echo "mutation (privgitconfig) SURVIVED: the test passes without: ignoring the git configuration in the private fetch"
  exit 1
fi
echo "mutation (privgitconfig) rejected: ignoring the git configuration in the private fetch"
echo "all mutations rejected"
rm -rf "$dir_src" "$dir_abs_scratch" "$dir_abs_log" "$dir_hm_cache" "$dir_hm_state"
touch "$out"
