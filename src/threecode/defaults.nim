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
## * OS baseline paths (system binaries, shared libraries, system config,
##   and required device nodes like /dev/null and /dev/ptmx) are listed
##   directly in this table instead of being silently auto-added by the
##   sandbox engine: what the user sees in the policy is the complete set
##   of grants enforced by both the in-process file-tool gate and the OS
##   sandbox, and removing a line removes that grant;
## * temp dirs (`$tmp`, `$usertmp`) and the project dir are writable: the
##   tokens resolve per OS when the policy is parsed, so `$tmp` is the
##   platform temp dir (getTempDir: `$TMPDIR`, else `/tmp`; `%TEMP%` on
##   Windows) and `$usertmp` the user's own (`getUserTempDir`: `$TMPDIR`,
##   else `/tmp/user/<uid>` when that is a real directory owned by the user
##   on Linux, `/var/folders/...` on macOS, `%LOCALAPPDATA%\Temp` on
##   Windows), falling back to `$tmp`;
## * the cache dir (`$cache`) is writable because the XDG Base Directory
##   spec defines it as non-essential data (`~/.cache` on Linux,
##   `~/Library/Caches` on macOS, `%LOCALAPPDATA%\Cache` on Windows);
## * the version-control user config is readable, because the tools
##   are *fatal* without it: git aborts every invocation when
##   ~/.gitconfig exists but is unreadable (it treats EACCES unlike
##   ENOENT). Those lines mirror git's and mercurial's own documented
##   config search paths; mercurial and git ride the same tier;
## * the user bin dir (`$bin`) is read-only: user-installed executables
##   are code, not data, matching the system binary directories.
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
## for the separate sandbox user). The trailing `ask %` floors all
## network hosts at interactive ask (`%` means all hostnames, following
## SQL/MySQL host-ACL precedent so it never reads like a file glob; bare
## `*` stays accepted as a deprecated alias). On Windows the WFP fence
## blocks every non-loopback connect for the sandbox user at the kernel,
## so egress exists only through the wall proxy, which `ask %` arms on
## every platform.

when defined(windows):
  const baselinePolicyText* = """
readonly C:\Windows
readonly C:\Program Files
readonly C:\Program Files (x86)
"""
  const defaultPolicyText* =
    "ask *:\\\n" &
    baselinePolicyText & """
allow $usertmp
readonly ~\.ssh\config
readonly ~\.ssh\known_hosts
allow .\
ask %
"""
elif defined(macosx):
  const baselinePolicyText* = """
readonly /usr
readonly /bin
readonly /sbin
readonly /etc
readonly /System
readonly /Library
readonly /opt
readonly /Applications
readonly /private/var/db/timezone
readonly /private/var/db/dyld
readonly /private/etc
readonly /private/tmp
readonly /private/var/tmp
readonly /dev/zero
readonly /dev/random
readonly /dev/urandom
allow /dev/null
allow /dev/ptmx
"""
  const defaultPolicyText* =
    "ask /\n" &
    baselinePolicyText & """
allow $usertmp
allow $tmp
allow /tmp
allow /var/tmp
allow ./
allow ~/.cache
allow $cache
readonly $bin
readonly ~/.gitconfig
readonly ~/.config/git
readonly ~/.hgrc
readonly ~/.config/hg
readonly ~/.ssh/config
readonly ~/.ssh/known_hosts
ask %
"""
else:
  const baselinePolicyText* = """
readonly /usr
readonly /bin
readonly /sbin
readonly /lib
readonly /lib64
readonly /lib32
readonly /etc
readonly /proc
readonly /sys
readonly /dev/zero
readonly /dev/random
readonly /dev/urandom
readonly /dev/dri
readonly /dev/shm
allow /dev/null
allow /dev/ptmx
"""
  const defaultPolicyText* =
    "ask /\n" &
    baselinePolicyText & """
allow $usertmp
allow $tmp
allow /var/tmp
allow ./
allow $cache
readonly $bin
readonly ~/.gitconfig
readonly ~/.config/git
readonly ~/.hgrc
readonly ~/.config/hg
readonly ~/.ssh/config
readonly ~/.ssh/known_hosts
ask %
"""
