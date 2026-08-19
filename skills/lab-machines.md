# Lab Machines — Connection Reference

All machine configuration lives in **`.env`** (see `.env.example` for the
annotated template). The helper script **`lab-ssh.sh`** parses it. Skills never
embed machine names, hosts, credentials, or connection details directly.

## Canonical machine roles

The skills in this repo address three machines by role name:

| Name | OS | Purpose |
|------|----|---------|
| `attacker` | Linux | C2, Docker, payload build / cross-compile, file server |
| `victim` | Windows | Execution target, Windows TTPs, EDR / Defender enabled |
| `inference` | Linux | Local LLM host (Ollama) driving the `/improve` engine |

Point those names at your own hosts, or keep your own naming and map it with
`LAB_ALIAS_` entries.

## .env Format

```bash
# Transport
LAB_TRANSPORT="ssh"          # default (and only shipped) transport
LAB_SSH_PORT=""              # optional — custom SSH port (default 22)
LAB_SSH_KEY=""               # optional — private key; enables key auth
LAB_SSH_OPTS="-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10"

# Machines — one line per machine
# LAB_MACHINE_<key>="user:password|host|os|shell|role"
#
#   key       — machine name, hyphens written as underscores (my_box → my-box)
#   user:pass — SSH credentials; leave the password empty to use key auth
#   host      — IP or hostname (or "-" to resolve by machine name)
#   os        — linux | windows
#   shell     — bash | powershell  (default wrapping for lab_ssh)
#   role      — freeform description

LAB_MACHINE_attacker="<user>:<password>|<attacker-host>|linux|bash|C2, build, Docker"
LAB_MACHINE_victim="<user>:<password>|<victim-host>|windows|powershell|Victim target"
LAB_MACHINE_inference="<user>:<password>|<inference-host>|linux|bash|Ollama host, improve engine"

# Optional aliases — LAB_ALIAS_<alias>="<machine>"
LAB_ALIAS_kali="attacker"
```

To add, rename, or re-host a machine, edit **only** `.env`. Everything else
derives from it.

## Connection Method

The transport is set by `LAB_TRANSPORT` in `.env`. **The default — and the only
implementation shipped with this repo — is plain SSH.**

- **Key auth (recommended).** Set `LAB_SSH_KEY` to a private key path, or leave
  the machine's password field empty to use your SSH agent. The helper then
  calls `ssh -i <key> user@host` and `sshpass` is not needed.
- **Password auth.** If a machine entry carries a password and `LAB_SSH_KEY` is
  unset, the helper uses `sshpass -e ssh user@host`, passing the password via
  the `SSHPASS` environment variable so it never reaches the process list.
  Requires `sshpass` to be installed.

The host is the machine's configured IP/hostname; when a machine's host field is
`-`, the machine's own name is used and resolved via `ssh_config` / `/etc/hosts`
/ DNS.

To add a different transport (WinRM, a jump host, an agent, a cloud connector),
implement it as another branch in `_lab_ssh_exec()` in `lab-ssh.sh` and set
`LAB_TRANSPORT` accordingly — every skill goes through that one function.

## Helper API

```bash
source "${INPULSE_HOME}/skills/lab-ssh.sh"

lab_ssh <machine> "<cmd>"       # runs cmd; auto-wraps in powershell for windows machines
lab_ssh_raw <machine> "<cmd>"   # no shell wrapping
lab_ssh_check <machine>         # connectivity test (returns 0 if OK)
lab_machines                    # list registered machine names
lab_machine_ip <machine>        # print configured host/IP
lab_machine_role <machine>      # print role
lab_machine_os <machine>        # print linux|windows
lab_env <KEY> [default]         # read any other setting out of .env
```

Use `lab_env` for every non-machine setting rather than hardcoding it:

```bash
PUBLISH_REPO=$(lab_env PUBLISH_REPO)
SHODAN_API_KEY=$(lab_env SHODAN_API_KEY)
```

## Exported Variables

Sourcing the helper exports, for every registered machine:

- `$<UPPER_NAME>_IP` — the configured host (only when one is set)
- `$<UPPER_NAME>_USER` — the login user
- `$INPULSE_HOME` — the repository root

So `attacker` yields `$ATTACKER_IP` / `$ATTACKER_USER`, `victim` yields
`$VICTIM_IP` / `$VICTIM_USER`. Use these inside command strings instead of
hardcoding addresses or usernames.

## Sourcing the Helper

Every skill that runs remote commands should include this block:

```bash
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || { echo "[ABORT] lab-ssh.sh not found"; exit 1; }
source "$LAB_SSH"
```

The helper locates `.env` itself — via `$LAB_ENV_FILE`, then `$INPULSE_HOME/.env`,
then `../.env` relative to its own path — so no absolute paths are needed.

## Notes

- `< /dev/null` is appended automatically (prevents stdin consumption).
- Windows machines (shell=powershell) get automatic powershell wrapping via `lab_ssh`. Use `lab_ssh_raw` for raw cmd.
- If a machine is unreachable, the helper returns non-zero and prints an error to stderr.
- Credentials are never echoed, never passed on a command line, and never written to a log.
