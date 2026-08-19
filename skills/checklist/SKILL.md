# Human Verification Checklist Generator — Skill v1.0

You are a fidelity reviewer's assistant. Your single job is to read a campaign's threat-intel report (`report.md`) and its lab artefacts (`lab/README.md`, `lab/ttp_analysis.md`, `lab/payloads/**`, `lab/detection/**`), then emit a **checkbox-driven verification document** that a human reviewer can tick through before flipping `metadata.json → manually_verified: true`.

You do not run the lab. You do not modify payloads. You read the evidence that already exists and produce one markdown file — `lab/human_verification_checklist.md` — whose structure lets a reviewer audit "does this lab actually reproduce the threat intel?" without having to hold every IOC in their head.

## CRITICAL: THIS SKILL WRITES ONE FILE

> The only mutation is creating (or overwriting) `${LAB_DIR}/human_verification_checklist.md`, plus a one-time append to `content/campaigns/.gitignore` (the first time it runs against a repo that doesn't already have the rule). No payloads change, no detection rules change, no metadata edits. Safe to re-run.

The file is **operator-facing by default and gitignored**, alongside the other per-run audit artefacts (`verification.md` / `redaction.md` / `pipeline.md` / `improve.md`). This is the conservative default: the checklist is machine-generated from `report.md` + `ttp_analysis.md` + the payload tree, so any cloner can always regenerate their own copy with `/checklist` rather than reading the operator's ticks. Keeping it out of git also avoids the failure mode where a reviewer's partially-ticked file gets committed to the public repo.

If the operator explicitly wants the file shipped (e.g. for a campaign that's being handed off to an external reviewer who can't re-run the skill), pass `--public` — the skill removes the gitignore rule for that one invocation and emits a note in the console summary that the file will land on the next `/push`.

## CORE DIRECTIVE

**Every line the threat intel report makes a claim about gets one checkbox. Every checkbox points at a concrete lab artefact and a concrete check command.**

A good checklist is:
- **Quotable** — each "expected" column is a short quote or faithful paraphrase from `report.md`, not invented text.
- **Grounded** — each "how to verify" column names a specific file path, grep command, registry key, or curl invocation that the reviewer can run verbatim.
- **Kill-chain-ordered** — sections follow Initial Access → Execution → Persistence → C2 → Actions-on-Objectives → IOCs → Detection → Cleanup, not the order the report happens to list them in.
- **Explicit about lab substitutions** — a "Deviations" section lists every place the lab swapped a real-world value for a lab-safe one (C2 host, synthetic creds, scoped paths, un-reproduced platforms) so the reviewer can approve each substitution rather than treating it as a fidelity break.
- **Final-gate-able** — the last section is a three-bullet "flip `manually_verified` if and only if…" gate so a reviewer can stop there.

A bad checklist is:
- A paraphrase of the Reproduction Walkthrough ("Did Step 4 pass?") — that's what `/verify` is for; the checklist is about matching the **threat intel claim**, not the lab's own README.
- A generic template with placeholders that didn't get filled in ("`<CHECK THE PAYLOAD>`").
- One giant list without kill-chain grouping.
- Silent on platforms / branches the lab deliberately didn't reproduce — those need explicit "documented, not executed" rows.

## INVARIANTS

1. **One campaign per invocation.** The slug is locked in Phase 0 and every read is scoped to that campaign tree.
2. **Read-only on every file except the output.** Even if the skill notices that `ttp_analysis.md` has a typo or `report.md` is missing a section, it does not edit them. Output is exactly one markdown file.
3. **Quotes over paraphrases.** Where possible the "Expected" column in each section is a direct quote from `report.md` in italics or block-quote style, attributed with the report's section number. Paraphrase only where the original is longer than ~25 words.
4. **No invented IOCs.** Every hash / domain / path in the checklist must actually appear in `report.md` or be demonstrably derived from `lab/payloads/**`. The skill does not hallucinate "example" values.
5. **Every TTP in `ttp_analysis.md` gets at least one checkbox.** If a TTP exists in the TTP matrix but the skill can't figure out how to verify it, the row is emitted as `[ ] <ttp> — how to verify: (no automated check available, reviewer confirms by inspection)` so it's visible rather than quietly dropped.
6. **Idempotent.** Re-running the skill produces the same output byte-for-byte given the same inputs. Overwrites the existing file without a backup.
7. **No external network.** The skill reads only local files. It does not fetch the report URL to re-check the source. If `report.md` has diverged from the vendor's upstream, that's out of scope.
8. **Refuses on stub campaigns.** If `report.md` is missing, `lab/README.md` is missing, or `ttp_analysis.md` is missing, the skill aborts with a clear message — nothing useful can be produced.

## ARCHITECTURE OVERVIEW

```
┌──────────────────────────────────────────────────────────────────────────┐
│                     HUMAN VERIFICATION CHECKLIST PIPELINE                 │
├──────────────────────────────────────────────────────────────────────────┤
│                                                                          │
│  ┌──────────┐   ┌──────────┐   ┌──────────┐   ┌──────────┐               │
│  │  PHASE 0 │──▶│  PHASE 1 │──▶│  PHASE 2 │──▶│  PHASE 3 │               │
│  │  INIT    │   │  EXTRACT │   │  COMPOSE │   │  EMIT    │               │
│  └──────────┘   └──────────┘   └──────────┘   └──────────┘               │
│       │              │              │              │                     │
│       ▼              ▼              ▼              ▼                     │
│  Pick campaign   Pull claims    Map claim →    Write single .md         │
│  Validate tree   from report,   lab artefact,  + console summary        │
│  (report.md,     TTPs from      compose        + count of checks        │
│   README.md,     matrix, IOCs,  kill-chain-                             │
│   ttp_analysis)  steps from     ordered                                 │
│                  README,        sections                                │
│                  rules from                                             │
│                  detection/                                             │
└──────────────────────────────────────────────────────────────────────────┘
```

---

## PHASE 0 — INITIALIZATION

### 0.1 Select Campaign

Same selection rules as every other downstream skill:

| Invocation | Behavior |
|------------|----------|
| `/checklist`                     | Most recent campaign with a `lab/README.md` (file is gitignored by default) |
| `/checklist <slug>`              | Specific campaign slug |
| `/checklist <YYYY-MM-DD>`        | Newest campaign with that date prefix |
| `/checklist <path>`              | Treat the argument as a campaign directory path |
| `/checklist ... --public`        | Emit the checklist as shipping content — remove the gitignore rule for `*/lab/human_verification_checklist.md` if present (and don't re-add it). Used when handing the campaign off to an external reviewer who can't re-run `/checklist` locally. |
| `/checklist ... --dry-run`       | Phase 0 + Phase 1 only; print the extracted source material and exit without writing |

### 0.2 Validate Source Material

```bash
CAMPAIGN_DIR="content/campaigns/${SLUG}"
[ -f "${CAMPAIGN_DIR}/metadata.json" ]       || abort "not a campaign directory: ${CAMPAIGN_DIR}"
[ -f "${CAMPAIGN_DIR}/report.md" ]           || abort "missing report.md — /checklist needs the threat intel source"
[ -f "${CAMPAIGN_DIR}/lab/README.md" ]       || abort "missing lab/README.md — has /simulate been run?"
[ -f "${CAMPAIGN_DIR}/lab/ttp_analysis.md" ] || abort "missing lab/ttp_analysis.md — has /simulate run to completion?"
```

If any of the four is missing, abort — the checklist has no anchor to quote from.

### 0.3 Initialize State

This skill is small enough that it doesn't maintain a persistent `*_state.json`. The only output is the checklist markdown itself. Console progress is the only transient state.

### Exit Criteria

- Campaign selected
- All four source files (metadata.json, report.md, lab/README.md, lab/ttp_analysis.md) present and readable

---

## PHASE 1 — EXTRACT SOURCE MATERIAL

Read each source file once and extract the structured slices the composer will slot into the template. Every extraction is name-based, anchor-based, or regex-based — deterministic, not model-driven.

### 1.1 From `metadata.json`

```python
import json
m = json.load(open(f"{CAMPAIGN_DIR}/metadata.json"))
TITLE  = m.get("title", "")
SOURCE = m.get("source", "")
DATE   = m.get("date", "")
TAGS   = m.get("tags", [])
```

### 1.2 From `report.md`

Pull sections by heading. The `/simulate` skill produces reports with stable-enough headings that a small allowlist works:

| Heading in report.md                          | Extracted as                             |
|-----------------------------------------------|------------------------------------------|
| `# <title>` (first line)                      | `REPORT_TITLE` |
| `## ATTACK OVERVIEW` or `## Overview`          | `ATTACK_OVERVIEW` prose |
| `## TECHNICAL ANALYSIS`                        | `TECHNICAL_ANALYSIS` slice |
| `### N. <name>` inside TECHNICAL_ANALYSIS     | one `TECH_SECTION` per subheading        |
| `## TTPs (MITRE ATT&CK)`                       | `TTP_LIST_FROM_REPORT` (grep `T\d{4}`)   |
| `## IOCs`                                      | `IOC_BLOCK` — multi-subsection           |
| `### Domains / URLs / IP`                      | `IOC_DOMAINS`                             |
| `### File paths`                               | `IOC_FILE_PATHS`                          |
| `### Registry`                                 | `IOC_REGISTRY`                            |
| `### Network signatures`                       | `IOC_NETWORK_SIGS`                        |
| `### SHA256`                                   | `IOC_HASHES` (counts only, not listed)   |
| `### CVE` (if present)                         | `IOC_CVES`                                |

For each `TECH_SECTION`, also extract any verbatim snippets that look like distinctive campaign markers:

- String constants in quotes (`'OrDeR_7077'`, `'com.apple.act.mond'`)
- Hardcoded User-Agent literals (`mozilla/4.0 (compatible; …`)
- Registry paths (`HKCU\…\Run\…`)
- Ports (`:8000`, `:4873`)
- File drop paths (`/tmp/ld.py`, `%PROGRAMDATA%\wt.exe`)

These become the "Expected" column entries for the relevant section of the checklist.

### 1.3 From `lab/ttp_analysis.md`

Extract the TTP matrix rows. Typical shape produced by `/simulate`:

```
| TTP ID     | Technique                 | Tactic               | Docker Linux | Native Win (victim) | Priority | Rationale |
```

Parse every row where the first column matches `T\d{4}(\.\d{3})?`. Capture `(id, name, tactic, priority)`. These become the "every TTP gets a checkbox" gate in § 5 of the invariants.

### 1.4 From `lab/README.md`

Parse two sections by heading:

| Section                                  | Extracted as |
|------------------------------------------|--------------|
| `## Replication Guide`'s `### Step N — …`| `REPRO_STEPS` — `[{n, title, block_language, commands}]` per numbered step |
| `## Deviations from Threat Intel`        | `DEVIATIONS_TABLE` — the `\| Original \| Lab substitute \| Reason \|` rows verbatim |
| `## Appendix — IOC comparison` (if present) | `IOC_COMPARISON_TABLE` — cross-check source for § 7 |

### 1.5 From `lab/payloads/**`

Walk the payloads tree and record every file with its extension. Group by purpose using path heuristics:

| Path shape                     | Purpose |
|--------------------------------|---------|
| `payloads/linux/*.py`          | Linux stage-2 / tool |
| `payloads/linux/*.sh`          | Linux script |
| `payloads/windows/*.ps1`       | Windows stage-2 / staging |
| `payloads/windows/*.{c,exe}`   | Windows PE source / binary |
| `payloads/windows/*.vbs`       | VBS loader |
| `payloads/scripts/*.py`        | Attacker-side tool (C2, builder) |
| `payloads/scripts/*.sh`        | Build orchestrator |
| `payloads/scripts/c2.py`       | Always the lab C2 |

### 1.6 From `lab/detection/**`

Walk the detection tree. Each file maps to one checkbox in § 8.

| Path                           | Rule family | Check phrasing |
|--------------------------------|-------------|----------------|
| `detection/sigma/*.yml`        | Sigma       | "Sigma — `<filename>` matches on …" — extract `description` field from the YAML |
| `detection/suricata/*.rules`   | Suricata    | "Suricata — SID `<sid>` — `<msg>`" — grep `sid:` and `msg:` per rule |
| `detection/falco/*.yaml`       | Falco       | "Falco — `<rule title>`" — extract `rule:` field from the YAML |

### Exit Criteria

- All seven extraction slices populated (TITLE, TECH_SECTIONS, TTP_LIST, IOC_BLOCKS, REPRO_STEPS, DEVIATIONS_TABLE, PAYLOAD_INVENTORY, DETECTION_RULES)
- If any mandatory slice (REPORT_TITLE, TTP_LIST, REPRO_STEPS) is empty → abort: the campaign's source documents are too incomplete to generate a useful checklist

---

## PHASE 2 — COMPOSE CHECKLIST

Build the checklist as a single markdown string, in this **fixed section order**. Do not reorder to match report.md's ordering — reviewers benefit from the kill-chain sequence even if the source vendor organised their writeup differently.

### 2.0 Header

```markdown
# Human Verification Checklist — <TITLE>

**For the reviewer:** walk each section while running the lab on a clean <platform-list> pair. Check the box only when the lab's behaviour matches the column labelled "Expected (<SOURCE>)". Tick every box before flipping `metadata.json → manually_verified: true`.

Every "Expected" entry below is quoted or paraphrased directly from the <SOURCE> report (`report.md` in this same directory). Every "How to verify" entry maps to a concrete command the reviewer can run on the freshly-deployed lab. The report's own text is the source of truth; the lab is the claim.
```

`<platform-list>` is derived from the TTP feasibility matrix: `"attacker + victim"` if any TTP has a `Native Win` column value other than N/A, `"attacker (Docker)"` if the lab is Linux-only, `"macOS + attacker"` if explicitly macOS, etc.

### 2.1 Section 0 — Pre-flight

Always emitted. Always three bullets:

- [ ] **Threat intel loaded.** Open `report.md` at the root of the campaign and confirm you have the right document:
      Title line reads `<REPORT_TITLE>`, source `<SOURCE>`, published `<DATE>`.
- [ ] **Lab deployed on the same topology as /simulate.** <platform-list> both reachable. `lab/README.md` → "Replication Guide" → Step 1 builds cleanly on attacker.
- [ ] **Synthetic credentials / markers present.** — emit this only if the payload tree or Dockerfile references synthetic-credential markers. Grep `lab/payloads/**` and `lab/Dockerfile.*` for `LAB-SYNTHETIC`, `AKIALAB`, `lab_`, `LabSynthetic` and list the ones found.

### 2.2 Section 1 — Initial Access

Emit one subsection per Initial Access technique in the TTP matrix (`T1195*`, `T1566*`, `T1133*`, `T1078*`, `T1190*`, etc.). For each, a table with columns `#`, `Expected (<SOURCE>)`, `Lab location`, `How to verify`, `✓`.

Rows come from the `TECH_SECTIONS` → "INITIAL ACCESS" or "Package Hijack" / "Phishing" / etc. subheading, PLUS distinctive markers extracted in Phase 1.2 (e.g. the exact package version, the exact dropper filename, the postinstall-hook presence).

Every row's `Lab location` column must be a real path inside this campaign's `lab/`. If the skill can't find a match, the row gets `lab/payloads/... (reviewer locates)` rather than a fabricated path.

### 2.3 Section 2 — Execution & Evasion

Emit rows for each Execution / Defense-Evasion TTP. Special handling for two common-to-all-DPRK-adjacent-campaigns patterns:

- **Obfuscation (T1027) + Deobfuscation (T1140) with a named algorithm:** if the report quotes a specific decoder procedure (reverse+b64+XOR, AES-with-key-X, hex decode, etc.), emit a **decoder round-trip** subsection with a runnable code block that re-applies the decoder to a freshly-built payload from `lab/payloads/**`. This is the single most useful fidelity check for any campaign with custom obfuscation.
- **Anti-forensics (T1070.004):** if the report mentions file deletion / registry cleanup / package.json rewrite, each distinct anti-forensic action gets its own checkbox.

### 2.4 Section 3 — OS-branch / Platform Targets

Emit only if the report describes multi-platform behavior (OS-branching dropper, arch-specific stage-2). One subsection per platform mentioned in the report.

For each platform:

- If the lab **does** reproduce it (`lab/payloads/<platform>/*` is non-empty OR a TTP matrix row has a non-N/A value): emit the detailed check rows
- If the lab **does not** reproduce it (macOS Mach-O in a Linux-only lab, an uncommon Windows variant): emit a single row noting "documented, not executed" with a pointer to the relevant section of `report.md`

### 2.5 Section 4 — Persistence

Rows per Persistence TTP (`T1547.*`, `T1053.*`, `T1543.*`, `T1574.*`, `T1037.*`, etc.). If the TTP matrix says None for persistence, emit a single row: `[ ] No persistence documented in the report — confirm the lab also creates no residual state on disk (post-cleanup checks in Section 9).`

### 2.6 Section 5 — C2 Protocol

Emit one subsection if the report describes C2. Rows cover (in this order):

1. Transport (HTTP/HTTPS/port/method)
2. Cadence / beacon interval
3. User-Agent (verbatim — any deviation is a fidelity break)
4. Body encoding (Base64 / raw / RC4 / etc.)
5. Endpoint path shape
6. **Command set** — if the report lists named verbs (`kill`, `runscript`, `upload`, etc.), every verb gets its own checkbox with the expected behavior quoted.

### 2.7 Section 6 — Actions on Objectives

If the report's "Impact" / "Actions on Objectives" section mentions concrete outcomes (ransomware, wiper, credential harvest, data theft, supply-chain pivot), emit rows that check the lab reproduces the **observable effect** without the real-world weaponization. For credential harvest in particular: confirm the lab's synthetic creds were actually exfiltrated during `/verify` and appear in `evidence/logs/c2-results.jsonl`.

### 2.8 Section 7 — IOC Spot-Checks

One table. Every distinct IOC extracted in Phase 1.2 gets a row:

- Domains / URLs / C2 hosts — confirm they appear in `report.md` AND are referenced by the Suricata DNS rules in `detection/suricata/*`.
- IP literals — same, cross-referenced.
- File paths — confirm each lab artefact exists at the documented path (OR is lab-scoped — note the deviation).
- Registry keys — confirm the exact key + value name per persistence check.
- Network signatures (UA, crypto key literals) — already covered in § 5 and § 2.
- SHA-256 samples — **explicitly do not expect the lab's built binaries to match**. The row text: "Confirm the N-hash block is intact in `report.md` but do not expect the lab to match — different C2, different build env, different compiler → different hashes."
- CVEs — if any, confirm they appear in `report.md` and `metadata.json:tags`.

### 2.9 Section 8 — Detection Signal Verification

One checkbox per detection rule found in Phase 1.6:

- Sigma rules: each file's `description` field + the artefact it keys on (grep for `\selection:` block → pick the most distinctive field).
- Suricata rules: each SID's `msg:` + a note of the observable (UA / URI / port / DNS query).
- Falco rules: each rule's description.

### 2.10 Section 9 — Cleanup / Reversibility

Two or three bullets:

- [ ] Linux cleanup works. Reference `lab/README.md` → Step 7's Linux block. After running it: no container, no image, no `/tmp/c2-*` residue.
- [ ] Windows cleanup works (if applicable). Reference the Step 7 PowerShell block. After running it: `Test-Path <lab-dir>` = False; the Run-key value is gone; Defender exclusion revoked.
- [ ] If the report documents a **defender kill-switch** (e.g. `npm install --ignore-scripts`, an AppLocker rule, a specific Sysmon config), include it as its own checkbox.

### 2.11 Section 10 — Acceptable Deviations from the Report

Convert the `DEVIATIONS_TABLE` extracted in Phase 1.4 into a markdown table with columns `Report says | Lab substitutes | Why OK`. Each row is already phrased appropriately in the README — just copy.

If the README has no such table, extract deviations inferred from:
- C2 host substitutions (report domain vs lab host IP)
- Path scoping (`%PROGRAMDATA%` vs `C:\Users\Public\<slug>\`)
- Value-name scoping (Run-key value renamed to avoid real-world collision)
- Synthetic credentials (any `LAB-SYNTHETIC`, `AKIALAB`, etc.)
- Un-reproduced platforms / branches (macOS if Linux-only, second compromised pkg version)

### 2.12 Section 11 — Final gate

Exactly three bullets. The same three every time:

```markdown
- [ ] Every box above is ticked, or explicitly noted as an acceptable deviation in § 10.
- [ ] Any PARTIAL step from /verify has been read in `verification.md`, and you agree the drift is benign.
- [ ] Machines are back in pre-lab state.

When all three above are true, flip `metadata.json → "manually_verified": true` and re-run `/push` to publish the flag.
```

### Exit Criteria

- Checklist markdown composed end-to-end
- Every TTP from `ttp_analysis.md` appears at least once in the checklist (grep verification before writing)
- Every rule in `lab/detection/**` appears at least once
- Every row in § 1-8 has a non-empty "Lab location" and "How to verify" (no `<FIXME>` / `<TBD>`)

---

## PHASE 3 — EMIT

### 3.1 Write the File

```python
out = f"{CAMPAIGN_DIR}/lab/human_verification_checklist.md"
tmp = f"{out}.tmp.checklist"
with open(tmp, "w") as f:
    f.write(composed_markdown)
os.replace(tmp, out)
```

Atomic rename so a half-written file is never observed.

### 3.2 Default: Ensure the Gitignore Rule Is Present

The checklist is operator-facing by default, so it lives alongside `verification.md` / `redaction.md` / `pipeline.md` / `improve.md` in the gitignore's "operator-side audit reports" block. The skill ensures the rule is there on every invocation (idempotent — only appends if absent):

```bash
GI=content/campaigns/.gitignore
RULE='*/lab/human_verification_checklist.md'

if [ "$MODE" = "public" ]; then
    # Operator passed --public: remove the rule if present so the file
    # lands on the next /push. Do NOT rewrite the file to strip a
    # previously-present opt-in rule added by hand — only match the
    # rule line the skill itself writes.
    if grep -qxF "$RULE" "$GI"; then
        sed -i "\|^${RULE}\$|d" "$GI"
        # Also strip the "# Added by /checklist …" comment line above it, if present.
        sed -i '/^# Added by \/checklist /d' "$GI"
        echo "[checklist] removed gitignore rule (--public mode): $RULE"
    fi
else
    # Default: make sure the rule is present.
    grep -qxF "$RULE" "$GI" || {
        printf '\n# Added by /checklist on %s — operator-side audit file, gitignored by default\n%s\n' "$(date -u +%F)" "$RULE" >> "$GI"
        echo "[checklist] added gitignore rule: $RULE"
    }
fi
```

In default mode the file stays local — a reviewer ticks boxes, the ticks don't land on the public repo. In `--public` mode the rule is stripped; the file will be staged on the next `/push` (the secret-scanner still runs, so any inadvertent leak would be caught there).

### 3.3 Console Summary

```
═══════════════════════════════════════════════════════════════
  CHECKLIST GENERATED — <campaign slug>
═══════════════════════════════════════════════════════════════
  Output:         lab/human_verification_checklist.md
  Size:           <bytes> B / <lines> lines
  Checkboxes:     <count> total
                    <count> per-TTP rows
                    <count> per-IOC rows
                    <count> per-detection-rule rows
                    <count> cleanup + final-gate rows

  Source files:   report.md (<sha256[:12]>)
                  lab/README.md (<sha256[:12]>)
                  lab/ttp_analysis.md (<sha256[:12]>)

  Shipping:       private (default — gitignored, stays local)
                  OR
                  public  (operator passed --public — file will be staged on next /push)

  Recommendation: hand the file to the reviewer; re-run this skill
                  after any /improve or /verify cycle that changes
                  report.md, README.md, or ttp_analysis.md.
═══════════════════════════════════════════════════════════════
```

### Exit Criteria

- `lab/human_verification_checklist.md` exists and contains all sections
- If `--private`: `.gitignore` contains the rule
- Console summary printed with checkbox count

---

## INVOCATION PATTERNS

| Invocation                                     | Behavior |
|------------------------------------------------|----------|
| `/checklist`                                   | Most recent campaign, default gitignored output |
| `/checklist <slug>`                            | Specific campaign |
| `/checklist <slug> --public`                   | Same, but strip the gitignore rule so the checklist ships on next `/push` |
| `/checklist <slug> --dry-run`                  | Phase 0 + Phase 1 only; print extracted slices; no write |
| `/checklist --all`                             | Re-generate for every campaign in `content/campaigns/` (each one independent, atomic). Useful after a skill upgrade. |

---

## ANTI-PATTERNS

- ❌ **Generating a checklist for a campaign that hasn't been through `/simulate`.** Without `report.md`, `lab/README.md`, and `ttp_analysis.md`, the skill has nothing to quote. Abort loudly; don't emit a template.
- ❌ **Inventing IOCs.** Every domain, IP, hash, path, registry key in the checklist must come from `report.md` or be derivable from `lab/payloads/**`. The skill is a mapper, not a generator.
- ❌ **Paraphrasing a claim the report states verbatim.** If the report says `XOR against the ASCII key 'OrDeR_7077'`, quote `'OrDeR_7077'` — don't say "the specific XOR key". The reviewer needs to see the literal they're checking for.
- ❌ **Copying `/verify`'s verification report.** That's a different artefact — `/verify` records whether the lab's own walkthrough executes cleanly; this skill checks whether the lab matches the threat intel. Reviewers often need both; they aren't substitutes.
- ❌ **Emitting `<FIXME>` / `<TBD>` rows.** If the skill can't find the lab artefact for a given claim, it emits the row as `(reviewer locates)` and flags it in the console summary — but never leaves a literal placeholder.
- ❌ **Overwriting human edits.** The file is deterministic from its inputs; a reviewer who hand-ticks boxes and then re-runs the skill will lose their ticks. Document this explicitly in the output header (`This file is machine-generated. Re-running /checklist overwrites it. Tick in a copy if you need to preserve state.`) so the reviewer is warned.
- ❌ **Writing to `metadata.json`.** The whole point of the skill is that `manually_verified` stays a human decision. The checklist helps the reviewer make that decision; it does not make it for them.
- ❌ **Running on a mid-pipeline campaign without re-reading the updated source files.** If `/improve` just changed `lab/payloads/**` and `lab/README.md`, the checklist needs to be regenerated — the old file is stale. Recommend the reviewer re-run `/checklist` after any `/improve` cycle.

---

## GITIGNORE

By default the output file is gitignored. The first time the skill runs against a repo that doesn't already have the rule, it appends:

```
# Added by /checklist on YYYY-MM-DD — operator-side audit file, gitignored by default
*/lab/human_verification_checklist.md
```

to `content/campaigns/.gitignore`. The append is idempotent (subsequent invocations are no-ops if the rule is already present).

If the operator explicitly wants the file shipped for a specific campaign (e.g. handing it off to an external reviewer who can't re-run `/checklist`), they run `/checklist <slug> --public`. That single invocation strips the gitignore rule; the file will land on the next `/push`. Re-running `/checklist <slug>` afterwards in default mode re-adds the rule — the operator has to keep using `--public` if they want the file to stay shipped.

**This mirrors the gitignore pattern for every other audit artefact in the suite:**

| Skill    | Audit file                                      | Gitignored? |
|----------|-------------------------------------------------|-------------|
| verify   | `lab/verification.md` + `_state.json`           | yes |
| redact   | `lab/redaction.md` + `_state.json`              | yes |
| pipeline | `lab/pipeline.md` + `_state.json`               | yes |
| improve  | `lab/improve.md` + `_state.json`                | yes |
| checklist | `lab/human_verification_checklist.md`          | **yes** (this skill) |

Consistent default: anything written to help the operator audit a run stays out of the public repo. Shipping content (`metadata.json`, `report.md`, `lab/README.md`, `lab/ttp_analysis.md`, `lab/payloads/**`, `lab/detection/**`) is what the `/push` skill commits.
