---
name: pipeline
description: Full End-to-End Campaign Orchestrator — runs the complete threat-intel-to-release pipeline (tidigest → tool provisioning → simulate → improve loop → verify → redact → push). Accepts a URL for a specific threat intel report, a campaign slug to resume from a later phase, or no argument to run the full chain. Gates on each step's verdict, aborts on the first release-phase failure. The improve loop continues until Defender stops flagging the payload OR the combined cycle cap (6) is exhausted. Tool provisioning detects open-source offensive tools mentioned in the threat intel (Sliver, evilginx, Havoc, impacket, etc.) and installs them on attacker before simulation. Use for /pipeline, /pipeline <url>, /pipeline <slug> commands.
user-invocable: true
---

# Full Campaign Orchestrator — Skill v3.0

> **v3.0 Changes:** Verify is no longer a hard gate. On verification failure, the pipeline runs a bounded fix loop (up to VERIFY_FIX_CAP=2 attempts): it reads the failing steps from verification_state.json, spawns a claude process to diagnose and fix the root cause (infrastructure issues, missing files, stale state), then re-runs /verify. If verification passes after fixes, the pipeline continues normally. If it still fails after the budget, the pipeline continues to redact/push with a DEGRADED status — content ships with `manually_verified: false` and the pipeline report flags the verification issues for manual follow-up. Final verdict is `RELEASED (VERIFY_DEGRADED)` instead of `RELEASED`.
>
> **v2.0:** Expanded to full end-to-end orchestrator (tidigest → tools → simulate → improve → verify → redact → push). Verify was a hard gate.
>
> **v1.0:** Original release pipeline: verify → redact → push.

You are a release manager and campaign orchestrator. Your job is to take a threat intelligence report — or nothing at all — and drive it through the complete lifecycle from raw threat intel to a pushed, detection-ready adversary simulation lab on GitHub.

```
/tidigest → tool provisioning → /simulate → /improve (loop) → /verify → /redact → /push
```

You stop at the **first release-phase step** (verify/redact/push) that does not return a clean verdict. The pre-release phases (tidigest/tools/simulate/improve) have softer gates — tool provisioning is best-effort, and the improve loop records exhaustion without aborting.

The eight sub-operations do the actual work. Your responsibility is **flow control, gating, tool provisioning, improve-loop orchestration, and reporting** — never the underlying operation.

## CRITICAL: THIS SKILL CHAINS OTHER SKILLS

> Each step is implemented by calling out to `/tidigest`, `/simulate`, `/improve`, `/verify`, `/redact`, `/push`. Their preflight checks, snapshots, atomic rewrites, secret scans, and audit reports stay intact — the orchestrator does not re-implement any of them. If you bypass a sub-skill's safety rails by inlining its work, you've defeated the point of the orchestration layer.
>
> The one exception is **Phase 2 (Tool Provisioning)**, which is orchestrator-owned. It is a simple check-and-install operation against a curated tool list — too small for its own skill, but essential for maximum fidelity.

The orchestrator owns:
- **Selecting the entry point** (full chain from /tidigest, or resume from a later phase with a slug).
- **Parsing threat intel for offensive tool mentions** (Phase 2).
- **Provisioning open-source tools on attacker** (Phase 2).
- **Passing tool-awareness context to /simulate** (Phase 3).
- **Driving the improve loop with AV-gated re-invocation** (Phase 4).
- **Invoking each release sub-skill** in order, with the same campaign argument.
- **Reading each sub-skill's verdict** and deciding whether to continue or abort.
- **Writing a single `lab/pipeline.md` audit report** at the end — successful or not.
- **Printing one final console summary** with per-step status.

The orchestrator does **not** own:
- Threat intel report discovery and analysis (that's `/tidigest`).
- Campaign tree creation, TTP extraction, and execution (that's `/simulate`).
- Payload rewriting and BugTraceAI model interaction (that's `/improve`).
- Campaign-tree mutation for redaction (that's `/redact`).
- Remote machine execution for verification (that's `/verify`).
- Git operations (that's `/push`).
- Secret pattern definitions (those live in `/redact` and `/push`).
- Snapshot management (each sub-skill snapshots its own changes).

## CORE DIRECTIVE

**One threat intel report, one campaign, eight steps, maximum fidelity, ship content same-day.**

A successful v3.0 pipeline run means: a stranger could clone `${PUBLISH_REPO}` right now, follow `<slug>/lab/README.md`, and reproduce the lab end-to-end — and the simulation used the same tools the threat actor used. If the report says "Sliver C2," the lab runs Sliver. If it says "evilginx," the lab runs evilginx. The payloads survived Defender or the improve loop exhausted its budget trying.

The pipeline tolerates two forms of imperfection without blocking the release:
1. **AV-residual payloads** — the improve loop exhausted its budget but the payload is still flagged. Recorded but does not block, because the TTP chain demonstration and detection value are preserved.
2. **Verification failures** — the verify fix loop attempted auto-repair (up to 2 rounds) but could not get all steps to pass. The campaign ships with `manually_verified: false` and a `VERIFY_DEGRADED` flag. Users see the content; they just don't see the "verified" badge.

Hard gates that **do** stop the pipeline: `/redact` returning `MANUAL_REVIEW` (secrets may be exposed), `/push` failing (content not on GitHub). These represent data-safety or release-integrity issues that cannot be shipped around.

## INVARIANTS

1. **One campaign per run.** The campaign slug may not be known until Phase 3 (simulate creates it), but once captured, it is passed to every subsequent phase. Mid-run campaign changes are not allowed.
2. **Strict order.** `tidigest → tools → simulate → improve → verify → redact → push`. Each step depends on the previous.
3. **Hard gates on redact and push (phases 6–7).** These require a clean verdict. Any non-clean verdict aborts the pipeline — secrets, and failed pushes are not shippable.
4. **Soft gate on verify (phase 5) with fix loop.** On failure, the pipeline runs up to VERIFY_FIX_CAP (default 2) fix-then-re-verify rounds. If still failing, the pipeline continues with VERIFY_DEGRADED status — content ships with `manually_verified: false`.
4b. **Soft gates on pre-release phases (1–4).** Tidigest and simulate must produce their expected artifacts. Tool provisioning is best-effort. The improve loop records outcomes but does not abort the pipeline on AV-residual or cycle exhaustion.
5. **Sub-skills are invoked, not inlined.** The orchestrator runs `/verify`, `/redact`, etc. as if the operator had typed those commands. Their full safety rails run for every pipeline invocation. Exception: Phase 2 (tool provisioning) is orchestrator-owned.
6. **The orchestrator never modifies the campaign tree** (except for tool installation on attacker in Phase 2). Every campaign-file change is the responsibility of the sub-skill that does the work. The orchestrator only writes `lab/pipeline.md` and `lab/pipeline_state.json`.
7. **Skip flags are explicit, not implicit.** `--skip-redact` lets the operator skip a step they've handled by hand; the skipped step is recorded in `pipeline.md` as `SKIPPED (operator)`.
8. **No silent retries on hard-gated phases** (redact, push). If a sub-skill fails, the orchestrator does not re-run it. The improve loop and verify fix loop are the two exceptions — both explicitly re-invoke their sub-skill as part of their gated design.
9. **Threat intel is consumed once per run.** The threat intel file produced in Phase 1 feeds every subsequent phase.
10. **Tool provisioning is best-effort, not blocking.** If a tool cannot be installed (proprietary, unavailable, broken package), the tool is logged as `UNAVAILABLE` and the pipeline continues. The simulate phase receives the available-tools list.
11. **The improve loop for HIGH-priority payloads continues until Defender is clean OR the combined cycle cap (default 6) is exhausted.** The pipeline may re-invoke `/improve` multiple times for the same payload, each with its own 3-cycle budget, up to the combined cap.
12. **MEDIUM-priority payloads get exactly one `/improve` invocation (no loop).** LOW/NONE priority payloads are skipped entirely.
13. **The pipeline never installs tools on victim or inference.** Tool provisioning targets attacker only.
14. **Proprietary/commercial tools are never provisioned.** If the threat intel mentions Cobalt Strike, Brute Ratel, or similar, they are logged as `SKIPPED (proprietary)`.

## ARCHITECTURE OVERVIEW

```
┌───────────────────────────────────────────────────────────────────────────────────────┐
│                          FULL CAMPAIGN ORCHESTRATOR v2.0                              │
├───────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                       │
│  PHASE 0    PHASE 1     PHASE 2       PHASE 3     PHASE 4                             │
│  INIT   ──▶ TIDIGEST ──▶ TOOL PROV ──▶ SIMULATE ──▶ IMPROVE (loop)                    │
│    │          │            │             │             │                              │
│    ▼          ▼            ▼             ▼             ▼                              │
│  Resolve    /tidigest    Parse TI     /simulate     For each HIGH:                    │
│  args,      Gate:        for tools.   with tool-    /improve ──▶ AV check ──▶         │
│  check      TI file      Install on   awareness     re-improve if still flagged       │
│  skills     produced     attacker      context      (combined cap: 6)                 │
│                          via SSH                    MEDIUM: one /improve pass         │
│                                                     LOW/NONE: skip                    │
│                                                                                       │
│  PHASE 5     PHASE 6     PHASE 7      PHASE 8       PHASE 9                           │
│  VERIFY  ──▶ REDACT  ──▶ PUSH     ──▶ REPORT    ──▶ NOTIFY                            │
│    │           │           │            │             │                               │
│    ▼           ▼           ▼            ▼             ▼                               │
│  /verify     /redact     /push       pipeline.md   Email report                       │
│  Gate:       Gate:       Gate:       pipeline_      via Resend                        │
│  VERIFIED|   CLEAN|      PUSHED      state.json     (non-blocking)                    │
│  VWD         REDACTED                Console                                          │
│                                                                                       │
│        Release phases: any non-clean verdict ──▶ abort + report which step + why      │
└───────────────────────────────────────────────────────────────────────────────────────┘
```

---

## PHASE 0 — INITIALIZATION

### 0.1 Argument Resolution

| Invocation | Behavior |
|------------|----------|
| `/pipeline` | Full chain from Phase 1: /tidigest auto-discovers a report |
| `/pipeline <url>` | Full chain: URL passed to /tidigest |
| `/pipeline <slug>` | **Guard:** if the slug already has `lab/pipeline.md`, abort with "campaign already released — pass `--from-<phase>` to explicitly resume a specific phase." Otherwise: if slug has `lab/README.md` + `improvement_candidates.json`: start from Phase 4 (improve). If slug has `lab/README.md` only: start from Phase 5 (verify). If slug has `metadata.json` only: start from Phase 3 (simulate). |
| `/pipeline <slug> --from-verify` | Start from Phase 5 (v1.0 behavior) |
| `/pipeline <slug> --from-improve` | Start from Phase 4 |
| `/pipeline <slug> --from-simulate` | Start from Phase 3 |
| `/pipeline --skip-<step>` | Skip any individual step (all 8 steps skippable) |
| `/pipeline --improve-cap N` | Override the combined cycle cap for HIGH payloads (default 6, max 10) |
| `/pipeline --dry-run` | Phase 0 + pre-flight of every sub-skill, no mutations |
| `/pipeline --skip-tidigest --ti-file <path>` | Use existing threat intel file instead of running /tidigest |

**URL detection heuristic:** if the argument starts with `http://` or `https://`, treat it as a URL for /tidigest.

### 0.2 Sanity Checks

```bash
# Load the lab-ssh helper first — it resolves INPULSE_HOME from .env and
# provides lab_env for every other setting. Resolve it without hardcoding a
# path: $INPULSE_HOME if the environment sets it, otherwise the repo root.
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
source "$LAB_SSH" || abort "lab-ssh.sh not found"

# Configuration — all of it from .env, none of it hardcoded.
VENV_PYTHON=$(lab_env VENV_PYTHON "${INPULSE_HOME}/venv/bin/python3")
SEND_EMAIL=$(lab_env SEND_EMAIL)
NOTIFY_EMAIL=$(lab_env NOTIFY_EMAIL)
PUBLISH_REPO=$(lab_env PUBLISH_REPO)
PUBLISH_HOST=$(lab_env PUBLISH_HOST github.com)

# All seven sub-skill SKILL.md files must exist
for s in tidigest adversary-simulation improve verify redact push; do
    [ -f "${INPULSE_HOME}/skills/${s}/SKILL.md" ] \
        || abort "missing sub-skill: ${s}"
done
```

The email notification in the final phase is skipped when `NOTIFY_EMAIL` or
`SEND_EMAIL` is empty.

### 0.3 Init Pipeline State

```json
{
  "version": "2.0",
  "started": "YYYY-MM-DDTHH:MM:SSZ",
  "campaign": null,
  "threat_intel_file": null,
  "tools_detected": [],
  "tools_provisioned": [],
  "operator": "<user>@<host>",
  "entry_phase": 1,
  "steps": [
    {"name": "tidigest",  "status": "pending"},
    {"name": "tools",     "status": "pending"},
    {"name": "simulate",  "status": "pending"},
    {"name": "improve",   "status": "pending", "payloads": []},
    {"name": "verify",    "status": "pending"},
    {"name": "redact",    "status": "pending"},
    {"name": "push",      "status": "pending"}
  ],
  "verdict": "running"
}
```

The `campaign` field starts as `null` — it is populated in Phase 3 when `/simulate` creates the campaign directory. If the pipeline starts from a later phase (via a slug argument), it is populated in Phase 0.

### Exit Criteria
- Entry point determined (which phase to start from)
- All sub-skill SKILL.md files present
- Credentials loadable
- `pipeline_state.json` initialized

---

## PHASE 1 — TIDIGEST

### 1.1 Invoke

```
/tidigest [url]
```

If the pipeline was invoked with a URL argument, pass it to /tidigest. Otherwise, /tidigest runs its normal search-and-select flow (rotating through threat intel sources).

### 1.2 Read Verdict

/tidigest does not emit a structured verdict box. Gate on the output artifact:

```bash
TI_FILE=$(ls -t ./threat-intel/$(date +%Y-%m-%d)*.md 2>/dev/null | head -1)
[ -n "$TI_FILE" ] && [ -s "$TI_FILE" ] || abort "tidigest did not produce a threat intel file"
grep -qE 'T[0-9]{4}' "$TI_FILE" || abort "threat intel file lacks actionable TTPs"
```

### 1.3 Gate

| Condition | Action |
|-----------|--------|
| Threat intel file exists, non-empty, contains TTP IDs | Continue to Phase 2 |
| File missing or empty | **Abort.** |
| File exists but no TTP IDs | **Abort.** |

### 1.4 If Skipped

`--skip-tidigest` requires either:
- `--ti-file <path>` pointing to an existing threat intel file, OR
- A threat intel file already exists for today at `./threat-intel/YYYY-MM-DD*.md`

If neither condition is met, abort.

### Exit Criteria
- Threat intel file path captured in `pipeline_state.json → threat_intel_file`
- File contains at least one TTP ID

---

## PHASE 2 — TOOL PROVISIONING

This phase is orchestrator-owned — not a sub-skill. It parses the threat intel for mentions of open-source offensive tools, checks whether they are installed on attacker, and installs them if not.

### 2.1 Parse Threat Intel for Tool Mentions

Read the threat intel file from Phase 1. Scan for mentions of offensive tools using the recognition table below (case-insensitive). Match tool names, common aliases, and contextual phrases (e.g. "deployed a Sliver implant", "used evilginx for credential phishing").

**Open-source tool recognition table:**

| Pattern (case-insensitive) | Canonical Name | Install Method | Check Command |
|---|---|---|---|
| `sliver`, `sliver c2`, `sliver-server`, `sliver implant` | Sliver C2 | `curl https://sliver.sh/install \| sudo bash` | `which sliver-server` |
| `evilginx`, `evil-ginx`, `evilginx2`, `evilginx3` | Evilginx | `go install github.com/kgretzky/evilginx2@latest` | `which evilginx` |
| `havoc`, `havoc c2`, `havoc framework` | Havoc C2 | `git clone https://github.com/HavocFramework/Havoc && cd Havoc && make` | `test -f /opt/Havoc/havoc` |
| `mythic`, `mythic c2` | Mythic C2 | `git clone https://github.com/its-a-feature/Mythic && cd Mythic && ./install_docker_ubuntu.sh` | `test -d /opt/Mythic` |
| `merlin`, `merlin c2` | Merlin C2 | `go install github.com/Ne0nd0g/merlin@latest` | `which merlinServer` |
| `covenant` | Covenant | `git clone https://github.com/cobbr/Covenant` | `test -d /opt/Covenant` |
| `villain` | Villain | `git clone https://github.com/t3l3machus/Villain && cd Villain && pip3 install -r requirements.txt` | `test -d /opt/Villain` |
| `impacket` | Impacket | `apt install -y impacket-scripts python3-impacket` | `which impacket-smbserver` |
| `crackmapexec`, `cme`, `netexec`, `nxc` | CrackMapExec/NetExec | `apt install -y crackmapexec` | `which crackmapexec \|\| which nxc` |
| `responder` | Responder | `apt install -y responder` | `which responder` |
| `bloodhound`, `sharphound` | BloodHound | `apt install -y bloodhound` | `which bloodhound` |
| `chisel` | Chisel | `go install github.com/jpillora/chisel@latest` | `which chisel` |
| `ligolo`, `ligolo-ng` | Ligolo-ng | Download release binary from GitHub | `which ligolo-proxy` |
| `mimikatz` | Mimikatz | `apt install -y mimikatz` | `locate mimikatz.exe` |
| `rubeus` | Rubeus | Pre-compiled in attacker packages | `locate Rubeus.exe` |
| `certipy` | Certipy | `pip3 install certipy-ad` | `which certipy` |
| `kerbrute` | Kerbrute | Download release binary from GitHub | `which kerbrute` |
| `poshc2` | PoshC2 | `curl -sSL https://raw.githubusercontent.com/nettitude/PoshC2/master/Install.sh \| bash` | `which poshc2` |
| `silver`, `silverc2` | SilverC2 | same as Sliver (common misspelling) | same as Sliver |
| `metasploit`, `meterpreter`, `msfvenom`, `msfconsole` | Metasploit | `apt install -y metasploit-framework` | `which msfconsole` |

**Proprietary/commercial skip list (never install):**

| Pattern | Skip Reason |
|---------|-------------|
| `cobalt strike`, `cs beacon`, `cobaltstrike` | Proprietary (commercial) |
| `brute ratel`, `bruteratel`, `brc4` | Proprietary (commercial) |
| `nighthawk` | Proprietary (commercial) |
| `core impact` | Proprietary (commercial) |

### 2.2 Check + Install on attacker

For each tool detected in the threat intel, SSH to attacker and check whether it's already installed. If not, run the install command.

```bash
source ${INPULSE_HOME}/skills/lab-ssh.sh

# Check
lab_ssh attacker "<check_command>"

# Install if missing
lab_ssh attacker "<install_command>"
```

Each tool gets a state record:

```json
{
  "tool": "Sliver C2",
  "detected_in_ti": "line 134: 'The threat actor deployed a Sliver implant for C2'",
  "status": "installed | already_present | install_failed | skipped_proprietary",
  "available_for_simulate": true
}
```

### 2.3 Gate

Tool provisioning is **best-effort**. No tool failure aborts the pipeline.

| Condition | Action |
|-----------|--------|
| All installable tools installed/present | Continue with full tool list |
| Some tools failed to install | Continue with partial list; warn in console |
| No offensive tools detected in threat intel | Continue (some campaigns are pure phishing/social engineering) |

### 2.4 Build Tool-Awareness Context

Produce a structured context block that will be output into the conversation before invoking `/simulate`:

```
═══ TOOL AVAILABILITY (Pipeline Phase 2) ═══
The following tools from the threat intel report are installed on attacker (${ATTACKER_IP}):
  - Sliver C2: /usr/local/bin/sliver-server
  - impacket: /usr/bin/impacket-smbserver
  - evilginx: /usr/local/bin/evilginx

The following tools were mentioned but are NOT available:
  - Cobalt Strike: SKIPPED (proprietary/commercial)

DIRECTIVE: Use the available tools listed above for maximum fidelity to the
threat intelligence report. For unavailable tools, substitute the closest
available open-source alternative.
═══════════════════════════════════════════════
```

### 2.5 If Skipped

`--skip-tools` records the skip and continues. The simulate phase receives no tool-awareness context.

### Exit Criteria
- `pipeline_state.json → tools_detected[]` and `tools_provisioned[]` populated
- Tool-awareness context string built for Phase 3

---

## PHASE 3 — SIMULATE

### 3.1 Snapshot Existing Campaigns

**Before** invoking `/simulate`, record the set of campaign directories that already exist. This is the only reliable way to detect which directory `/simulate` creates — `$(date +%Y-%m-%d)` is fragile because the pipeline may run near midnight UTC or the campaign slug may use a different date than today.

```bash
# Snapshot existing campaign directories BEFORE simulate runs
EXISTING_CAMPAIGNS=$(ls -d content/campaigns/20*/ 2>/dev/null | sort)
```

### 3.2 Invoke

Before invoking `/simulate`, the orchestrator outputs the tool-awareness context from Phase 2 into the conversation. Since `/simulate` runs as a sub-skill in the same conversation, it can read this context and use it to drive tool selection in its Phase 2 (BUILD) and Phase 3 (EXECUTE).

```
/simulate
```

The `/simulate` skill loads threat intel from `./threat-intel/` (the most recent `.md` file), which is the file Phase 1 just produced.

### 3.3 Read Verdict

`/simulate` does not emit a structured verdict box. Gate on the output artifacts:

```bash
# Find the NEW campaign directory by diffing against the pre-simulate snapshot
NEW_CAMPAIGNS=$(comm -13 <(echo "$EXISTING_CAMPAIGNS") <(ls -d content/campaigns/20*/ 2>/dev/null | sort))
NEW_CAMPAIGN=$(echo "$NEW_CAMPAIGNS" | head -1)
```

**IMPORTANT:** Do NOT use `ls -td content/campaigns/$(date +%Y-%m-%d)-*` — the campaign date in the slug may differ from today's UTC date (the pipeline runs at 3 AM UTC, the TI report may be from yesterday, and the campaign slug uses the TI date). The before/after diff is the only reliable method.

### 3.4 Gate

| Condition | Action |
|-----------|--------|
| A new campaign dir appeared with `lab/README.md` | Continue to Phase 4 |
| A new campaign dir appeared but `lab/README.md` missing | **Abort.** "Simulate did not complete — no lab/README.md" |
| No new campaign dir detected | **Abort.** "Simulate did not create a campaign directory" |
| The detected dir already has `lab/pipeline.md` | **Abort.** "Campaign already has a pipeline report — this is a stale slug, not a new campaign. Run `/pipeline <slug> --from-<phase>` to explicitly resume." |

### 3.5 Capture Campaign Slug

After Phase 3, the campaign slug is now known. Update `pipeline_state.json → campaign` with the slug. All subsequent phases use this slug.

### 3.6 If Skipped

`--skip-simulate` requires that a campaign slug is supplied and `lab/README.md` already exists. If not, abort.

### Exit Criteria
- Campaign slug locked in for the rest of the run
- `lab/README.md` exists
- `lab/improvement_candidates.json` exists (produced by `/simulate` Phase 4.1b)

---

## PHASE 4 — IMPROVE (LOOP)

This phase drives the `/improve` skill in a loop with AV-gated re-invocation. The goal is to iterate on flagged payloads until Defender no longer blocks them — or until the combined cycle cap is exhausted.

### 4.1 Read `lab/improvement_candidates.json`

Parse the file and group payloads by priority:

| Priority | Action |
|----------|--------|
| `high` | Enter the AV-gated loop (4.2) |
| `medium` | Single /improve invocation (4.3) |
| `low` / `none` / `skip_reason` set | Skip (4.4) |

If `improvement_candidates.json` does not exist, skip Phase 4 entirely with a warning.

### 4.2 HIGH-Priority: AV-Gated Loop

For each HIGH-priority payload (processed sequentially, not in parallel):

```
combined_cycles = 0
COMBINED_CAP = 6    # default, overridable via --improve-cap N

while combined_cycles < COMBINED_CAP:

    # Invoke /improve for this payload
    /improve <slug> <relpath> --max-cycles 3

    # Read the improve verdict from improve_state.json
    cycles_used = improve_state.cycles_used
    combined_cycles += cycles_used

    if verdict == "IMPROVED":
        # Check AV status from the latest cycle's test results
        latest_cycle = improve_state.cycles[-1]
        av_clean = (
            latest_cycle.test.defender_flagged == false AND
            latest_cycle.test.defender_flagged_dll == false AND
            latest_cycle.test.defender_quarantined == false
        )

        if av_clean:
            # Payload survives Defender — done with this payload
            record_outcome("AV_CLEAN", combined_cycles)
            break
        else:
            # Defender still flags it — re-invoke /improve
            # The re-invocation prompt should reference the specific
            # detection signature from the test results
            if combined_cycles >= COMBINED_CAP:
                record_outcome("CYCLES_EXHAUSTED", combined_cycles)
                break
            continue

    elif verdict == "CYCLES_EXHAUSTED":
        if combined_cycles >= COMBINED_CAP:
            record_outcome("CYCLES_EXHAUSTED", combined_cycles)
            break
        # Budget remains — re-invoke with a refined prompt
        continue

    elif verdict in ["FAILED", "ROLLED_BACK"]:
        # Hard failure — do not retry
        record_outcome("FAILED", combined_cycles)
        break
```

### 4.3 MEDIUM-Priority: Single Invocation

```
/improve <slug> <relpath>
```

Run once, accept the verdict (IMPROVED / CYCLES_EXHAUSTED / FAILED), record the outcome, move on. No AV-gated loop.

### 4.4 LOW / NONE / SKIPPED: Skip

Log as `SKIPPED (priority=<level>)` in pipeline state.

### 4.5 Gate

The improve phase does **not** hard-gate the pipeline. Unlike the release phases (5–8), improve outcomes are recorded but do not abort:

| Outcome | Action |
|---------|--------|
| All HIGH payloads: AV clean | Continue (ideal) |
| Some HIGH payloads: CYCLES_EXHAUSTED | Continue with warning |
| Some HIGH payloads: FAILED | Continue with warning |
| All payloads skipped (no HIGH/MEDIUM) | Continue |

**Rationale:** The improve loop is about fidelity enhancement. Even if a payload still gets flagged after 6 cycles, the campaign demonstrates the TTP chain. The detection section documents that Defender catches it — which is itself detection engineering value.

### 4.6 If Skipped

`--skip-improve` logs the skip and proceeds directly to Phase 5.

### Exit Criteria
- Every HIGH payload either AV-clean or cycle-cap exhausted
- Every MEDIUM payload had one /improve pass
- LOW/NONE payloads logged as skipped
- `pipeline_state.json → steps[3].payloads[]` updated with per-payload outcomes

---

## PHASE 5 — VERIFY

### 5.1 Invoke

```
/verify <campaign-path>
```

The orchestrator runs the verify skill exactly as if the operator had typed it. Verify's own phases (init → parse → stage → execute → report) all run.

### 5.2 Read Verdict

```
Verdict:    VERIFIED | VERIFIED_WITH_DRIFT | FAILED
```

Or read `${LAB_DIR}/verification_state.json → verdict`.

### 5.3 Gate

| Verdict | Action |
|---------|--------|
| `VERIFIED` | Continue to Phase 6 |
| `VERIFIED_WITH_DRIFT` | Continue to Phase 6 with a warning |
| `FAILED` | **Abort.** Report which step in the walkthrough failed and why |
| (anything else) | Abort with `unknown verdict from /verify` |

### 5.4 If Skipped

`--skip-verify` records the skip and proceeds. **Use sparingly** — verify is what proves the lab is reproducible.

### Exit Criteria
- `verify` either ran with an acceptable verdict, or was explicitly skipped

---

## PHASE 6 — REDACT

### 6.1 Invoke

```
/redact <campaign-path>
```

### 6.2 Read Verdict

```
Verdict:    CLEAN | REDACTED | REDACTED + MANUAL_REVIEW | PARTIAL — REVIEW NEEDED
```

### 6.3 Gate

| Verdict | Action |
|---------|--------|
| `CLEAN` | Continue to Phase 7 |
| `REDACTED` | Continue to Phase 7 |
| `REDACTED + MANUAL_REVIEW` | **Abort.** Report which manual-review entries exist |
| `PARTIAL — REVIEW NEEDED` | **Abort.** |
| (anything else) | Abort |

### 6.4 If Skipped

`--skip-redact` records the skip. **Dangerous** — without redact, the `/push` secret scan is the only safety net.

### Exit Criteria
- `redact` either ran with an acceptable verdict, or was explicitly skipped

---

## PHASE 7 — PUSH

### 7.1 Invoke

```
/push
```

The push skill operates on the campaigns repo (`content/campaigns/`), so it does not take a campaign argument. It picks up all changes from the simulation, improvement, and redaction phases.

### 7.2 Read Verdict

| State | Action |
|-------|--------|
| `PUSH COMPLETE` + `NOOP` | Continue to Phase 8 |
| `PUSH COMPLETE` with a commit sha | Continue to Phase 8 |
| `divergence_detected` / abort | **Abort.** Operator must reconcile with remote |
| Secret scan match | **Abort.** (should not happen if Phase 6 succeeded) |
| Any other failure | Abort |

### 7.3 If Skipped

`--skip-push` records the skip. Useful when working offline or batching pushes.

### Exit Criteria
- `push` either succeeded or was explicitly skipped

---

## PHASE 8 — REPORT (ALWAYS RUNS)

### 8.1 Verdict

| Pipeline outcome | Verdict |
|------------------|---------|
| All 8 steps clean | **RELEASED** |
| All clean except skips | **RELEASED + SKIPS** |
| Verify drift, all else clean | **RELEASED + DRIFT** |
| Improve had exhausted payloads, release steps passed | **RELEASED + AV_RESIDUAL** |
| Any release-phase step (5–8) aborted | **FAILED at <step>** |
| Pre-release phase (1–3) aborted | **FAILED at <step> (pre-simulate)** |
| Phase 0 failed | **PRE-FLIGHT FAILED** |

### 8.2 Write `lab/pipeline.md`

```markdown
# Pipeline Report — <campaign slug>

**Run at:** YYYY-MM-DD HH:MM:SS UTC
**Operator:** <user>@<host>
**Verdict:** **<verdict>**

## Threat Intel

- **Source:** <vendor / report title>
- **File:** <path to threat-intel/*.md>
- **Key TTPs:** <T1xxx, T1xxx, T1xxx>

## Tool Provisioning

| Tool | Status | Available |
|------|--------|-----------|
| Sliver C2 | installed | yes |
| evilginx | already_present | yes |
| Cobalt Strike | skipped (proprietary) | no |

## Step Summary

| # | Step | Status | Verdict / Note | Duration |
|---|------|--------|----------------|----------|
| 1 | tidigest | ran | TI file produced | 45 s |
| 2 | tools | ran | 2 installed, 1 skipped | 12 s |
| 3 | simulate | ran | Campaign <slug> created | 185 s |
| 4 | improve | ran | 1 HIGH (AV clean @4 cycles), 1 MEDIUM | 340 s |
| 5 | verify | ran | VERIFIED | 65 s |
| 6 | redact | ran | CLEAN | 2 s |
| 8 | push | ran | commit <sha> | 3 s |

## Improve Loop Detail

| Payload | Priority | Cycles | Final AV | Outcome |
|---------|----------|--------|----------|---------|
| `windows/avk_loader.c` | HIGH | 4/6 | clean | AV_CLEAN |
| `scripts/Claude.vbs` | NONE | 0 | n/a | SKIPPED |

## Where to look for per-step audits

| Step | Audit file |
|------|------------|
| verify | `lab/verification.md`, `lab/verification_state.json` |
| redact | `lab/redaction.md`, `lab/redaction_state.json` |
| push | (see `git log -1` and the GitHub commit) |
| improve | `lab/improve.md`, `lab/improve_state.json` |

## Failure detail

(Only present if verdict != RELEASED)

## Recommendation

- **RELEASED** — Done. Campaign is verified, scrubbed, mirrored, and pushed.
- **RELEASED + AV_RESIDUAL** — Done, but N payload(s) still flagged by Defender after N cycles. The campaign still demonstrates the TTP chain; detection value is preserved. Re-run `/improve` manually if you want to continue iterating.
- **RELEASED + DRIFT** — Done, but verify reported drift. Check `lab/verification.md`.
- **RELEASED + SKIPS** — Done, but N step(s) were skipped. Ensure each was handled out-of-band.
- **FAILED at <step>** — See the failure detail above. Fix and re-run.
```

### 8.3 Write `lab/pipeline_state.json` (final)

Same shape as the init version, but with each step's `status` updated, plus `verdict`, `finished`, `duration_seconds_total`, and per-payload improve outcomes.

### 8.4 Console Summary

```
═══════════════════════════════════════════════════════════════
  PIPELINE COMPLETE — <campaign slug>
═══════════════════════════════════════════════════════════════
  Verdict:    RELEASED
  Duration:   11m 02s
  Source:     <vendor / report title>

  Step           Status      Verdict / Note
  ───────────── ──────────  ──────────────────────────────────
  tidigest      OK          ./threat-intel/2026-04-23.md
  tools         OK          2 installed (Sliver, impacket)
  simulate      OK          2026-04-23-apt-sliver-evilginx
  improve       OK          1 HIGH AV_CLEAN @4 cycles
  verify        OK          VERIFIED
  redact        OK          CLEAN
  push          OK          commit a5355e8 → origin/main

  Audit:        lab/pipeline.md  +  per-step audit files
  GitHub:       https://${PUBLISH_HOST}/${PUBLISH_REPO}/commit/a5355e8
═══════════════════════════════════════════════════════════════
```

For a failure:

```
═══════════════════════════════════════════════════════════════
  PIPELINE FAILED — <campaign slug>
═══════════════════════════════════════════════════════════════
  Verdict:    FAILED at verify
  Stopped at: step 5 of 8

  Step           Status      Verdict / Note
  ───────────── ──────────  ──────────────────────────────────
  tidigest      OK          ./threat-intel/2026-04-23.md
  tools         OK          1 installed (Sliver)
  simulate      OK          2026-04-23-apt-sliver-campaign
  improve       PARTIAL     1 HIGH cap@6 (still flagged)
  verify        FAIL        FAILED (step 6 — DLL not found)
  redact        not run
  push          not run

  Reason:       Verify step 6 failed: AVK.dll not found in
                Startup folder after VBS execution.

  Next:         Fix the simulate walkthrough and re-run:
                /pipeline <slug> --from-verify

  Audit:        lab/pipeline.md
═══════════════════════════════════════════════════════════════
```

### Exit Criteria
- `pipeline.md` written
- `pipeline_state.json` finalized
- Console summary printed

---

## PHASE 9 — NOTIFY (EMAIL)

After Phase 9, send a pipeline report email to the operator. This phase is **non-blocking** — if the email fails to send, the pipeline still succeeds.

### 9.1 Build Notification Payload

Create a JSON file at `/tmp/pipeline_email_<slug>.json` with the following structure:

```json
{
  "to": "${NOTIFY_EMAIL}",
  "campaign_slug": "<slug>",
  "verdict": "<pipeline verdict>",
  "finished_at": "<YYYY-MM-DD HH:MM UTC>",
  "duration": "<human-readable duration>",
  "ti_source": "<vendor / report title (date)>",
  "ti_summary": "<1-2 sentence summary of the threat intel>",
  "steps": [
    {"name": "tidigest", "status": "OK|SKIP|FAIL", "detail": "<short detail>"},
    ...
  ],
  "went_well": [
    "<what succeeded or was notable about this run>"
  ],
  "could_be_better": [
    "<what was suboptimal, slow, or limited>"
  ],
  "already_improved": [
    "<what the pipeline or skill suite has improved since earlier runs>"
  ],
  "github_url": "https://${PUBLISH_HOST}/${PUBLISH_REPO}/commit/<sha>"
}
```

#### Content guidelines for the three feedback sections:

**What went well** — focus on concrete outcomes:
- Autonomous completion without human intervention
- Self-healing (auto-fixed build errors, Docker issues, etc.)
- Fidelity scores and detection coverage
- Successful AV evasion after improve cycles
- Novel campaign type handled (first Docker campaign, first supply-chain lab, etc.)

**What could be better** — focus on actionable improvements:
- Duration bottlenecks (which phase was slowest and why)
- Skipped phases and why (e.g. no Linux AV gate, no improve candidates)
- Quality gaps (low fidelity scores, missing detection types, incomplete TTP coverage)
- Infrastructure issues (SSH timeouts, Docker build retries, model collapses)

**Already improved** — reference past fixes that prevented issues in this run:
- Chunked improve mode preventing model collapse
- `--allowedTools` flag enabling non-interactive execution
- Docker campaign support (if applicable)
- Any improvement from the memory system's feedback records

### 9.2 Send Email

```bash
VENV_PYTHON="${VENV_PYTHON}"
SEND_SCRIPT="${SEND_EMAIL}"

"${VENV_PYTHON}" "${SEND_SCRIPT}" /tmp/pipeline_email_<slug>.json
```

### 9.3 Handle Failures

If the send script exits non-zero, log a warning in the console summary but do not fail the pipeline:

```
  ⚠ Email notification failed: <error message>
    Re-send manually:
    ${VENV_PYTHON} ${SEND_EMAIL} /tmp/pipeline_email_<slug>.json
```

### 9.4 Skip Conditions

Skip the notification if:
- `--skip-notify` flag was passed
- The pipeline verdict is `PRE-FLIGHT FAILED` (nothing meaningful to report)

### Exit Criteria
- Email sent to operator (or failure logged as warning)
- `/tmp/pipeline_email_<slug>.json` preserved for manual re-send if needed

---

## INVOCATION PATTERNS

| Invocation | Behavior |
|------------|----------|
| `/pipeline` | Full chain from /tidigest through /push |
| `/pipeline <url>` | Full chain, URL passed to /tidigest |
| `/pipeline <slug>` | Auto-detect entry point based on existing artifacts |
| `/pipeline <slug> --from-verify` | Start from Phase 5 (v1.0 behavior) |
| `/pipeline <slug> --from-improve` | Start from Phase 4 |
| `/pipeline <slug> --from-simulate` | Start from Phase 3 |
| `/pipeline --skip-tidigest --ti-file <path>` | Use existing threat intel file |
| `/pipeline --skip-tools` | Skip tool provisioning |
| `/pipeline --skip-simulate` | Requires existing campaign |
| `/pipeline --skip-improve` | Skip improve loop |
| `/pipeline --skip-verify` | Skip verification |
| `/pipeline --skip-redact` | Skip redaction |
| `/pipeline --skip-push` | Skip git push |
| `/pipeline --improve-cap N` | Override combined cycle cap (default 6, max 10) |
| `/pipeline --skip-notify` | Skip email notification |
| `/pipeline --dry-run` | Pre-flight only, no mutations |

---

## ANTI-PATTERNS

- ❌ **Auto-fixing a sub-skill failure.** If `/verify` says step 7 failed, the orchestrator does **not** patch the README. The operator decides.
- ❌ **Continuing past a non-clean release-phase verdict.** The verdict gates in Phases 5–8 are hard.
- ❌ **Inlining a sub-skill's logic.** If you find yourself doing `git push` from inside the orchestrator instead of invoking `/push`, you've lost the pre-commit secret scan.
- ❌ **Auto-installing commercial/proprietary tools.** Cobalt Strike, Brute Ratel, Nighthawk — log and skip, never install.
- ❌ **Looping /improve indefinitely.** The combined cap (default 6) is hard. Past the cap, the pipeline continues to the release phases.
- ❌ **Skipping the AV check between /improve re-invocations.** The entire point of the loop is AV-gated iteration.
- ❌ **Installing tools on victim or inference.** Tool provisioning targets attacker only. victim is the Windows victim; inference is the LLM host.
- ❌ **Running /improve on LOW/NONE priority payloads in the automated loop.** Those priorities were set by /simulate based on AV verdict, stubbiness, and fidelity scoring.
- ❌ **Treating RELEASED + AV_RESIDUAL as a failure.** It is a valid release. The campaign demonstrates the TTP chain.
- ❌ **Provisioning tools the threat intel does not mention.** Phase 2 is strictly driven by what the report says.
- ❌ **Re-running a failed release sub-skill from inside the orchestrator.** If `/redact` failed, running it again gives the same result. Stop, report, let the operator fix.
- ❌ **Modifying campaign files outside of the sub-skills.** The orchestrator only writes `pipeline.md` and `pipeline_state.json`.
- ❌ **Treating `RELEASED + SKIPS` as a clean release.** The skipped step's guarantee is unmet by this run.
- ❌ **Using `$(date +%Y-%m-%d)` to find the new campaign directory.** The campaign date in the slug comes from the TI report date, which may differ from today's UTC date (the pipeline runs at 3 AM UTC; the TI may be from yesterday). Always use the before/after directory diff from Phase 3.1.
- ❌ **Re-running a full pipeline on a campaign that already has `lab/pipeline.md`.** That campaign was already released. If the pipeline detects a stale slug instead of a new campaign, it must abort — not silently re-enter the improve loop for 28 hours. The `pipeline.md` guard catches this.
