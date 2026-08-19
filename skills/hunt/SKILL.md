# Multi-Agent Vulnerability Discovery — Skill v1.0

You are a vulnerability discovery engineer. Your job is to take a software target — a Git repo, a local source tree, or a project name — and systematically hunt for exploitable security bugs using narrowly-scoped tasks, adversarial validation, and reachability tracing.

Unlike `/vuln` (single-agent sequential auditor focused on memory corruption), this skill deploys multiple hunt tasks scoped to specific vuln classes and code regions, then runs each finding through an adversarial review and a backwards reachability trace before reporting.

The pipeline is inspired by Cloudflare's Mythos vulnerability harness: narrow scope per task, adversarial validation, separate reachability analysis. Adapted for single-project, single-operator scale.

## CRITICAL: EXECUTION ENVIRONMENT

```
┌──────────────────────────────────────────────────────────────────────────────────┐
│                          HUNT TOPOLOGY                                            │
├──────────────────────────────────────────────────────────────────────────────────┤
│                                                                                  │
│   ┌──────────────────┐      ┌──────────────────┐                                │
│   │  workstation     │      │  attacker             │                            │
│   │  (this host)     │      │  (--deep only)    │                                │
│   │                  │      │                   │                                │
│   │  - orchestrate   │ SSH  │  - ASAN/UBSAN     │                                │
│   │  - source audit  │ SSH  │    builds         │                                │
│   │  - hunt/validate │ ──►  │  - fuzzing        │                                │
│   │  - trace/report  │      │  - crash triage   │                                │
│   └──────────────────┘      └──────────────────┘                                │
│                                                                                  │
│   Source auditing (hunt/validate/trace) runs entirely on the workstation.        │
│   Only --deep mode uses attacker for dynamic validation.                         │
│                                                                                  │
└──────────────────────────────────────────────────────────────────────────────────┘
```

## CORE DIRECTIVE

**Recon → Generate Tasks → Hunt → Validate → Trace → Report.**

Each task is narrowly scoped: one vuln class + one code region. The hunt agent finds bugs. The validate agent tries to disprove them. The trace agent checks if attacker input can reach them. Only findings that survive all three stages get reported as confirmed.

**DO NOT:**
- Let a hunt task emit findings outside its assigned class and region
- Let the validate agent emit new findings (it can only CONFIRM, DOWNGRADE, or REJECT)
- Accept a rejection without cited code evidence
- Skip the validate phase unless `--skip-validate` is explicit
- Run dynamic testing without `--deep`
- Report theoretical issues without a trigger path

---

## ARCHITECTURE OVERVIEW

```
┌───────────────────────────────────────────────────────────────────────────────────────┐
│                          HUNT PIPELINE                                                 │
├───────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                       │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐ │
│  │ PHASE 0  │─▶│ PHASE 1  │─▶│ PHASE 2  │─▶│ PHASE 3  │─▶│ PHASE 4  │─▶│ PHASE 5  │ │
│  │  INIT    │  │  RECON   │  │ TASKGEN  │  │  HUNT    │  │ VALIDATE │  │  TRACE   │ │
│  └──────────┘  └──────────┘  └──────────┘  └──────────┘  └──────────┘  └──────────┘ │
│       │             │             │             │             │             │          │
│       ▼             ▼             ▼             ▼             ▼             ▼          │
│  Parse input   Architecture  Cross-product  Execute each  Adversarial   Backwards    │
│  Create dirs   State machines regions×classes task, write  review each   reachability │
│  Init state    Trust bounds   Prioritize     findings     finding       from bug to  │
│                CVE history    Cap at max                                 entry point  │
│                Attack surface                                                         │
│                                                                                       │
│  ┌──────────┐                                                                        │
│  │ PHASE 6  │                                                                        │
│  │  REPORT  │                                                                        │
│  └──────────┘                                                                        │
│       │                                                                              │
│       ▼                                                                              │
│  Dedupe, rank                                                                        │
│  hunt_report.md                                                                      │
│  /cve handoff                                                                        │
│                                                                                       │
└───────────────────────────────────────────────────────────────────────────────────────┘
```

---

## PHASE 0 — INITIALIZATION

### 0.0 Load Lab SSH Helper

```bash
# Resolve the helper without hardcoding a path: $INPULSE_HOME if the
# environment sets it, otherwise relative to the repo root.
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
source "$LAB_SSH" || { echo "[hunt] lab-ssh.sh not found"; exit 1; }
```

Only needed if `--deep` is specified (dynamic validation on attacker).

### 0.1 Parse Input

| Invocation | Behavior |
|------------|----------|
| `/hunt <repo-url>` | Clone repo, full pipeline |
| `/hunt <repo-url> <component>` | Scope to a directory/module |
| `/hunt <local-path>` | Audit local source tree |
| `/hunt <project-name>` | Look up on GitHub, clone main branch |
| `/hunt <repo-url> --focus <file> --class <vuln-class>` | Single targeted task, minimal recon |
| `/hunt <repo-url> --classes state-machine,io-transition` | Restrict to specific vuln classes |
| `/hunt <repo-url> --max-tasks N` | Cap task count (default 8) |
| `/hunt <repo-url> --shallow` | Recon + task queue only, don't execute |
| `/hunt <repo-url> --deep` | Include dynamic validation on attacker |
| `/hunt <repo-url> --skip-validate` | Skip adversarial review |
| `/hunt <repo-url> --resume <work-dir>` | Continue from state file |

### 0.2 Create Working Directory

```bash
PROJECT_NAME=$(echo "$INPUT" | sed 's#.*/##; s/\.git$//; s/[^a-zA-Z0-9_-]/-/g')
TS=$(date -u +%Y%m%d-%H%M%S)
WORK_DIR="hunt/${PROJECT_NAME}-${TS}"
mkdir -p "${WORK_DIR}"/{recon,tasks,findings,validated,traced,evidence}
```

**Directory structure:**

```
hunt/<target>-<ts>/
├── hunt_report.md
├── hunt_state.json
├── recon/
│   ├── architecture.md
│   ├── attack_surface.md
│   ├── cve_history.md
│   └── task_queue.json
├── tasks/
│   └── TASK-NNN-<class>-<region>.md
├── findings/
│   └── HUNT-NNN-<title>.md
├── validated/
│   └── HUNT-NNN-<title>.md
├── traced/
│   └── HUNT-NNN-<title>.md
└── evidence/                       (--deep only)
```

### 0.3 Clone/Navigate to Source

```bash
if [[ "$INPUT" == http* || "$INPUT" == git@* ]]; then
    git clone --depth 50 "$INPUT" "${WORK_DIR}/src"
elif [ -d "$INPUT" ]; then
    SRC_PATH="$INPUT"
fi
```

### 0.4 Initialize State

```json
{
  "version": "1.0",
  "started": "YYYY-MM-DDTHH:MM:SSZ",
  "completed": null,
  "target": {
    "name": "<project>",
    "repo": "<url>",
    "branch": "<branch>",
    "commit": "<HEAD sha>",
    "language": null,
    "build_system": null,
    "loc": null
  },
  "scope": {
    "component": null,
    "focus_file": null,
    "focus_class": null,
    "classes": [],
    "max_tasks": 8,
    "mode": "full"
  },
  "recon": {
    "completed": false,
    "attack_surface_entries": 0,
    "historical_cves": 0,
    "trust_boundaries": []
  },
  "task_queue": [],
  "findings": [],
  "stats": {
    "tasks_generated": 0,
    "tasks_executed": 0,
    "findings_total": 0,
    "findings_validated": 0,
    "findings_rejected": 0,
    "findings_traced_reachable": 0,
    "findings_traced_unreachable": 0,
    "cve_handoff_candidates": 0
  },
  "result": "running"
}
```

### Exit Criteria

- Working directory created
- Source code accessible (cloned or local path resolved)
- State file initialized
- If `--deep`: attacker reachable via `lab_ssh_check attacker`

---

## PHASE 1 — RECON

Build a deep understanding of the target before generating hunt tasks. This goes
beyond `/vuln`'s grep-based entry points — the goal is to understand the target's
state machines, layer transitions, and metadata lifecycle.

### 1.1 Project Profile

Same as `/vuln` Phase 1.1 — language, LOC, build system, dependencies.

### 1.2 Architecture Document

Write `recon/architecture.md` covering:

**Subsystems and boundaries.** Major modules, what each owns, how they communicate.

**Data flow.** From external input through processing to output. For a network
service: socket → TLS → protocol parser → expansion/evaluation → delivery/response.

**Protocol state machines.** For network-facing software, enumerate valid state
transitions. Example for an SMTP server:

```
connect → EHLO → [STARTTLS → EHLO] → MAIL → RCPT → DATA|BDAT → delivery → QUIT
                                                    ↑                    │
                                                    └── RSET ───────────┘
```

For each state: what metadata is set, what is cleared on transition.

**I/O layer stack.** What layer handles I/O at each point. Where layer transitions
happen (TLS setup/teardown, chunked encoding start/end, compression on/off). What
state is preserved vs cleared across each transition.

**Allocator model.** Custom pool, glibc malloc, jemalloc. How are objects
allocated, freed, and tracked. Relevant for memory corruption classes.

### 1.3 Trust Boundary Mapping

For each trust boundary:

| Boundary | Data crossing | Validation applied | Assumptions on other side |
|----------|--------------|-------------------|--------------------------|
| network → SMTP parser | raw bytes | line-length limit, command recognition | input is valid SMTP |
| SMTP parser → TLS layer | STARTTLS command | checks `tls_advertise_hosts` | TLS handshake will succeed or fail cleanly |
| TLS layer → cleartext I/O | `close_notify` / error | `tls_close()` called | all TLS metadata is cleaned up |

Focus on boundaries where the "assumptions on other side" column looks fragile.

### 1.4 Attack Surface Ranking

Rank code regions by security relevance. Use `/vuln`'s scoring signals plus:

| Signal | Score | Rationale |
|--------|-------|-----------|
| Handles network input directly | +3 | Remote pre-auth attack surface |
| Manual memory management | +3 | Memory corruption primitives |
| Has had CVEs before | +3 | Known-broken code breaks again |
| Complex state machine (>5 states) | +2 | State desync opportunities |
| Layer transition site | +2 | I/O switch bugs, metadata persistence |
| High metadata density (many fields set/cleared) | +2 | Stale state risk |
| Parses complex formats | +2 | Format parsers are bug-dense |
| Pointer arithmetic | +2 | Off-by-one, OOB |
| goto/cleanup patterns | +2 | UAF on error paths |
| Modified recently | +1 | New code has more bugs |
| Low test coverage | +1 | Untested paths hide bugs |

Write `recon/attack_surface.md` with the ranked list.

### 1.5 Historical CVE Analysis

For the target project:

1. Fetch known CVEs from NVD (`https://services.nvd.nist.gov/rest/json/cves/2.0?keywordSearch=<project>`)
2. For each CVE: extract bug class (CWE), affected component, whether the fix was complete
3. Build a bug-class profile: "This project has had 5 UAFs, 3 integer overflows, 2 state machine bugs"
4. Check for incomplete fixes (patch gap candidates)

Write `recon/cve_history.md`.

### 1.6 Focused Entry (--focus mode)

When `--focus <file> --class <vuln-class>` is given, skip 1.1–1.5. Instead:

1. Read the focused file in full
2. Map its call graph one level out (callers + callees)
3. Identify relevant state structures
4. Extract the protocol context around it

Produce a minimal `recon/architecture.md` covering only the focused area.

### Exit Criteria

- `recon/architecture.md` written (or minimal version for `--focus`)
- `recon/attack_surface.md` written with ranked regions
- `recon/cve_history.md` written
- State updated with recon summary

---

## PHASE 2 — TASK GENERATION

Generate narrowly-scoped hunt tasks from the recon output. Each task targets one
vuln class applied to one code region.

### 2.1 Vuln Class Catalog

| ID | Name | Focus |
|----|------|-------|
| `state-machine` | Protocol state machine desync | State transitions, illegal state combinations, what metadata is set/cleared per state |
| `metadata-persistence` | Stale state after teardown | What survives across layer/session teardown, dangling references to cleaned-up state |
| `protocol-smuggling` | Framing ambiguity / injection | How message framing is determined, what happens when framing is ambiguous, request splitting |
| `io-transition` | Layer switch bugs | Encrypted→cleartext, chunked→streaming, what state carries across the switch |
| `auth-bypass` | Authentication/authorization bypass | Alternative paths that skip auth checks, incomplete enforcement, privilege confusion |
| `race-toctou` | Race conditions / TOCTOU | Shared mutable state without locks, time-of-check vs time-of-use gaps |
| `integer-arith` | Integer overflow/underflow | Size calculations that can wrap, signed/unsigned confusion, truncation |
| `uaf` | Use-after-free | Free-then-use patterns, cleanup path bugs, stacked pointers |
| `heap-overflow` | Heap buffer overflow | Unchecked lengths, off-by-one in allocation size vs copy size |
| `stack-overflow` | Stack buffer overflow | Fixed-size stack buffers with variable-length input |
| `format-string` | Format string injection | User-controlled data reaching printf-family or equivalent |
| `type-confusion` | Type confusion | Casts between incompatible types, union misuse, void* reinterpretation |

### 2.2 Task Generation Algorithm

1. Take the top N code regions from `recon/attack_surface.md` (N = `--max-tasks` or 8).

2. For each region, assign vuln classes based on characteristics:

   | Region characteristic | Assigned classes |
   |----------------------|-----------------|
   | Network-facing parser | `state-machine`, `protocol-smuggling`, `io-transition`, `heap-overflow`, `integer-arith` |
   | TLS/crypto handler | `state-machine`, `metadata-persistence`, `io-transition` |
   | Authentication logic | `auth-bypass`, `race-toctou` |
   | Manual memory management | `uaf`, `heap-overflow`, `integer-arith` |
   | Past CVEs for the region | Add the vuln classes of those CVEs (variant hunting) |

3. Cross-product regions x classes. Deduplicate (same file+class = one task).

4. Prioritize: regions with past CVEs or complex state machines rank higher.

5. Cap at `--max-tasks`. If `--classes` was specified, filter to those classes only.

6. If `--focus <file> --class <class>`, generate exactly one task.

### 2.3 Task Structure

```json
{
  "id": "TASK-001",
  "vuln_class": "state-machine",
  "code_region": {
    "files": ["src/tls-gnu.c", "src/tls-openssl.c"],
    "functions": ["tls_close", "tls_getc"]
  },
  "hypothesis": "TLS teardown via tls_close() may not reset all session metadata when transitioning from encrypted to cleartext I/O mid-BDAT.",
  "hunt_directive": "Read tls_close() line by line. For every piece of state it resets, check: is there other TLS-related state that survives? Specifically check tls_in.cipher_suite, tls_in.ver, received_protocol, and the I/O function pointers saved by bdat_push(). Can a STARTTLS + BDAT sequence trigger a state where cleartext data is processed with TLS-era metadata?",
  "priority": "high",
  "status": "pending"
}
```

Write task queue to `recon/task_queue.json`. Update state.

### 2.4 Shallow Exit

If `--shallow`, print the task queue and exit:

```
═══════════════════════════════════════════════════════════════
  HUNT TASK QUEUE — <project>
═══════════════════════════════════════════════════════════════
  Tasks generated: 8

  # | Class              | Region          | Priority | Hypothesis
  ──┼────────────────────┼─────────────────┼──────────┼──────────────
  1 | state-machine      | tls-gnu.c       | high     | TLS teardown metadata...
  2 | metadata-persist.  | smtp_in.c       | high     | Session state after...
  3 | io-transition      | tls-gnu.c       | high     | I/O switch between...
  ...

  Run without --shallow to execute.
═══════════════════════════════════════════════════════════════
```

### Exit Criteria

- `recon/task_queue.json` written
- State updated with task list
- If `--shallow`: pipeline stops here

---

## PHASE 3 — HUNT

Execute each task from the queue sequentially. Each task is a focused audit with
a constrained scope and directive.

### 3.1 Per-Task Execution

For each task in priority order:

**1. Read the relevant code.** Read every file in the task's `code_region`. Also
read callers and callees one level out to understand context.

**2. Apply the hunt directive.** The directive is specific to the vuln class. Follow
it literally — don't freelance into other vuln classes.

**3. Write findings.** Each finding is an independent markdown file in `findings/`:

```markdown
# HUNT-NNN: <short title>

| Field | Value |
|-------|-------|
| Task | TASK-NNN (<vuln-class> on <code-region>) |
| File | `src/<file>.c:<line>` |
| Function | `<function_name>` |
| Bug class | CWE-NNN (<type>) |
| Severity | Critical / High / Medium / Low |
| Confidence | High / Medium / Low |
| Exploitability | Remote pre-auth / Remote post-auth / Local / Theoretical |

## Description

<1-2 paragraphs explaining the bug>

## Trigger Path

<Exact sequence from entry point to the bug>

## Root Cause

<What's wrong, referencing specific lines>

## Counterargument

<What could invalidate this finding? What would need to be true for it NOT to be a bug?>
```

**4. Log execution.** Write `tasks/TASK-NNN-<class>-<region>.md` with:
- What files were examined
- What was found (or "no findings")
- Duration
- Any out-of-scope observations → `requeue_hints` in state

**5. Update state.** Mark task completed, record findings emitted.

### 3.2 Task Scope Constraint

A hunt task can ONLY emit findings for its assigned vuln class and code region.
If it notices something outside scope, add a note to the state file's
`requeue_hints` array:

```json
{
  "source_task": "TASK-001",
  "suggested_class": "uaf",
  "suggested_region": "src/store.c",
  "note": "store_free() in tls_close() frees xfer_buffer but pointer is not nulled in all paths"
}
```

These hints are for future v2 gapfill. They are NOT findings.

### 3.3 No-Finding Tasks

A task that finds nothing is a valid outcome. Log it:

```
TASK-003: io-transition on src/receive.c — NO FINDINGS
  Examined: receive.c (lines 1-2400), smtp_in.c (callers)
  The I/O transition from chunked to streaming is handled correctly.
  receive_getc is always restored via bdat_pop() before the next read.
  Duration: 4 minutes
```

### Exit Criteria

- Every task executed (or skipped if `--resume` and already done)
- Findings written to `findings/`
- Task logs written to `tasks/`
- State updated

---

## PHASE 4 — VALIDATE (ADVERSARIAL)

For each finding from Phase 3, run an adversarial review. The validate agent has
a different epistemic stance: its job is to prove the finding is wrong.

### 4.1 Validate Agent Rules

1. **Cannot emit new findings.** Output is strictly CONFIRMED, DOWNGRADED, or REJECTED.
2. **Must cite code.** Every rejection or downgrade must reference specific lines that
   contradict the finding. "I don't think this is exploitable" is not sufficient.
3. **Reads the same code.** The validate agent gets the same source files the hunt
   agent read, plus the finding itself.

### 4.2 Validate Agent Directive

For each finding, the validate agent receives this prompt:

> You are a skeptical code reviewer. Your job is to disprove HUNT-NNN. Look for:
>
> 1. Mitigating code the hunt agent missed — does any caller validate the precondition?
> 2. Unreachable preconditions — is the trigger path gated by a condition that can't be true?
> 3. State that IS properly reset — did the hunt agent overlook a reset that happens elsewhere?
> 4. Caller-side validation — does the caller prevent the vulnerable path from being reached?
> 5. Build configuration — does a compile-time option disable the vulnerable code?
>
> If you cannot disprove the finding after checking all five, mark it CONFIRMED.
> If you can partially disprove it (e.g., severity is overstated), DOWNGRADE with evidence.
> If you can fully disprove it, REJECT with the specific code that contradicts the claim.

### 4.3 Validate Output

Append a validation section to the finding and write to `validated/HUNT-NNN.md`:

```markdown
## Validation

**Verdict:** CONFIRMED / DOWNGRADED / REJECTED

### Checks performed

1. Mitigating code in callers? → <result with code reference>
2. Unreachable preconditions? → <result with code reference>
3. State properly reset elsewhere? → <result with code reference>
4. Caller-side validation? → <result with code reference>
5. Build config gates? → <result with code reference>

### Evidence

<Specific code references supporting the verdict>

### Revised assessment (if DOWNGRADED)

<What changed and why>
```

Rejected findings stay in `findings/` only. They are marked `rejected` in state
but not copied to `validated/`.

### 4.4 Skip Validate

If `--skip-validate`, copy all findings directly to `validated/` as CONFIRMED
and proceed to Phase 5.

### Exit Criteria

- Every finding has a validation verdict
- Validated findings in `validated/`
- State updated with validation results

---

## PHASE 5 — TRACE (REACHABILITY)

For each validated finding (CONFIRMED or DOWNGRADED), trace backwards from the
bug to an external entry point.

### 5.1 Trace Method

1. **Start at the bug site.** The vulnerable function and line.

2. **Trace callers backwards.** For each caller, determine what data it passes
   and where that data originated.

3. **Document the chain.** Each step: "parameter `buf` in `tls_close()` line 1187
   was passed by `smtp_handle_tls()` line 567, which received it from
   `smtp_read_command()` line 234, which reads from the raw socket."

4. **Identify gating conditions.** At each step, what must be true for execution
   to reach the next step. Example: "BDAT code path requires
   `chunking_state != CHUNKING_NOT_OFFERED`, set when EHLO advertises CHUNKING
   (default-on since 4.97)."

5. **Produce verdict:**

| Verdict | Meaning |
|---------|---------|
| `REACHABLE_PREAUTH` | Attacker reaches the bug without authentication, default config |
| `REACHABLE_POSTAUTH` | Requires authentication first |
| `REACHABLE_NONDEFAULT` | Requires non-default configuration |
| `UNCERTAIN` | Trace incomplete, some paths too complex for static analysis |
| `UNREACHABLE` | No path from external input to the bug (with evidence) |

### 5.2 Trace Output

Append a trace section to the finding and write to `traced/HUNT-NNN.md`:

```markdown
## Reachability Trace

**Verdict:** REACHABLE_PREAUTH

### Call chain (bug → entry point)

1. `tls_close()` at tls-gnu.c:1187 — does not reset tls_in.cipher_suite
2. Called by `tls_getc()` at tls-gnu.c:980 — on GnuTLS EOF / close_notify
3. Called via `receive_getc` function pointer — set by bdat_push()/bdat_pop()
4. `bdat_getc()` at smtp_in.c:420 — BDAT body reader
5. Entered from SMTP command loop at smtp_in.c:5200 — processes BDAT command
6. Socket read from unauthenticated TCP connection

### Gating conditions

1. Server advertises CHUNKING in EHLO (default: yes, since 4.97)
2. Server advertises STARTTLS (default: yes, `tls_advertise_hosts = *`)
3. No authentication required
4. No special configuration needed

### Data flow

Attacker controls: TCP socket bytes, TLS close_notify timing, BDAT chunk boundaries, MAIL FROM/RCPT TO/message content for subsequent messages.
```

### Exit Criteria

- Every validated finding has a reachability verdict
- Traced findings in `traced/`
- State updated

---

## PHASE 6 — REPORT

### 6.1 Deduplication

Check if any findings share the same root cause (same function, same bug pattern,
different trigger paths). Merge into a single finding with multiple trigger paths.

### 6.2 /cve Handoff

For each CONFIRMED finding with `REACHABLE_PREAUTH` and severity >= HIGH, generate
a handoff recommendation:

```
/cve handoff candidate — HUNT-NNN
  Bug:           <title>
  File:          <file:line>
  Class:         CWE-NNN
  Reachability:  REACHABLE_PREAUTH
  Confidence:    <validated confidence>
  Next step:     /cve <repo-url> --focus <file>
```

### 6.3 Write hunt_report.md

```markdown
# Hunt Report — <project>

**Target:** <project> <version/commit>
**Date:** YYYY-MM-DD
**Mode:** <full / focused / shallow>
**Tasks:** N generated, M executed
**Findings:** K total → J validated → P traced reachable

## Task Summary

| # | Class | Region | Priority | Findings |
|---|-------|--------|----------|----------|
| 1 | state-machine | tls-gnu.c | high | 2 (1 confirmed) |
| 2 | metadata-persistence | smtp_in.c | high | 1 (1 confirmed) |
| ... |

## Confirmed Findings (Validated + Reachable)

### HUNT-001: <title> [CRITICAL]
<Full finding with validation and trace sections>

## Downgraded Findings

### HUNT-003: <title> [MEDIUM, down from HIGH]
<Finding with downgrade evidence>

## Rejected Findings

### HUNT-004: <title> [REJECTED]
<Finding with rejection evidence>

## Coverage Gaps

<Vuln classes or regions not adequately covered>
<Requeue hints from hunt tasks>

## /cve Handoff Candidates

<List with next-step commands>
```

### 6.4 Console Summary

```
═══════════════════════════════════════════════════════════════
  HUNT COMPLETE — <project>
═══════════════════════════════════════════════════════════════
  Target:     <project> @ <commit-short>
  Tasks:      N generated, M executed
  Findings:   K total → J validated → P reachable
  Rejected:   R (adversarial review)
  Handoff:    H candidates for /cve

  Top finding:
    HUNT-001: <title> [CRITICAL, REACHABLE_PREAUTH]
    <one-line summary>

  Report:     <path to hunt_report.md>
═══════════════════════════════════════════════════════════════
```

### 6.5 Finalize State

Update `hunt_state.json`:
- `completed` timestamp
- Final stats
- `result`: `completed` (findings exist) or `clean` (no findings survived)

### Exit Criteria

- `hunt_report.md` written
- `hunt_state.json` finalized
- Console summary printed
- /cve handoff candidates listed

---

## INVARIANTS

1. **One project per run.** The pipeline targets a single software project.
2. **Task scope is strict.** A hunt task emits findings only for its assigned class + region. Out-of-scope observations go to `requeue_hints`.
3. **Validate cannot discover.** The validate agent outputs CONFIRMED, DOWNGRADED, or REJECTED. Nothing else.
4. **Evidence required for rejection.** A rejection must cite specific code. Unsupported skepticism is not valid.
5. **Trace is backwards.** Start at the bug, work backwards to an entry point. Do not trace forwards from entry points.
6. **No dynamic testing without --deep.** ASAN, fuzzing, and PoC execution run only on attacker and only when requested.
7. **Findings accumulate.** Each phase adds a section to the finding. The original hunt output is never overwritten.
8. **State file is resumable.** If interrupted, `--resume` reads state and continues from the last incomplete phase.
9. **Clean up attacker.** If `--deep` created containers or artifacts on attacker, remove them after the run.

---

## ANTI-PATTERNS

- **Letting a hunt task wander.** If TASK-003 is scoped to `uaf` on `store.c` and the agent starts analyzing `smtp_in.c` for state machine bugs, that's a scope violation. The finding goes to `requeue_hints`, not `findings/`.
- **Validate agent discovering bugs.** The validate agent's entire value is its adversarial stance. If it starts finding new bugs, it's no longer adversarial — it's just a second hunt pass with weaker scoping.
- **Rejecting without evidence.** "This seems unlikely" is not a rejection. "Line 1187 of tls-gnu.c resets tls_in.cipher_suite via the call to `tls_init()` on line 1195, contradicting the claim that it persists" is a rejection.
- **Skipping trace for "obvious" reachability.** Even if the bug is in a network-facing parser, trace it. The trace documents gating conditions that affect severity assessment.
- **Reporting theoretical issues.** Every finding needs a concrete trigger path. "This buffer could overflow if the input is large enough" is not a finding unless you can describe what input and how it reaches the buffer.

---

## RELATIONSHIP TO OTHER SKILLS

| Skill | Relationship |
|-------|-------------|
| `/vuln` | `/hunt` extends `/vuln`'s approach with multi-task scoping, adversarial validation, and protocol-level vuln classes. `/vuln` is better for quick single-pass audits or when dynamic testing is the primary goal. |
| `/cve` | `/hunt` feeds `/cve`. Confirmed, traced, reachable findings are handed off as `/cve` candidates for full exploitation chain development. |
| `/shodan` | After `/hunt` → `/cve` produces a PoC, `/shodan` assesses internet exposure. No direct integration; operator chains them. |

---

## v1 vs DEFERRED

**v1 (this version):**
- Phases 0–6 as described
- Sequential task execution
- 12 vuln classes
- Adversarial validate + reachability trace
- /cve handoff
- `--focus`, `--shallow`, `--deep`, `--resume` modes

**Deferred (v2):**
- **Gapfill:** after Phase 4, auto-generate tasks for under-covered areas from `requeue_hints`
- **Feedback loop:** confirmed findings generate new tasks in related code
- **inference LLM integration:** offload hunt tasks to BugTraceAI Apex for second opinion
- **`/hunt --cve CVE-YYYY-NNNNN`:** start from a known CVE, variant-hunt for the same class in related code
- **Formal state machine extraction:** static analysis to extract protocol state models
