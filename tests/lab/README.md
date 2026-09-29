# Lab helpers

Drive a throwaway test VM from a workstation. The `system-setup` suites
partition disks, edit `/etc/fstab` and rewrite `~/.bashrc`, so they are only
ever run against a VM you are willing to lose — never a host you care about.

## Setup

Two things, neither of them committed:

```bash
echo 'test-user@10.127.1.123' > tests/lab/target      # or export SS_LAB_HOST
ssh-keygen -t ed25519 -N '' -f tests/lab/lab_key      # then install the .pub
ssh-copy-id -i tests/lab/lab_key.pub test-user@10.127.1.123
```

`target`, `lab_key*` and `known_hosts` are all gitignored — the host is
per-operator and the private key must never be committed.

If you would rather use an existing key or agent, skip `lab_key` entirely:
with no `tests/lab/lab_key` present the helpers fall back to your default
identities.

| Variable | Default | Meaning |
|---|---|---|
| `SS_LAB_HOST` | `tests/lab/target` | `user@host` of the VM |
| `SS_LAB_KEY` | `tests/lab/lab_key` | private key; falls back to the agent if absent |
| `SS_LAB_DIR` | `ss` | directory on the VM, relative to its home |

## Use

```bash
tests/lab/push.sh                                   # copy scripts + suites
tests/lab/ssh.sh 'cd ~/ss && bash tests/run-all.sh' # system-setup regression
tests/lab/ssh.sh 'cd ~/ss && bash tests/test-hdd-expand.sh'

tests/lab/ssh.sh 'cd ~/ss/tests/git-utils && bash run-all.sh'   # git-utils regression
```

`push.sh` copies `system-setup`, `git-utils`, `setup` and `command-shortcuts`
to `~/$SS_LAB_DIR/`, the HTTP service to `~/$SS_LAB_DIR/git-utils-http/`,
and every `tests/system-setup/` suite to `~/$SS_LAB_DIR/tests/`. The suites are flat there, so `run-all.sh` looks for
`tests/test-*.sh` on the VM while they live in `tests/system-setup/` here.

The `tests/git-utils/` suites are the exception: they keep their
subdirectory, because `lib.sh` resolves the script under test as
`$HERE/../../git-utils` and the layout has to match the repo's for that to
land on the pushed script.

The git-utils suites need this VM rather than WSL for one reason: `01-core`
and `17-exec-bit` call `git-utils setup`, which runs `sudo`. `sudo` keys its
cached credential to a tty by default, and a non-interactive `wsl.exe` call
has none — so those two suites can only be run somewhere sudo is passwordless.

Fix 50-05 added two more reasons. Suites `33` and `34` run `git-utils-http`
as a process and drive it with `curl` — that works anywhere with `python3`
and `curl`. Suite `35` installs a **real systemd unit** for the service,
watches systemd restart it, and removes it afterwards; it needs both
systemd and passwordless sudo and skips itself out loud without them.
Nothing it installs points outside the disposable `$HOME` the harness
creates, but it is still a system unit on the host, which is one more
reason this is a VM you are willing to lose.

## Why these are in the repo

They are driven from non-interactive shells, so `BatchMode=yes` is
load-bearing: without it a password prompt does not fail, it **hangs**.

They previously lived only in a scratch directory and were lost twice —
including mid-task, which cost an hour of rebuilding rather than testing.
Committing the mechanism and gitignoring the credentials keeps the reusable
part and none of the secret part.
