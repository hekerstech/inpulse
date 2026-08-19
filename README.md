# Hackers Pulse — Content Pipeline

End-to-end workflow for turning a fresh threat-intelligence report into a verified, redacted, and published campaign on GitHub.

## Skill chain

```
╔══════════════════════════════════════════════════════════════════════════════════════╗
║         HACKERS PULSE — END-TO-END CONTENT PIPELINE                                  ║
║         from raw threat-intel URL → live on GitHub                                   ║
╚══════════════════════════════════════════════════════════════════════════════════════╝


┌─────────────────────────────────────────────────────────────────────────────────────┐
│  STAGE 1 — RESEARCH                                                                 │
└─────────────────────────────────────────────────────────────────────────────────────┘

           ┌──────────────────────────┐
   web ──► │  /tidigest [<url>]       │── reads vendor blog (Talos, MS, Mandiant…)
           │                          │── extracts TTPs / IOCs / commands
           │  ─────────────────────── │
           │  Output:                 │
           │  threat-intel/           │
           │    YYYY-MM-DD-name.md    │── written
           │  covered-reports.log     │── appended
           └──────────┬───────────────┘
                      │
                      ▼
       (operator reviews digest, picks one to reproduce)
                      │
                      ▼

┌─────────────────────────────────────────────────────────────────────────────────────┐
│  STAGE 2 — REPRODUCE                                                                │
└─────────────────────────────────────────────────────────────────────────────────────┘

           ┌──────────────────────────────────────────────┐
           │  /adversary-simulation <digest-path>         │
           │                                              │
           │   Phase 0  Init       prereqs, .env creds    │
           │   Phase 1  Analyze    TTP matrix, brief      │
           │   Phase 2  Build      payloads + Sigma rules │
           │              attacker ──► mingw              │
           │                          cross-compile       │
           │              file server :8000               │
           │   Phase 3  Execute    on victim (Win11)      │
           │              run real PEs / PS scripts       │
           │              capture artefacts               │
           │              cleanup                         │
           │   Phase 4  Report     fidelity scorecard,    │
           │              lab/README.md                   │
           │   Phase 5  Prepare    metadata.json,         │
           │              report.md mirror                │
           │  ──────────────────────────────────────────  │
           │  Output:                                     │
           │   content/campaigns/<slug>/                  │
           │     ├── metadata.json                        │
           │     ├── report.md                            │
           │     └── lab/                                 │
           │         ├── README.md      (walkthrough)     │
           │         ├── ttp_analysis.md                  │
           │         ├── state.json                       │
           │         ├── payloads/   (compile-from-source)│
           │         ├── detection/  (sigma/yara/suricata)│
           │         └── evidence/   (capture logs)       │
           └──────────────────────────┬───────────────────┘
                                      │
                                      ▼
       (optional — raise payload fidelity per file)
                                      │
                                      ▼

┌─────────────────────────────────────────────────────────────────────────────────────┐
│  STAGE 2.5 — IMPROVE  (optional, repeat per payload)                                │
└─────────────────────────────────────────────────────────────────────────────────────┘

           ┌──────────────────────────────────────────────┐
           │  /improve <slug> <relpath> ["<prompt>"]      │
           │                                              │
           │   Phase 0  Init       creds, attacker /      │
           │              victim / inference reachable    │
           │              snapshot campaign tree          │
           │   Phase 1  Select     pick file + compose    │
           │              prompt with guard-rail          │
           │              preamble (lab IPs, synthetic    │
           │              markers, cleanup contract)      │
           │   Phase 2  Improve    inference via SSH ──►  │
           │              improve.py → local model        │
           │              (Ollama), stream output,        │
           │              pull file back, atomic replace  │
           │   Phase 3  Validate   build (attacker) /     │
           │              parse (PS, py, …); refuse junk  │
           │   Phase 4  Test       deploy to victim, run  │
           │              README's invocation, capture    │
           │              output, verify Sigma artefacts  │
           │              still fire, mandatory cleanup   │
           │   Phase 5  Triage     small fix → patch in   │
           │              place                           │
           │              large fix → refined prompt,     │
           │              back to Phase 2 (cap = 3)       │
           │   Phase 6  Report     lab/improve.md         │
           │              lab/improve_state.json          │
           │  ──────────────────────────────────────────  │
           │  Output: lab/payloads/<relpath> rewritten    │
           │  Verdict: IMPROVED | IMPROVED + DRIFT |      │
           │           CYCLES_EXHAUSTED | FAILED + RB |   │
           │           IMPROVED + UNTESTED                │
           └──────────────────────────┬───────────────────┘
                                      │
                                      ▼
       (re-run /verify if behaviour changed materially;
        otherwise proceed to /pipeline)
                                      │
                                      ▼

┌─────────────────────────────────────────────────────────────────────────────────────┐
│  STAGE 3 — RELEASE  (orchestrated by /pipeline <slug>)                              │
└─────────────────────────────────────────────────────────────────────────────────────┘

   ┌─────────────────────────────────────────────────────────────────────────────────┐
   │  /pipeline <slug>                                                               │
   │                                                                                 │
   │  ┌──────────────────────────────────────────────────────────────────────────┐  │
   │  │ Phase 1 — /verify <slug>                                                 │  │
   │  │   - re-run lab/README.md walkthrough on attacker + victim                │  │
   │  │   - compare actual vs documented output                                  │  │
   │  │   - mandatory cleanup                                                    │  │
   │  │   Verdict: VERIFIED | VERIFIED_WITH_DRIFT | FAILED                       │  │
   │  │   Writes:  lab/verification.md                                           │  │
   │  │           lab/verification_state.json     (gitignored)                   │  │
   │  └────────────────────────┬─────────────────────────────────────────────────┘  │
   │                           │                                                    │
   │           VERIFIED / VWD ─┤── (FAILED → abort, fix README, re-run)             │
   │                           ▼                                                    │
   │  ┌──────────────────────────────────────────────────────────────────────────┐  │
   │  │ Phase 2 — /redact <slug>                                                 │  │
   │  │   - snapshot whole campaign → .redact-backups/<slug>-<ts>/               │  │
   │  │   - scan for high/medium-confidence secret patterns                      │  │
   │  │   - allowlist: lab IPs, lab usernames, synthetic credentials             │  │
   │  │   - rewrite in place (atomic per file)                                   │  │
   │  │   Verdict: CLEAN | REDACTED | REDACTED + MANUAL_REVIEW                   │  │
   │  │   Writes:  lab/redaction.md                                              │  │
   │  │           lab/redaction_state.json        (gitignored)                   │  │
   │  └────────────────────────┬─────────────────────────────────────────────────┘  │
   │                           │                                                    │
   │           CLEAN / REDACTED┤── (MANUAL_REVIEW → abort, handle by hand)          │
   │                           ▼                                                    │
   │  ┌──────────────────────────────────────────────────────────────────────────┐  │
   │  │ Phase 3 — /push                                                          │  │
   │  │   - operates on content/campaigns/  (the git repo)                       │  │
   │  │   - pre-flight: branch/remote per .env, gitignore intact,                │  │
   │  │                  fast-forward only                                       │  │
   │  │   - pre-commit secret scan (HIGH-confidence patterns)                    │  │
   │  │   - git add . && commit && push <remote> <branch>                        │  │
   │  │   Outcome: NOOP | PUSH COMPLETE (commit <sha>)                           │  │
   │  └────────────────────────┬─────────────────────────────────────────────────┘  │
   │                           │                                                    │
   │  ┌──────────────────────────────────────────────────────────────────────────┐  │
   │  │ Phase 4 — pipeline report                                                │  │
   │  │   Verdict: RELEASED | RELEASED + DRIFT | RELEASED + SKIPS | FAILED at X  │  │
   │  │   Writes:  lab/pipeline.md                                               │  │
   │  │           lab/pipeline_state.json         (gitignored)                   │  │
   │  └──────────────────────────────────────────────────────────────────────────┘  │
   └─────────────────────────────────────────────────────────────────────────────────┘
                              │
                              ▼

┌─────────────────────────────────────────────────────────────────────────────────────┐
│  RESULT                                                                             │
└─────────────────────────────────────────────────────────────────────────────────────┘

   ┌──────────────────────────────────────────────┐
   │  $PUBLISH_HOST/$PUBLISH_REPO/<slug>/         │
   │                                              │
   │  Replication artefacts:                      │
   │   metadata.json      campaign metadata       │
   │   report.md          threat-intel report     │
   │   lab/README.md      lab walkthrough         │
   │   lab/ttp_analysis.md                        │
   │   lab/payloads/...   compile-from-source     │
   │   lab/detection/...  sigma / yara / suricata │
   └──────────────────────────────────────────────┘


┌─────────────────────────────────────────────────────────────────────────────────────┐
│  GITIGNORE BOUNDARY                                                                 │
└─────────────────────────────────────────────────────────────────────────────────────┘

   KEPT in git              IGNORED (operator-side audit, never on GitHub)
   ───────────────          ─────────────────────────────────────────────
   metadata.json            lab/state.json
   report.md                lab/verification.md
   lab/README.md            lab/verification_state.json
   lab/ttp_analysis.md      lab/redaction.md
   lab/payloads/**          lab/redaction_state.json
   lab/detection/**         lab/pipeline.md
                            lab/pipeline_state.json
                            lab/evidence/**
                            *.exe / *.dll / *.pcap / etc.
                            content/campaigns/.redact-backups/**

           ↑ what a stranger gets when they clone               ↑ what stays local
```

## Key invariants flowing through the chain

- **Every stage produces an audit file.** Stage failures leave their own report (`verification.md`, `redaction.md`, `pipeline.md`) so the next operator knows exactly what broke.
- **Every stage is reversible.** Snapshot folders under `.redact-backups/` and `.improve-backups/` give one-command revert.
- **Every stage is gated.** A non-clean verdict aborts `/pipeline`; there is no `--force`.
- **One direction only.** `tidigest → simulate → verify → redact → push`. Sub-skills never mutate prior stages' outputs (except `redact` rewriting in place under snapshot).

## Quick reference

| Skill | Argument | What it does |
|-------|----------|--------------|
| `/tidigest` | `[<url>]` | Find or fetch a threat-intel report, write digest to `threat-intel/YYYY-MM-DD-name.md` |
| `/adversary-simulation` | `<digest-path>` | Build the lab — payloads, detection rules, walkthrough, fidelity scorecard |
| `/improve` | `<slug> <relpath> ["<prompt>"]` | Iterate one payload through the BugTraceAI Apex model on inference; validate + victim-test each cycle (cap = 3) |
| `/verify` | `<slug>` | Re-run the lab walkthrough end-to-end; produce `verification.md` |
| `/redact` | `<slug>` | Scrub operator secrets from the campaign tree (snapshot first) |
| `/push` | (none) | Pre-flight + secret scan + commit + push to `$PUBLISH_REPO` (from `.env`) |
| `/pipeline` | `<slug>` | Orchestrate `verify → redact → push` with strict gating |

## Repository layout

```
inpulse/
├── README.md                               this file
├── .env.example                            annotated config template (committed)
├── .env                                    your filled-in config (gitignored)
├── skills/                                 skill definitions
│   ├── lab-ssh.sh                          lab connection helper (reads .env)
│   ├── lab-machines.md                     lab connection reference
│   │
│   ├── tidigest/                           ── content pipeline ──
│   ├── adversary-simulation/
│   ├── improve/
│   ├── verify/
│   ├── redact/
│   ├── push/
│   ├── pipeline/
│   │
│   ├── cve/                                ── research ──
│   ├── vuln/
│   ├── hunt/
│   ├── poc/
│   ├── shodan/
│   │
│   ├── checklist/                          ── support ──
│   └── av-evasion-techniques/
├── threat-intel/                           digests written by /tidigest
├── covered-reports.log                     audit log of digested reports
└── content/campaigns/                      source-of-truth campaign tree (git repo)
    ├── .git/                               what /push publishes to GitHub
    ├── .gitignore                          enforces operator-side file ignores
    ├── .redact-backups/                    /redact snapshots (gitignored)
    └── <slug>/...                          one directory per campaign
```

Skills are loaded by Claude Code from `.claude/skills/`; symlink or copy
`skills/` there. The helper resolution in every skill checks both locations.

## Configuration

Everything environment-specific — machine names, hosts, credentials, transport,
paths, publish target, API keys — lives in **`.env`**. No host, IP, username,
password, token, or repository name is hardcoded anywhere in this repo.

```bash
cp .env.example .env
$EDITOR .env
```

`.env.example` documents every key. The minimum to get running:

| Key | What it is |
|-----|-----------|
| `INPULSE_HOME` | Path to this checkout (auto-detected if omitted) |
| `LAB_MACHINE_attacker` | Linux build / C2 host — `user:pass\|host\|linux\|bash\|role` |
| `LAB_MACHINE_victim` | Windows execution target — `user:pass\|host\|windows\|powershell\|role` |
| `LAB_MACHINE_inference` | Local LLM host driving `/improve` (only needed for `/improve`) |
| `PUBLISH_REPO` | `<owner>/<repo>` that `/push` publishes campaigns to |

`.env` is gitignored. Keep real credentials there and nowhere else.

### External dependency: `improve.py`

`/improve` (and the optional improve loop in `/poc`) drives a local LLM through
a small Python script on the inference host:

```
${IMPROVE_ENGINE_DIR}/improve.py
```

**That script is operator-supplied — it is not in this repo.** It is a thin,
model-specific driver around a local Ollama endpoint; all the prompt
engineering, chunking policy, validation, and lab-boundary guard-rails live in
`skills/improve/SKILL.md`. Swapping models or inference backends means rewriting
`improve.py` alone.

Write one against the CLI contract documented in `skills/improve/SKILL.md`
(*`improve.py` IS OPERATOR-SUPPLIED — IT IS NOT IN THIS REPO*), then point
`IMPROVE_ENGINE_DIR` / `IMPROVE_ENGINE_PYTHON` / `IMPROVE_MODEL` at it. In
short: it takes `--region`, `--prompt`, `--output` (plus optional `--context`,
`--region-only`, `--no-thinking`, `--max-tokens`, `--min-output-bytes`),
sanitises the model's output itself, and exits 2 without writing anything when
the generation collapses.

Everything except `/improve` works without it. `/poc` warns and skips its
improve loop.

## Lab infrastructure

Three machines, all addressed by role name. Their hosts and credentials come
from `.env`; the diagram below uses the variables the helper exports.

```
┌────────────────────────┐             ┌────────────────────────┐
│  attacker              │             │  victim                │
│  $ATTACKER_IP          │  ◄───────►  │  $VICTIM_IP            │
│  Linux                 │    HTTP     │  Windows               │
│                        │    :8000    │  PowerShell            │
│  Build host:           │             │                        │
│   mingw-w64            │             │  Victim host:          │
│   python3              │             │   payload exec         │
│  File server           │             │   artefact gen         │
│  C2 / Docker           │             │   EDR enabled          │
└────────────────────────┘             └────────────────────────┘
             ▲
             │  (only used by /improve)
             ▼
┌────────────────────────┐
│  inference                                                    │
│  $INFERENCE_IP                                                │
│  Linux + GPU           │
│  Ollama + improve.py   │
└────────────────────────┘
```

**Transport.** Set by `LAB_TRANSPORT` in `.env`. **The default — and the only
implementation shipped here — is plain SSH.**

- *Key auth (recommended).* Set `LAB_SSH_KEY` to a private key path, or leave a
  machine's password field empty to use your SSH agent. `sshpass` is not needed.
- *Password auth.* If a machine entry carries a password and `LAB_SSH_KEY` is
  unset, the helper uses `sshpass -e ssh`, passing the password via the `SSHPASS`
  environment variable so it never appears in the process list.

A machine whose host field is `-` is reached by its own name, resolved through
`ssh_config` / `/etc/hosts` / DNS. To add a different transport, implement it in
`_lab_ssh_exec()` in `skills/lab-ssh.sh` — every skill goes through that one
function. Full reference: `skills/lab-machines.md`.

## Secret boundary

- **`.env` is the only place real values live.** It is gitignored and never
  copied into a campaign tree.
- **`/redact` runs before `/push`.** It scans the campaign tree for
  high-confidence secret patterns and rewrites in place under a snapshot,
  allowlisting the lab's own RFC1918 addresses and configured lab usernames.
- **`/push` re-scans before committing** and refuses on any high-confidence hit,
  on a wrong remote, on a non-fast-forward, or on a detached HEAD.
- **Tokens are never logged.** Any token in a remote URL or in git's stderr is
  masked to `<TOKEN>` before it reaches the console.
