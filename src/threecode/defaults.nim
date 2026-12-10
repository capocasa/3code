## 3code's built-in sandbox default, one literal block per OS.
##
## This is the product's curated table (ripgrep's `default_types.rs`
## shape): the sandbox engine in sandwall ships zero opinions about
## what a developer needs; this table is where 3code says. The table
## is deliberately short: `ask /` does the heavy lifting, so a
## toolchain 3code never named (cargo, go, npm, pip, a JDK under
## $HOME, ...) is not pre-granted and not pre-denied either - the
## first build that touches its cache or binary dir bumps into the ask
## gate and the user grants it with one key, or writes it into a
## project or user policy file for good. Improvements to this list are
## ordinary commits: keep the lines sorted within their tier, keep
## every entry backed by a real run.
##
## Shape:
## * temp dirs and the project dir are writable;
## * ~/.cache is writable because the XDG Base Directory spec defines
##   it as non-essential data (the same reason macOS gets
##   ~/Library/Caches);
## * the version-control user config is readable, because the tools
##   are *fatal* without it: git aborts every invocation when
##   ~/.gitconfig exists but is unreadable (it treats EACCES unlike
##   ENOENT). Those lines mirror git's and mercurial's own documented
##   config search paths, of which the system tier (/etc) is already
##   covered by the sandwall baseline; mercurial and git ride the
##   same tier;
## * ~/.local/bin is read-only: user-installed executables are code,
##   not data, exactly like the system /usr the sandwall baseline
##   already grants;
## * the file tools read a project that uses absolute system paths
##   (shebangs, `/usr/bin/env` in scripts), so the system binary dirs
##   ride explicit readonly lines: the in-process gate for the file
##   tools sees only this table, not the sandwall baseline the bash
##   fence auto-grants.
##
## A rule without a trailing separator is one level (the path and the
## files directly in it); with it, the whole subtree. Every directory
## this table grants is a tree, so every directory line carries the
## separator. `ask /` needs none: the universal root is always the
## whole machine.
##
## The floor is `ask /`: everything the table does not name stays
## closed, but a closed path the agent bumps into offers the user a
## one-key grant instead of a silent denial (sandwall's ask kind; a
## headless session treats ask exactly like deny).
##
## What stays fenced, on purpose: token-bearing files (~/.npmrc,
## ~/.git-credentials, ~/.cargo/credentials, ~/.netrc, ~/.aws, ...)
## and ~/.ssh private keys. Only `~/.ssh/config` and
## `~/.ssh/known_hosts` are readable - so ssh keeps resolving hosts
## and keys - while the keys the prompts answer for stay unread, be
## they an OpenSSH default identity name or one the user named freely
## (`~/.ssh/work_key`): all of `~/.ssh` past those two files is `ask
## /`. A missed allow fails loud (git dies, the user sees it); a
## missed deny fails silent and forever. There is no published "safe
## dotfiles" list to defer to, so the default opens exactly the
## documented lookup paths of the tools it keeps alive, and no more.
## The user extends it the way ripgrep extends its types: a project
## file (`:sandbox allow`, like `--type-add`) or a user baseline file
## (~/.config/3code/sandbox, like RIPGREP_CONFIG_PATH).
##
## Windows keeps the same shape with its temp location; VCS config
## is handled by the caller (streamexec points GIT_CONFIG_GLOBAL at a
## seeded copy of the real ~/.gitconfig in the per-run temp dir, keeping
## HOME at the real user profile while satisfying git's ownership check
## for the separate sandbox user). The trailing `allow *` is not
## optional there, unlike the POSIX line it mirrors: the WFP fence
## installed by `3code setup` blocks every non-loopback connect for the
## sandbox user at the kernel, so egress exists only through the wall
## proxy, and the proxy only runs when the policy names a host. A
## Windows child with no host rules is not "open network", it is
## airgapped.

when defined(windows):
  const defaultPolicyText* = """
ask *:\
allow ~\AppData\Local\Temp\
readonly ~\.ssh\config
readonly ~\.ssh\known_hosts
allow .\
allow *
"""
elif defined(macosx):
  const defaultPolicyText* = """
ask /
allow /tmp/
allow /var/tmp/
allow ./
allow ~/.cache/
allow ~/Library/Caches/
readonly ~/.local/bin/
readonly ~/.gitconfig
readonly ~/.config/git/
readonly ~/.hgrc
readonly ~/.config/hg/
readonly ~/.ssh/config
readonly ~/.ssh/known_hosts
readonly /usr/bin/
readonly /bin/
allow *
"""
else:
  const defaultPolicyText* = """
ask /
allow /tmp/
allow /var/tmp/
allow ./
allow ~/.cache/
readonly ~/.local/bin/
readonly ~/.gitconfig
readonly ~/.config/git/
readonly ~/.hgrc
readonly ~/.config/hg/
readonly ~/.ssh/config
readonly ~/.ssh/known_hosts
readonly /usr/bin/
readonly /bin/
allow *
"""
