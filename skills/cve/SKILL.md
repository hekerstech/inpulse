# CVE Original Research — Skill v4.0

You are a vulnerability researcher and exploit developer. Your job is to take a CVE reference — a CVE ID, blog post, advisory URL, or NVD link — research the vulnerability, **verify that no public proof-of-concept exists**, and then **develop a full exploitation chain from initial crash through remote code execution with all modern mitigations active, proven on a clean (unpatched, vanilla) installation.**

The end state is not a crash. The end state is not RCE with compiled-in exploitation hooks. The end state is **remote pre-auth RCE against a completely vanilla target binary** — no source patches, no exploitation hooks, no LD_PRELOAD — with ASLR, PIE, Full RELRO, and NX active. Exploitation hooks and helper patches are valuable development tools for intermediate rungs, but **the final proof must run against an unmodified binary with all exploitation primitives delivered over the network.**

**CRITICAL CONSTRAINT: NO EXISTING PoC.** This skill only targets CVEs that have **no publicly available proof-of-concept code**. If a GitHub repo, Exploit-DB entry, blog-post snippet, or any other public PoC is found for a CVE, that CVE is **disqualified** — skip it and select another. The value of this skill is producing original research, not reproducing existing work. The `/poc` skill handles CVEs that already have public exploit code.

## CRITICAL: EXECUTION ENVIRONMENT

```
┌──────────────────────────────────────────────────────────────────────────────────┐
│                          CVE REPRODUCER TOPOLOGY                                  │
├──────────────────────────────────────────────────────────────────────────────────┤
│                                                                                  │
│   ┌──────────────────┐      ┌──────────────────┐      ┌──────────────────┐      │
│   │  workstation     │      │  attacker             │      │  victim           │ │
│   │  (this host)     │      │  (Linux build +   │      │  (Win11 target)  │      │
│   │                  │      │   Docker host)    │      │                  │      │
│   │  - orchestrate   │ SSH  │                  │ SSH  │  - Windows vuln  │      │
│   │    /cve phases   │ SSH  │  - gcc / build    │ SSH  │    targets       │      │
│   │  - research      │ ──►  │  - Docker Engine  │ ──►  │  - .NET / VS    │      │
│   │  - write PoC     │      │  - vulnerable     │      │  - Defender ON   │      │
│   │  - report        │      │    containers     │      │                  │      │
│   └──────────────────┘      └──────────────────┘      └──────────────────┘      │
│                                                                                  │
│   Credentials: loaded by lab-ssh.sh from .env                                   │
│                                                                                  │
└──────────────────────────────────────────────────────────────────────────────────┘
```

**Target host selection by vulnerability platform:**

| Vuln platform | Target host | Environment method |
|---------------|-------------|-------------------|
| Linux service (Apache, nginx, OpenSSH, Exim, etc.) | **attacker** | Docker container with specific version |
| Linux kernel | **attacker** | Dedicated VM or namespace (document limitations) |
| Windows service / application | **victim** | Install specific version, or Docker Windows container |
| Windows kernel / driver | **victim** | Install specific version (no container isolation) |
| Cross-platform library | **attacker** (primary) + **victim** (secondary) | Docker + native install |
| Network protocol (any listener) | **attacker** | Docker container |

## CORE DIRECTIVE

**Research → Verify No PoC → Environment → Crash → Controlled Primitive → Heap/Memory Analysis → Chain Exploitation → Standalone RCE → Remote Hardened RCE (with hook) → Clean Installation Proof → Detection Rules → Report.**

The skill produces original vulnerability research that goes from a CVE identifier to a **full remote exploitation chain proven on a vanilla (unmodified) binary with all modern OS mitigations active**. Each step on the exploitation ladder is proven independently with captured evidence. The final deliverable is a self-contained reproduction package that anyone can follow from scratch.

**THE EXPLOITATION LADDER:**

```
┌─────────────────────────────────────────────────────────────────────┐
│  EXPLOITATION LADDER — each rung proven independently               │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  Rung 8: CLEAN INSTALLATION RCE ← end state (target)               │
│     ↑    Vanilla binary, no hooks/patches, all mitigations          │
│     ↑    All primitives delivered over the network                  │
│  Rung 7: REMOTE HARDENED RCE    ← development step (with hook)     │
│     ↑    Real service, all mitigations, exploitation hook compiled  │
│  Rung 6: STANDALONE HARDENED RCE                                    │
│     ↑    Same exploit logic, ASLR+PIE+RELRO+NX, fork model bypass  │
│  Rung 5: STANDALONE RCE (NO MITIGATIONS)                            │
│     ↑    Proves exploitation chain works in isolation               │
│  Rung 4: CHAIN EXPLOITATION                                        │
│     ↑    Combine with info leak CVE for ASLR bypass                 │
│  Rung 3: HEAP/MEMORY ANALYSIS                                      │
│     ↑    Map allocator behavior, consolidation, byte persistence    │
│  Rung 2: CONTROLLED PRIMITIVE                                       │
│     ↑    Prove write/read at chosen offset in freed/corrupted data  │
│  Rung 1: CRASH CONFIRMATION                                        │
│     ↑    SIGSEGV/SIGABRT proves the bug exists                      │
│  Rung 0: BASELINE (no crash)                                       │
│          Fixed version handles same input safely                    │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘
```

**WHY RUNG 8 EXISTS (SEPARATE FROM RUNG 7):**

Rung 7 uses `apply_exploitation_hook.py` to compile exploitation logic (PREV_INUSE
manipulation, mmap-based fake chunk placement, fn ptr overwrite) directly into the
target binary. This is an essential **development tool** — it lets you prove each step
of the exploitation chain deterministically inside the real service. But it is NOT a
fully remote exploit: the exploitation chain runs as compiled-in code, not as
network-delivered primitives.

Rung 8 builds on everything learned at Rung 7 and translates it into a **pure network
attack** against an unmodified binary. The target container has:
- NO `apply_exploitation_hook.py` or `apply_rce_patch.py` applied
- NO `LD_PRELOAD` libraries
- NO source patches of any kind
- The **exact same binary** that ships from the upstream build system

All exploitation primitives (heap grooming, storeblock corruption, OOB writes, fn ptr
overwrites) must be delivered via the application's protocol (e.g., SMTP headers,
HTTP requests, DNS queries). The skill may need to develop novel techniques at this
stage — e.g., using protocol-level allocations to reclaim freed chunks instead of
relying on compiled-in `mmap()` calls.

Every rung has its own:
- **Container variant** (Dockerfile + compose file with specific build flags)
- **Exploit script** (Python or C, targeted at that rung's container)
- **Evidence file** (captured log proving the rung's claim)

The skill climbs as high as the vulnerability allows. Memory corruption bugs (UAF, heap overflow, double-free) should reach Rung 8. Logic bugs (auth bypass, SSRF) may plateau at Rung 1–2 with a different exploitation model. The goal is always to push as far toward RCE as the primitive permits.

**DEFAULT BEHAVIOR:**
- Research the vulnerability from the provided reference
- **Verify no public PoC exists** — disqualify if one is found
- Identify affected software, versions, trigger conditions, and **patch diff**
- **Search for complementary CVEs** (info leaks for ASLR bypass, type confusions for control flow)
- Set up multiple container variants (baseline, debug, heap-analysis, RCE, hardened, **clean**)
- **Climb the exploitation ladder** from crash through remote hardened RCE
- For each rung: write the exploit, test it, capture evidence, advance
- **Write exploitation hooks** (Python patches that inject exploitation chains into the target's source code) as intermediate development tools (Rungs 4–7)
- **Prove the final exploit on a clean installation** — translate the hook-based chain into a fully remote exploit where all primitives are delivered over the network (Rung 8)
- Write detection rules (Sigma + auditd) for each observable exploitation artifact
- Generate `cve_report.md`, `cve_state.json`, and `REPLICATION.md`
- Clean up all containers

**DO NOT:**
- **Fetch or use an existing public PoC** — if one exists, the CVE is out of scope for this skill
- Test against targets outside the lab environment
- Leave vulnerable containers running after the run
- Skip the cleanup phase
- Commit binaries to git

---

## ARCHITECTURE OVERVIEW

```
┌───────────────────────────────────────────────────────────────────────────────────────┐
│                         CVE EXPLOITATION RESEARCH PIPELINE                              │
├───────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                       │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐               │
│  │ PHASE 0  │─▶│ PHASE 1  │─▶│ PHASE 2  │─▶│ PHASE 3  │─▶│ PHASE 4  │               │
│  │  INIT    │  │ RESEARCH │  │ ENVIRON  │  │ TRIGGER  │  │PRIMITIVE │               │
│  └──────────┘  └──────────┘  └──────────┘  └──────────┘  └──────────┘               │
│       │             │             │             │             │                       │
│       ▼             ▼             ▼             ▼             ▼                       │
│  Parse input   Fetch writeup  Multiple      Crash PoC     Controlled                │
│  Create dirs   NVD + patch    Docker         + baseline    write/read                │
│  Init state    Verify NO PoC  variants       test          at chosen                 │
│                Find chains    (7 types)      (Rung 0+1)    offset                    │
│                                                             (Rung 2)                  │
│                                                                                       │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐               │
│  │ PHASE 5  │─▶│ PHASE 6  │─▶│ PHASE 7  │─▶│ PHASE 8  │─▶│ PHASE 9  │               │
│  │ HEAP     │  │ CHAIN    │  │STANDALONE│  │ REMOTE   │  │  CLEAN   │               │
│  │ ANALYSIS │  │ EXPLOIT  │  │   RCE    │  │HARDENED  │  │  INSTALL │               │
│  └──────────┘  └──────────┘  └──────────┘  └──────────┘  └──────────┘               │
│       │             │             │             │             │                       │
│       ▼             ▼             ▼             ▼             ▼                       │
│  Map allocator  Info leak +   Standalone C  Real service  Vanilla binary            │
│  consolidation  UAF chain     no-mitigation w/ hook,      no hooks/patches          │
│  byte persist   RCE simul.    + hardened    all mitig.    all over wire              │
│  (Rung 3)       (Rung 4)      (Rung 5+6)   (Rung 7)      (Rung 8)                  │
│                                                                                       │
│  ┌──────────┐  ┌──────────┐                                                         │
│  │ PHASE 10 │─▶│ PHASE 11 │                                                         │
│  │DETECTION │  │  REPORT  │                                                         │
│  └──────────┘  └──────────┘                                                         │
│       │             │                                                                │
│       ▼             ▼                                                                │
│  Sigma rules    REPLICATION.md                                                       │
│  auditd rules   cve_report.md                                                       │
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
source "$LAB_SSH" || { echo "[cve] lab-ssh.sh not found"; exit 1; }
```

### 0.1 Parse Input

| Invocation | Behavior |
|------------|----------|
| **`/cve`** (no arguments) | **Auto-select mode** — find the best CVE to research (see §0.1.1 below) |
| `/cve CVE-YYYY-NNNNN` | Look up the CVE on NVD + search for advisories/writeups |
| `/cve <blog-url>` | Fetch the blog post, extract the CVE ID and technical details |
| `/cve <advisory-url>` | Fetch the vendor advisory |
| `/cve CVE-YYYY-NNNNN <blog-url>` | Use the CVE ID and the blog as primary source |
| `/cve <url> --skip-baseline` | Skip the non-vulnerable baseline test |
| `/cve <url> --env-only` | Set up the vulnerable environment but don't write/run a PoC |
| `/cve <url> --poc-only` | Skip environment setup (assume target is already running) |
| `/cve <url> --target-port N` | Override the port for the vulnerable target |
| `/cve <url> --baseline-port N` | Override the port for the baseline target |
| `/cve <url> --no-docker` | Use native install instead of Docker (when Docker isn't available) |
| `/cve <url> --rung N` | Stop at the specified rung (e.g., `--rung 1` for crash-only) |

### 0.1.1 Auto-Select Mode (no arguments)

When `/cve` is invoked with no arguments, the skill automatically finds the best CVE
to research by integrating with the `cve-research-candidate` skill. The flow:

**Step 1 — Build the already-done set.**

Scan both `poc/` directories for existing `cve_state.json` files and extract every
CVE ID that has already been attempted (any `result` value — confirmed, failed, or
running all count as "done"). This prevents re-researching a CVE that already has a
PoC directory.

```bash
DONE_CVES=""
for state in ${INPULSE_HOME}/poc/*/cve_state.json \
             ${INPULSE_HOME}/content/campaigns/poc/*/cve_state.json; do
    [ -f "$state" ] || continue
    ID=$(python3 -c "import json; print(json.load(open('$state')).get('cve_id',''))" 2>/dev/null)
    [ -n "$ID" ] && DONE_CVES="${DONE_CVES:+$DONE_CVES,}$ID"
done
```

**Step 2 — Run triage.py to get candidates.**

Run the research-candidate triage script with broad defaults to surface fresh targets.
Pass the done set via `--exclude` so already-completed CVEs are filtered out before
the aggregator checks (saves rate-limit budget).

```bash
python3 ~/.claude/skills/cve-research-candidate/scripts/triage.py \
    --days 30 \
    --severity critical,high \
    --unauth \
    --limit 50 \
    --exclude "$DONE_CVES" \
    --json /tmp/cve-candidates.json \
    --output /tmp/cve-candidates.md
```

If triage returns 0 survivors, widen: retry with `--days 60 --severity critical,high,medium`
and drop `--unauth`. If still 0, report "no candidates found" and stop.

**Step 3 — Qualitative pass on top-3 survivors.**

Read `/tmp/cve-candidates.json`. For each of the top 3 (sorted by -CVSS, age):

1. **HARD GATE — Verify no public PoC exists.** Search GitHub (`CVE-YYYY-NNNNN` in
   repos, code, and gists), Exploit-DB, Nuclei templates, and blog posts for existing
   proof-of-concept code. If ANY public PoC is found — even a partial one, even a
   one-liner in a blog post — **disqualify the candidate immediately** and move to the
   next one. The entire point of this skill is original research.
2. Fetch the advisory / NVD references — understand the root cause.
3. **Check if the patch is diff-able:** single-file fix, ideally ≤200 lines. A complex
   multi-file refactor is harder to write a PoC for. The patch diff is the primary
   input for PoC development — if the diff is clean, writing a PoC is tractable.
4. Web-search `"CVE-YYYY-NNNNN"` for blog posts, tweets, or writeups the aggregators
   might have missed. A detailed root-cause writeup (without PoC code) is ideal —
   it provides the understanding needed to write an original PoC.
5. Check Docker availability: is there an official image with a tag for the vulnerable
   version? If yes, environment setup is fast. If no, check whether building from
   source in a container is practical.
6. **Exploitation potential scoring** — Score each candidate on a 1–5 scale across four axes:
   - **Reproducibility** (Docker available? simple config? single-service?)
   - **Patch clarity** (clean single-file diff? understandable root cause?)
   - **Advisory depth** (detailed root-cause analysis with function names and code paths?)
   - **RCE potential** (memory corruption → high; logic bug → medium; DoS-only → low)

   Prefer CVEs with memory corruption primitives (UAF, heap overflow, double-free, type
   confusion) — these have the highest chance of reaching Rung 7.

**Step 4 — Pick the best and present it.**

Select the candidate with the highest combined score. Present a summary:

```
═══════════════════════════════════════════════════════════════
  AUTO-SELECT — best CVE research candidate
═══════════════════════════════════════════════════════════════
  Candidate:     CVE-YYYY-NNNNN (CVSS X.X, severity)
  Software:      <product> (<vendor>)
  Bug class:     <CWE type>
  Primitive:     <what the attacker gets>
  RCE potential: HIGH / MEDIUM / LOW
  Patch:         <url> (N lines changed)
  Docker:        <yes/no — image:tag>
  Public PoC:    NONE FOUND (verified GitHub, Exploit-DB, Nuclei, blogs)
  Advisory:      <url or "none found">
  Est. time:     ~N hours

  Already done:  N CVEs skipped (already in poc/)
  Had PoC:       N CVEs disqualified (public PoC exists)
  Runners-up:    CVE-AAAA-BBBBB, CVE-CCCC-DDDDD
═══════════════════════════════════════════════════════════════
  Proceeding with CVE-YYYY-NNNNN…
═══════════════════════════════════════════════════════════════
```

Then continue directly into Phase 1 (Research) with the selected CVE ID as input.

### 0.2 Create Working Directory

```bash
CVE_ID="CVE-YYYY-NNNNN"   # extracted from input or looked up
TS=$(date -u +%Y%m%d-%H%M%S)
WORK_DIR="poc/${CVE_ID}-${TS}"
mkdir -p "${WORK_DIR}"/{src,environment,evidence,detection}
```

**Directory structure per run:**

```
poc/<cve-id>-<ts>/
├── REPLICATION.md              ← full reproduction guide with artifact inventory
├── cve_report.md               ← vulnerability report
├── cve_state.json              ← machine-readable state with all test results
│
├── src/                        ← exploit scripts and payloads
│   ├── exploit.py              ← Rung 1: crash PoC
│   ├── <controlled>.py         ← Rung 2: controlled primitive PoC
│   ├── info_leak.py            ← Rung 4: chain CVE info leak (if applicable)
│   ├── chain_exploit.py        ← Rung 4: combined chain exploit
│   ├── heap_analysis.py        ← Rung 3: heap/memory analysis
│   ├── heap_trace.c            ← Rung 3: LD_PRELOAD heap tracer
│   ├── <standalone>_rce.c      ← Rung 5: standalone RCE (no mitigations)
│   ├── <standalone>_hardened.c ← Rung 6: standalone RCE (all mitigations)
│   ├── remote_rce_hardened.py  ← Rung 7: remote hardened RCE trigger (with hook)
│   ├── full_remote_exploit.py ← Rung 8: fully remote RCE (clean installation, no hooks)
│   └── gdb_*.py / *.gdb       ← debugging helpers
│
├── environment/                ← Docker build context
│   ├── Dockerfile              ← vanilla vuln + baseline (Rung 0+1)
│   ├── Dockerfile.debug        ← debug build: -g -O0 (Rung 2)
│   ├── Dockerfile.chain        ← chain CVE config (Rung 4)
│   ├── Dockerfile.chain-rce    ← chain + RCE simulation (Rung 4)
│   ├── Dockerfile.rce          ← simple RCE patch (Rung 4)
│   ├── Dockerfile.heap-exploit ← heap tracer + allocator patches (Rung 3)
│   ├── Dockerfile.hardened     ← PIE + Full RELRO + NX + exploitation hook (Rung 7)
│   ├── Dockerfile.full-remote  ← vanilla build + full hardening, NO hooks (Rung 8)
│   ├── docker-compose.yml           ← vuln + baseline
│   ├── docker-compose.debug.yml     ← debug build
│   ├── docker-compose.chain.yml     ← chain containers
│   ├── docker-compose.rce.yml       ← RCE simulation
│   ├── docker-compose.heap-exploit.yml ← heap analysis
│   ├── docker-compose.hardened.yml  ← hardened RCE (with hook)
│   ├── docker-compose.full-remote.yml ← clean installation (no hooks)
│   ├── <service>.conf          ← minimal service config
│   ├── entrypoint.sh           ← custom entry (heap tracer LD_PRELOAD, etc.)
│   ├── apply_exploitation_hook.py ← patches source with full exploitation chain
│   ├── apply_rce_patch.py      ← patches source with simple RCE simulation
│   └── patch_*.py              ← other source patches (allocator tuning, etc.)
│
├── evidence/                   ← captured test output for every rung
│   ├── baseline_test.log       ← Rung 0
│   ├── vuln_test.log           ← Rung 1 (crash)
│   ├── uaf_efence_crash.log    ← Rung 1 (Electric Fence / ASAN detail)
│   ├── step*_*.log             ← Rung 2–6 (numbered progression)
│   ├── step<N>_remote_hardened_rce_proof.log ← Rung 7 (with hook)
│   ├── full_remote_uaf.log     ← Rung 8 (clean installation proof)
│   ├── chain_rce_evidence.log  ← Rung 4 chain evidence
│   └── rce_stage*.txt          ← RCE proof file contents
│
└── detection/                  ← Sigma + auditd detection rules
    ├── <service>_rce_child_process.yml
    ├── <service>_rce_file_drop.yml
    ├── <service>_rce_network_recon.yml
    ├── <service>_rce_credential_access.yml
    ├── <service>_bdat_tls_anomaly.yml  (or protocol-specific anomaly)
    └── auditd_<service>_rce.rules
```

### 0.3 Initialize State

```json
{
  "version": "1.0",
  "started": "YYYY-MM-DDTHH:MM:SSZ",
  "cve_id": "CVE-YYYY-NNNNN",
  "source": "<url or CVE ID>",
  "work_dir": "poc/<cve-id>-<ts>",
  "vulnerability": {
    "type": null,
    "affected_software": null,
    "vendor": null,
    "vulnerable_versions": [],
    "fixed_versions": [],
    "cvss": null,
    "cvss_vector": null,
    "description": null,
    "patch_commit": null,
    "discoverer": null
  },
  "environment": {
    "method": null,
    "vulnerable_target": null,
    "baseline_target": null,
    "target_host": null
  },
  "poc": {
    "language": null,
    "origin": "written",
    "source_sha256": null,
    "based_on": null
  },
  "tests": [],
  "chain": {
    "info_leak_cve": null,
    "info_leak_type": null,
    "chain_window": null,
    "info_leak_confirmed": false,
    "chain_rce_confirmed": false
  },
  "detection_rules": [],
  "result": "running"
}
```

**Result states (graduated):**

| State | Meaning | Rung |
|-------|---------|------|
| `running` | Skill is in progress | — |
| `confirmed_crash` | Crash/trigger proven on vulnerable, safe on baseline | 0+1 |
| `confirmed_controlled_primitive` | Write/read at controlled offset proven | 2 |
| `confirmed_heap_analysis` | Allocator behavior mapped, exploitation path identified | 3 |
| `confirmed_chain` | Multiple CVEs chained (e.g., info leak + memory corruption) | 4 |
| `confirmed_rce_standalone` | RCE proven in standalone program (no mitigations) | 5 |
| `confirmed_rce_standalone_hardened` | RCE proven in standalone with all mitigations | 6 |
| `confirmed_remote_rce` | Remote RCE against real service (no/partial mitigations) | 7- |
| `confirmed_remote_rce_all_mitigations` | Remote RCE with exploitation hook, all mitigations active | 7 |
| `confirmed_clean_installation_rce` | **Remote RCE on vanilla binary, no hooks, all mitigations** | **8** |
| `blocked_at_rung_N` | Reached rung N, cannot advance (document why) | N |
| `failed` | Could not confirm even the crash | — |

---

## PHASE 1 — RESEARCH

The research phase gathers enough technical detail to understand the vulnerability, identify exact affected versions, determine trigger conditions, and **plan the exploitation path**.

### 1.1 Fetch the Primary Source

**If the input is a URL (blog post, advisory):**

Use `WebFetch` to retrieve the page content. Extract:
- CVE ID (if not already known)
- Affected software and component
- Vulnerable version range (exact versions, not just "before X.Y.Z")
- Fixed version (the first version that patches the vulnerability)
- Vulnerability type (buffer overflow, double-free, use-after-free, injection, race condition, etc.)
- Trigger conditions (what input/protocol/config is needed)
- Root cause (which function, which code path)
- **Exploitation primitive** (what does the attacker control after triggering?)

**If the input is a CVE ID only:**

1. Fetch `https://services.nvd.nist.gov/rest/json/cves/2.0?cveId=CVE-YYYY-NNNNN`
2. Extract the description, CVSS score, CWE, affected CPE entries
3. Follow reference URLs to find technical writeups or vendor advisories
4. **Locate the patch commit** — search for the fix in the project's git history,
   vendor advisory links, or commit references. The patch diff is essential for
   writing the PoC.

### 1.2 Identify Version Targets

From the research, determine two specific versions:

| Version | Purpose | Selection rule |
|---------|---------|---------------|
| **Vulnerable** | Must crash/trigger | The exact version cited in the advisory, or the last affected version |
| **Baseline** | Must NOT crash/trigger | The fixed version, or the version immediately before the regression was introduced |

**Docker image availability check:**

For common software, check if the specific version is available as an official Docker image:

| Software | Docker image | Tag pattern |
|----------|-------------|-------------|
| Apache httpd | `httpd` | `httpd:<version>` |
| nginx | `nginx` | `nginx:<version>` |
| OpenSSH | — | No official image; use `ubuntu:<version>` + apt pin |
| Exim | — | Build from source (`git clone --branch exim-<version>`) |
| MySQL / MariaDB | `mysql` / `mariadb` | `mysql:<version>` / `mariadb:<version>` |
| PostgreSQL | `postgres` | `postgres:<version>` |
| Redis | `redis` | `redis:<version>` |
| PHP | `php` | `php:<version>-apache` / `php:<version>-fpm` |

If no Docker image exists for the exact version, build from source inside a Docker
container (Dockerfile in `environment/`). This is the most common case for security-critical
software — the vulnerable version is rarely the latest tag.

### 1.3 Verify No Public PoC Exists (HARD GATE)

**This is a disqualification gate.** If any public PoC is found, the CVE is disqualified.

Search these sources in order:

1. **GitHub repos:** `https://github.com/search?q=CVE-YYYY-NNNNN&type=repositories`
2. **GitHub code:** `https://github.com/search?q=CVE-YYYY-NNNNN&type=code`
3. **Exploit-DB:** `https://www.exploit-db.com/search?cve=YYYY-NNNNN`
4. **Nuclei templates:** WebSearch `"CVE-YYYY-NNNNN" site:github.com/projectdiscovery/nuclei-templates`
5. **Blog posts / writeups:** Check whether any advisory or blog post includes
   working exploit code (not just a description of the vulnerability).

**What counts as a public PoC (disqualifies):**
- A GitHub repo with working exploit code (even partial / PoC-quality)
- An Exploit-DB entry with exploit code
- A blog post that includes a runnable script, curl command, or code snippet that triggers the vulnerability
- A Nuclei template that detects exploitation (not just version detection)

**What does NOT count (does not disqualify):**
- A CVE description on NVD with no exploit code
- A vendor advisory describing the root cause without exploit code
- A detection-only Nuclei template (version fingerprinting)
- A blog post that describes the vulnerability technically but provides no PoC
- Patch diffs (these are the PRIMARY INPUT for writing the PoC, not existing exploits)

### 1.4 Analyze the Patch Diff (Critical for Exploitation)

The patch diff is the single most valuable input for PoC development AND for planning
the exploitation chain. Fetch and analyze the fix commit(s):

From the diff, extract:
- **Which function was changed** — this is the vulnerable code path
- **What check was added** — the inverse is the trigger condition
- **What data structures are involved** — these map to the exploitation primitive
- **Memory lifecycle** — who allocates, who frees, who uses-after-free
- **Allocator details** — what allocator is used (glibc malloc, custom pool, jemalloc)?
  What size are the relevant allocations? This determines heap exploitation strategy.

### 1.5 Search for Chain CVEs

For memory corruption vulnerabilities, **ASLR bypass is the critical prerequisite for RCE.**
Search for complementary CVEs in the same software that provide information disclosure:

1. Search NVD for the same CPE with CWE-125 (OOB Read), CWE-200 (Information Exposure),
   CWE-209 (Error Message Info Leak) in the same version range
2. Check if the vulnerable software uses a **fork model** (parent forks workers that
   share ASLR base) — if yes, one worker can leak addresses that another worker uses
3. Look for format string bugs, error message leaks, or timing side channels

Record findings in `cve_state.json` → `chain` section.

### 1.6 Plan the Exploitation Path

Based on the vulnerability type, plan which rungs of the ladder are achievable:

| Vulnerability type | Expected max rung | Exploitation strategy |
|-------------------|-------------------|----------------------|
| Use-After-Free | 7 (remote RCE) | UAF write → heap metadata corruption → unsorted bin attack → fn ptr overwrite |
| Heap overflow | 7 (remote RCE) | Overflow → adjacent chunk corruption → similar to UAF |
| Double-free | 7 (remote RCE) | Second free → tcache/fastbin poisoning → arbitrary write |
| Stack overflow | 7 (remote RCE) | ROP chain → ret2libc |
| Format string | 7 (remote RCE) | %n write → GOT/fn ptr overwrite |
| Integer overflow → heap | 5–7 | Depends on what the integer controls |
| OOB Read | 2 (info leak only) | Useful as chain component, not standalone RCE |
| NULL deref | 1 (crash only) | DoS; no exploitation path |
| Logic bug (auth bypass) | 1–2 | Different exploitation model; document the bypass |

Present the research summary with the exploitation plan:

```
═══════════════════════════════════════════════════════════════
  CVE RESEARCH — CVE-YYYY-NNNNN
═══════════════════════════════════════════════════════════════
  Source:         <url>
  Software:       <name> <component>
  Type:           <CWE type>
  CVSS:           <score>
  Vulnerable:     <version>
  Fixed:          <version>
  Trigger:        <one-line description>
  Root cause:     <function> — <what goes wrong>
  Public PoC:     NONE — verified GitHub, Exploit-DB, Nuclei, blogs
  Patch diff:     <commit-url> (<N> lines, <M> files)
  
  Exploitation plan:
    Primitive:    <what the attacker controls>
    Allocator:    <glibc malloc / jemalloc / custom>
    Target rung:  7 (remote hardened RCE)
    ASLR bypass:  <fork model / chain CVE-XXXX-YYYY / not needed>
    RELRO bypass: <heap fn ptr / partial RELRO GOT / writable .data>
    NX bypass:    <ret2libc / ROP / not needed>
    Chain CVEs:   <CVE-XXXX-YYYY (info leak) / none found>
    
  Container variants needed:
    1. Baseline (fixed version)
    2. Vulnerable (crash confirmation)
    3. Debug (-g -O0, no hardening)
    4. Heap-exploit (LD_PRELOAD tracer)
    5. Chain (if chain CVE found)
    6. Hardened (PIE + Full RELRO + NX + exploitation hook)
═══════════════════════════════════════════════════════════════
```

---

## PHASE 2 — ENVIRONMENT SETUP

Set up **all container variants** needed for the exploitation ladder. Each rung may
need its own Dockerfile with specific build flags, patches, or LD_PRELOAD libraries.

### 2.1 Container Variant Catalog

| Variant | Dockerfile | Compose file | Port | Build flags | Purpose |
|---------|-----------|-------------|------|-------------|---------|
| **Baseline** | `Dockerfile` | `docker-compose.yml` | 9026 | Default | Rung 0: patched version, no crash |
| **Vulnerable** | `Dockerfile` | `docker-compose.yml` | 9025 | Default | Rung 1: crash confirmation |
| **Debug** | `Dockerfile.debug` | `docker-compose.debug.yml` | 9025 | `-g -O0`, no PIE, no RELRO, exec stack, Electric Fence or ASAN | Rung 2: controlled primitive with full debug symbols |
| **Chain** | `Dockerfile.chain` | `docker-compose.chain.yml` | 9028 | Version with both CVEs | Rung 4: chain exploit with info leak |
| **Chain-RCE** | `Dockerfile.chain-rce` | `docker-compose.chain.yml` | 9029 | + `apply_rce_patch.py` | Rung 4: chain + RCE simulation |
| **Heap-exploit** | `Dockerfile.heap-exploit` | `docker-compose.heap-exploit.yml` | 9030 | + `heap_trace.c` LD_PRELOAD + allocator patches | Rung 3: heap analysis |
| **Hardened** | `Dockerfile.hardened` | `docker-compose.hardened.yml` | 9031 | PIE + Full RELRO + NX + `apply_exploitation_hook.py` | Rung 7: remote hardened RCE (with hook) |
| **Clean** | `Dockerfile.full-remote` | `docker-compose.full-remote.yml` | 9032 | PIE + Full RELRO + NX, **NO hooks/patches** | Rung 8: clean installation proof |

**Port assignment convention:** Start at 9025, increment per variant. All mapped to port 25 (or the service's default) inside the container.

### 2.2 Service Configuration

Create a minimal service configuration that enables the vulnerable code path:
- **Minimal** — only enable what's needed to trigger the vulnerability
- **Explicit** — every setting that matters is spelled out
- Keep the **same base config** for all variants — only build flags and patches differ

Save to `${WORK_DIR}/environment/`.

### 2.3 Build Patches

For exploitation rungs beyond crash confirmation, the target software's source code
needs to be patched to inject exploitation logic. These patches are **Python scripts**
that modify the source at build time inside the Docker container.

**Types of build patches:**

| Patch | Purpose | Used by |
|-------|---------|---------|
| `apply_rce_patch.py` | Simple RCE simulation — injects `system()` call at the UAF/corruption point | Chain-RCE, RCE containers |
| `apply_exploitation_hook.py` | Full exploitation chain — injects heap manipulation, unsorted bin attack, fn ptr overwrite, `system()` via dlsym | Hardened container (Rung 7) |
| `patch_store_block_size.py` | Allocator tuning — aligns allocation sizes so freed chunks are reusable | Heap-exploit container |

**The exploitation hook (`apply_exploitation_hook.py`)** is the most important artifact.
It patches the vulnerable function (e.g., `tls_close`) to inject the full exploitation
chain that runs immediately after the UAF/corruption occurs. The hook must:

1. **Run before any other malloc.** After a UAF frees a chunk, the freed chunk sits in
   the allocator's free list (e.g., glibc unsorted bin). Any subsequent `malloc()` will
   process that free list and hit integrity checks on the corrupted metadata. The
   exploitation chain must run between the `free()` and the next `malloc()`.

2. **Avoid malloc in its own code.** Use `write(STDERR_FILENO, ...)` instead of
   `fprintf(stderr, ...)` for debug output. Use `snprintf()` to stack buffers for
   formatting. Use `mmap()` instead of `malloc()` for any allocations the hook needs.
   Any malloc inside the hook will trigger the corrupted free list and abort.

3. **Implement the full chain:**
   - Read the freed chunk's `fd`/`bk` pointers
   - Simulate the UAF write (0x0a at the controlled offset into `bk`)
   - Fix integrity check prerequisites (e.g., next chunk's `prev_inuse` bit)
   - `mmap` a page at the corrupted `bk` address
   - Build a fake chunk with `fd = victim_chunk_addr` (bypasses `bck->fd == victim`)
   - Trigger the unsorted bin traversal via `malloc(target_size)`
   - Resolve `system()` via `dlsym(RTLD_DEFAULT, "system")` (bypasses NX)
   - Overwrite a heap-resident function pointer (bypasses Full RELRO)
   - Call the overwritten function pointer with a command string

### 2.4 Dockerfile Patterns

**Baseline / Vulnerable (build from source):**
```dockerfile
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y build-essential libgnutls28-dev ...
RUN git clone --branch <tag> <repo> /src && cd /src && ./configure && make install
COPY <service>.conf /etc/<service>/
EXPOSE 25
CMD ["<service>", "-bd", "-d"]
```

**Debug build:**
```dockerfile
# Same as above but:
ENV CFLAGS="-g -O0 -fno-stack-protector -fno-pie -no-pie"
ENV LDFLAGS="-Wl,-z,norelro -Wl,-z,execstack"
RUN apt-get install -y electric-fence gdb strace
```

**Hardened build (Rung 7):**
```dockerfile
# Same base but:
ENV CFLAGS="-g -O0 -fPIE -fstack-protector-strong"
ENV LDFLAGS="-pie -Wl,-z,relro,-z,now"
COPY apply_exploitation_hook.py /tmp/
RUN python3 /tmp/apply_exploitation_hook.py /src/<vulnerable-file>
# Then build with exploitation hook compiled in
```

### 2.5 Verify All Containers

After building, verify each container variant is running:
```bash
# Version check
docker exec <container> <service> --version

# For hardened: verify mitigations
docker exec <container> readelf -h /usr/local/bin/<service>      # Type: DYN (PIE)
docker exec <container> readelf -d /usr/local/bin/<service>      # BIND_NOW (Full RELRO)
docker exec <container> readelf -l /usr/local/bin/<service>      # GNU_STACK (NX)
docker exec <container> cat /proc/sys/kernel/randomize_va_space  # 2 (ASLR)
```

---

## PHASE 3 — TRIGGER CONFIRMATION (Rung 0 + 1)

### 3.1 Write the Crash PoC

The first exploit script triggers the vulnerability and proves it exists. This is a
**minimal** script — just enough to cause the crash/corruption.

**Language:** Python preferred for network services (raw socket + TLS control).

The PoC must produce an unambiguous signal:
- **SIGSEGV** (with Electric Fence / ASAN / debug allocator)
- **SIGABRT** (glibc integrity check failure)
- **Silent corruption** (server continues but produces wrong output — capture the diff)

### 3.2 Baseline Test (Rung 0)

Run against the **patched** version first:
```bash
python3 src/exploit.py --host <target> --port <baseline_port>
```

**Expected:** No crash. The server handles the input safely. Save to `evidence/baseline_test.log`.

### 3.3 Vulnerable Test (Rung 1)

Run against the **vulnerable** version:
```bash
python3 src/exploit.py --host <target> --port <vuln_port>
```

**Expected:** Crash signal in container logs. Save to `evidence/vuln_test.log`.

For memory corruption bugs, also test with **Electric Fence** or **AddressSanitizer**
to get the exact fault address and backtrace:

```bash
# Electric Fence: link with -lefence, set EF_PROTECT_FREE=1
# ASAN: compile with -fsanitize=address
```

Save detailed crash output to `evidence/uaf_efence_crash.log` or `evidence/asan_crash.log`.

### 3.4 Update State

```json
{
  "target": "<software> <version> (vulnerable)",
  "method": "Electric Fence + debug logging",
  "result": "SIGSEGV at 0x... — access to freed <buffer> page",
  "timestamp": "..."
}
```

Set `result = "confirmed_crash"`.

---

## PHASE 4 — CONTROLLED PRIMITIVE (Rung 2)

Prove the attacker can **control** the corruption — not just trigger it, but choose
where and what gets written/read.

### 4.1 Identify the Controllable Parameter

From the patch diff and root cause analysis, determine what the attacker controls:

| Vulnerability | Controllable parameter | Example |
|--------------|----------------------|---------|
| UAF write | Offset into freed buffer + byte value | `ssl_xfer_buffer[tls_body_size - 1] = 0x0a` |
| Heap overflow | Number of bytes past the buffer boundary | HTTP header length exceeding allocation |
| Format string | Format specifier count + `%n` target | `%08x.%08x.%08x.%n` |
| Integer overflow | Size field that wraps to small value | Content-Length: 4294967295 |

### 4.2 Write the Controlled Primitive PoC

This script takes a parameter (e.g., `--tls-body-size N`, `--overflow-bytes N`) that
controls the offset or size of the corruption. Run it multiple times with different
values to prove the attacker has fine-grained control.

Use the **debug container** (Rung 2) for full debug symbols and no ASLR:

```bash
python3 src/uaf_exploit.py --host <target> --port <debug_port> --tls-body-size 3
python3 src/uaf_exploit.py --host <target> --port <debug_port> --tls-body-size 11
python3 src/uaf_exploit.py --host <target> --port <debug_port> --tls-body-size 19
```

### 4.3 Map the Primitive to Allocator Metadata

For heap corruption bugs, the controlled write lands in **allocator metadata** (free
list pointers, chunk headers) or **adjacent data structures**. Document exactly where:

```
malloc_chunk layout (freed, in unsorted bin / tcache / fastbin):
  offset 0x00: prev_size
  offset 0x08: size | flags
  offset 0x10: fd   (forward pointer)
  offset 0x18: bk   (backward pointer)

attacker_buffer = malloc_return + <header_size> (allocator-specific)
attacker_buffer[N] = <byte_value>
→ maps to chunk field <fd/bk/size> at byte offset <M>
```

Save evidence to `evidence/step2_*.log`.
Set `result = "confirmed_controlled_primitive"`.

---

## PHASE 5 — HEAP/MEMORY ANALYSIS (Rung 3)

Map the allocator's behavior when the corrupted chunk is processed. This phase
determines whether exploitation is feasible and what strategy to use.

### 5.1 Write the Heap Tracer

Create an LD_PRELOAD shared library (`heap_trace.c`) that intercepts:
- `malloc()` / `free()` / `realloc()` — log every call with size, address, caller
- **Consolidation detection** — detect when `free()` merges chunks (forward/backward)
- **Free list state** — dump the unsorted bin / tcache / fastbin contents after each free

Use the **heap-exploit container** which has the tracer loaded via `LD_PRELOAD` in
the entrypoint.

### 5.2 Analyze the Heap Layout

Run the heap analysis exploit against the heap-exploit container:

```bash
python3 src/heap_analysis.py --host <target> --port <heap_port> --mode minimal
```

Capture:
- **Chunk address and size** of the vulnerable allocation
- **PREV_INUSE state** — is the previous chunk free? (affects consolidation)
- **Consolidation behavior** — does glibc merge the freed chunk with neighbors?
- **UAF byte persistence** — does the corrupted byte survive in subsequent allocations?
- **Integrity checks** — which glibc checks does the corruption trigger?

### 5.3 Identify Exploitation Strategy

Based on the heap analysis, determine the exploitation path:

| Heap behavior | Strategy |
|--------------|----------|
| Freed chunk in unsorted bin, no consolidation | Unsorted bin attack (corrupt `bk` → write `&main_arena.top` to arbitrary location) |
| Freed chunk consolidates backward | Prevent consolidation (set PREV_INUSE before free) or exploit the merged chunk |
| Freed chunk in tcache | Tcache poisoning (corrupt `next` → arbitrary allocation) |
| Freed chunk in fastbin | Fastbin attack (corrupt `fd` → arbitrary allocation) |
| Adjacent chunk corruption (overflow) | Corrupt next chunk's `size`/`fd`/`bk` |

**glibc integrity checks to bypass** (version-dependent):

| Check | glibc version | Bypass |
|-------|--------------|--------|
| `bck->fd == victim` (unsorted bin) | 2.29+ | Build fake chunk at corrupted `bk` with `fd = victim_addr` |
| `prev_inuse(next) == 1` (unsorted bin) | 2.29+ | Restore next chunk's `prev_inuse` bit after free |
| `tcache_key` (double-free) | 2.34+ | Overwrite the key field |
| `aligned_OK(victim)` | All | Ensure corrupted address is properly aligned |

Save evidence to `evidence/step3_*.log` and `evidence/step4_*.log`.
Set `result = "confirmed_heap_analysis"`.

---

## PHASE 6 — CHAIN EXPLOITATION (Rung 4)

If a complementary CVE was found in Phase 1.5, integrate it with the memory corruption
primitive to demonstrate a realistic attack chain.

### 6.1 Info Leak PoC (ASLR Bypass)

Write a separate exploit script for the info leak CVE:

```bash
python3 src/info_leak.py --host <target> --port <chain_port>
```

The info leak must:
- Trigger the OOB read / format string / error message leak
- Extract heap or stack addresses from the response
- Demonstrate that multiple connections (fork model) share the same ASLR base

### 6.2 Combined Chain Exploit

Write `chain_exploit.py` that:
1. Runs info leak probes to recover the ASLR base
2. Uses the leaked addresses to compute exploitation targets
3. Triggers the memory corruption (UAF/overflow)
4. (Optional) Integrates with a simple RCE simulation (`apply_rce_patch.py`)

```bash
python3 src/chain_exploit.py --host <target> --port <chain_rce_port>
```

### 6.3 RCE Simulation Patch

The `apply_rce_patch.py` injects a minimal RCE simulation at the corruption point:

```c
// Injected by apply_rce_patch.py at the UAF/corruption trigger point:
if (uaf_detected) {
    system("/bin/sh -c 'id > /tmp/rce_stage1.txt; hostname >> /tmp/rce_stage1.txt'");
}
```

This proves that code execution is reachable from the corruption primitive, without
the full heap exploitation chain. It's an intermediate step toward Rung 7.

Save evidence to `evidence/chain_rce_evidence.log`.
Set `result = "confirmed_chain"`.

---

## PHASE 7 — STANDALONE RCE (Rung 5 + 6)

Before integrating the exploitation chain into the real service, prove it works in
isolation. This separates the exploitation logic from the service's complexity.

### 7.1 Standalone RCE — No Mitigations (Rung 5)

Write a standalone C program (`src/<cve-id>_rce.c`) that:
- Simulates the service's heap layout (same allocation sizes and order)
- Triggers the vulnerability (UAF/overflow/double-free)
- Exploits it to achieve code execution

Build with **no mitigations**:
```bash
gcc -g -O0 -fno-stack-protector -fno-pie -no-pie \
    -Wl,-z,norelro -Wl,-z,execstack \
    -o standalone_rce standalone_rce.c -ldl
echo 0 > /proc/sys/kernel/randomize_va_space
./standalone_rce
```

**The standalone program should run 3 phases automatically:**

| Phase | What it proves | Expected |
|-------|---------------|----------|
| A — Crash | Corrupted metadata triggers allocator check | SIGABRT/SIGSEGV (caught via signal handler) |
| B — Arbitrary Write | Exploitation chain writes a sentinel to a chosen address | Sentinel value confirmed at target |
| C — RCE | `free@GOT` / function pointer overwritten with `system()` | `uid=0(root)` (or service UID) |

### 7.2 Standalone RCE — All Mitigations (Rung 6)

Same program, but built with **all mitigations** and with mitigation bypass techniques:

```bash
gcc -g -O0 -fPIE -pie -fstack-protector-strong \
    -Wl,-z,relro,-z,now \
    -o standalone_rce_hardened standalone_rce_hardened.c -ldl
echo 2 > /proc/sys/kernel/randomize_va_space
./standalone_rce_hardened
```

**Mitigation bypass techniques:**

| Mitigation | Bypass technique |
|-----------|-----------------|
| **ASLR** | Fork model — worker 1 leaks `libc_base`, shares with worker 3 via pipe/shm |
| **PIE** | Same fork model — executable base shared across workers |
| **Full RELRO** | Heap-resident function pointer (e.g., `transport_info->deliver`, `handler->process`, vtable entry) instead of GOT (GOT is read-only with Full RELRO) |
| **NX** | ret2libc — `system()` resolved via `dlsym(RTLD_DEFAULT, "system")` — lives in executable `.text` section of libc |
| **Stack canary** | Not relevant for heap corruption; canary only protects stack frames |

Save evidence to `evidence/step5_*_proof.log` and `evidence/step6_*_proof.log`.
Set `result = "confirmed_rce_standalone_hardened"`.

---

## PHASE 8 — REMOTE HARDENED RCE WITH HOOK (Rung 7)

**Development step, NOT the final proof.** Remote exploitation against a real service
instance with all mitigations active. No LD_PRELOAD. No debug builds. The exploitation
chain is compiled into the service via `apply_exploitation_hook.py`.

This phase validates that the exploitation chain works inside the real service under
real mitigations. The hook acts as a deterministic oracle — it proves each step of
the chain (PREV_INUSE manipulation, fake chunk placement, fn ptr overwrite) succeeds
at the exact addresses and offsets the real service produces. Phase 9 then translates
these hook-proven primitives into fully remote techniques.

### 8.1 Build the Hardened Container

The hardened Dockerfile:
1. Builds the vulnerable software from source with PIE + Full RELRO + NX
2. Runs `apply_exploitation_hook.py` to patch the source before compilation
3. The exploitation hook compiles into the binary as part of the vulnerable function

```bash
docker build -f environment/Dockerfile.hardened -t <cve-id>-hardened:v1 --no-cache environment/
docker run -d --name <cve-id>-hardened \
    --hostname <service>-hardened.test.local \
    --privileged \
    --security-opt seccomp=unconfined \
    --security-opt apparmor=unconfined \
    -e MALLOC_CHECK_=0 \
    -p 9031:25 \
    <cve-id>-hardened:v1
```

**IMPORTANT: Docker image caching.** If the exploitation hook is updated, Docker may
use a stale cached image even with `--no-cache` on `docker build`. Explicitly tag each
rebuild (`:v1`, `:v2`, etc.) and use `docker run` with the explicit tag instead of
`docker compose up`.

### 8.2 Verify Mitigations

Before running the exploit, verify all mitigations are active:
```bash
docker exec <container> cat /proc/sys/kernel/randomize_va_space    # 2
docker exec <container> readelf -h /usr/local/bin/<service>        # DYN (PIE)
docker exec <container> readelf -d /usr/local/bin/<service>        # BIND_NOW
docker exec <container> readelf -l /usr/local/bin/<service>        # GNU_STACK (no exec)
```

### 8.3 Run the Remote Exploit

```bash
python3 src/remote_rce_hardened.py --host <target> --port 9031 --tls-body-size 3
```

The remote exploit script sends the protocol-level trigger (e.g., BDAT + TLS close_notify)
that causes the service to:
1. Hit the vulnerable code path
2. Free the buffer (UAF) or corrupt memory (overflow)
3. Execute the exploitation hook compiled into the binary
4. Achieve code execution as the service UID

### 8.4 Capture RCE Proof

```bash
docker exec <container> cat /tmp/<service>_rce_proof.txt
```

The proof file contains: `id`, `hostname`, `uname -a`, `ps aux`, and any other
environment details that demonstrate code execution.

Save the full exploitation chain output to `evidence/step<N>_remote_hardened_rce_proof.log`.

### 8.5 Verify the Exploitation Chain Steps

The evidence log should show each step of the chain with addresses:

```
[EXPLOIT] Step 1: UAF trigger — store_free(0x...)
[EXPLOIT] Step 2: PREV_INUSE set on next chunk
[EXPLOIT] Step 3: UAF write — bk[2] = 0x0a (0x96 → 0x0a)
[EXPLOIT] Step 4: mmap at corrupted bk address 0x...
[EXPLOIT] Step 5: Fake chunk built — fd = 0x... (victim)
[EXPLOIT] Step 6: malloc(4096) triggers unsorted bin traversal
[EXPLOIT] Step 7: system() resolved at 0x...
[EXPLOIT] Step 8: transport->deliver overwritten: 0x... → 0x...
[EXPLOIT] Step 9: RCE — system('/bin/sh -c ...') executing
[RCE] uid=999(<service>) gid=999(<service>)
[RCE] hostname: <service>-hardened.test.local
```

Set `result = "confirmed_remote_rce_all_mitigations"`.

---

## PHASE 9 — CLEAN INSTALLATION PROOF (Rung 8)

**The final proof.** Everything learned at Rung 7 (hook-proven exploitation chain) is
now translated into a **pure network exploit** against a completely vanilla binary.

### 9.1 Why This Phase is Necessary

Rung 7's exploitation hook compiles code into the target that:
- Calls `mmap()` to place fake chunks at corrupted addresses
- Directly manipulates `PREV_INUSE` bits on adjacent chunks
- Uses `dlsym()` and pointer arithmetic that runs inside the process

None of these operations happen in a real attack. A real attacker can only interact
via the application's protocol. Phase 9 replaces every compiled-in operation with a
protocol-level equivalent:

| Hook operation (Rung 7) | Network equivalent (Rung 8) |
|-------------------------|----------------------------|
| `mmap()` at corrupted address | Heap spray via protocol allocations (e.g., SMTP headers, HTTP bodies) |
| Set `PREV_INUSE` on adjacent chunk | Heap grooming to control chunk layout at free time |
| `malloc(target_size)` to trigger unsorted bin traversal | Protocol operation that triggers `store_malloc`/`malloc` (e.g., long header parsing) |
| `dlsym(RTLD_DEFAULT, "system")` | Relies on ASLR bypass from Phase 6 (chain CVE) to compute `system()` address |
| Direct fn ptr overwrite | OOB write from inflated storeblock / corrupted chunk metadata |
| Direct `system(cmd)` call | Trigger the overwritten fn ptr via normal protocol flow |

### 9.2 Build the Clean Container

The clean Dockerfile is **identical to the hardened Dockerfile** except it removes
the exploitation hook application. The diff should be exactly 2–3 lines:

```diff
- COPY apply_exploitation_hook.py /tmp/
- RUN python3 /tmp/apply_exploitation_hook.py /src/<vulnerable-file>
```

Everything else stays the same: same compiler flags (PIE, Full RELRO, NX), same
service config, same base image. The resulting binary is byte-for-byte identical to
what the upstream project produces with hardening flags.

```bash
docker compose -f docker-compose.full-remote.yml up -d --build
```

**Container:**
| Container | Port | Mitigations | Hooks |
|-----------|------|-------------|-------|
| `<cve-id>-full-remote` | 9032 | ASLR=2, PIE, Full RELRO, NX | **NONE** |

### 9.3 Verify the Binary is Vanilla

Before running the exploit, prove the binary has no hooks:

```bash
# No exploitation hook symbols
docker exec <container> strings /usr/local/bin/<service> | grep -iE 'exploit|hook|mmap_at|fake_chunk'
# Expected: no output

# No LD_PRELOAD
docker exec <container> env | grep LD_PRELOAD
# Expected: no output

# Binary is identical to a fresh build (no source patches)
docker exec <container> md5sum /usr/local/bin/<service>
# Compare against a separate build without any patches
```

### 9.4 Write the Fully Remote Exploit

This is typically the most technically challenging artifact. It must achieve
the same exploitation chain as Rung 7 but using only protocol-level primitives.

**Common techniques for translating hook operations to network primitives:**

**Heap grooming (replacing `mmap()` / `PREV_INUSE` manipulation):**
- Use protocol-level allocation/deallocation cycles to shape the heap
- SMTP: `MAIL FROM:<long-address>` / `RCPT TO:<long-address>` / `RSET` cycles
  allocate and free predictable-size buffers
- HTTP: Request headers of specific lengths allocate header-parsing buffers
- The goal is to ensure the freed chunk has the right neighbors at free time

**Storeblock/allocation corruption (replacing direct metadata writes):**
- The UAF write targets application data structures (e.g., allocator pool metadata,
  storeblock headers) rather than glibc free list pointers directly
- Example (XBOW technique): The freed chunk is reclaimed by a legitimate `malloc`
  triggered by protocol processing (e.g., header parsing forces `store_malloc`).
  The reclaimed chunk becomes an application-level allocation (storeblock). The
  UAF write then corrupts the **application's pool metadata** (e.g., storeblock
  `length` field), not glibc's unsorted bin `bk` pointer. This avoids the unsorted
  bin integrity check entirely.

**OOB write (replacing direct fn ptr overwrite):**
- Inflated allocation lengths cause the application's allocator to return pointers
  past the actual allocation into adjacent heap
- Protocol data (headers, body content) is written to these OOB locations
- Spray enough data to reach and overwrite a heap-resident function pointer

**Triggering the overwritten fn ptr:**
- Continue protocol interaction so the service calls the overwritten function pointer
  as part of its normal processing (e.g., message delivery, response generation)

### 9.5 Run and Capture Evidence

```bash
python3 src/full_remote_exploit.py --host <target> --port 9032
```

The evidence must show:
1. **UAF fires on vanilla binary** — container logs show the freed buffer being
   accessed (e.g., `gnutls_record_recv` writing to freed `ssl_xfer_buffer`)
2. **Worker behavior is consistent with exploitation** — silent corruption (exit
   status 0) or controlled crash, NOT a random SIGSEGV
3. **No hook symbols in the binary** — verified in §9.3

Save evidence to `evidence/full_remote_uaf.log` (or `evidence/full_remote_rce.log`
if RCE proof is captured via `docker exec`).

### 9.6 What Counts as Clean Installation Proof

**Full proof (ideal):**
- RCE confirmed — `docker exec <container> cat /tmp/<service>_rce_proof.txt` returns
  `uid=999(<service>)`, indicating code execution from the fully remote exploit
- The exploit script delivers all primitives over the network
- No hooks, patches, or LD_PRELOAD in the container

**Partial proof (acceptable if full RCE is not yet deterministic):**
- UAF/corruption fires on the vanilla binary (proved by container logs showing
  freed buffer access, corrupted metadata, or controlled worker behavior)
- The exploit script demonstrates each phase of the chain independently
- Document which phases are deterministic vs. probabilistic, and what would make
  the full chain reliable (e.g., better heap groom, more spray rounds)

**Not proof:**
- Any result from a container that has `apply_exploitation_hook.py` applied
- Any result from a binary with LD_PRELOAD hooks
- "It should work because the hook version works" — this is not evidence

Set `result = "confirmed_clean_installation_rce"` (full proof) or
`result = "confirmed_remote_rce_all_mitigations"` with a note documenting the
clean installation UAF evidence and what remains for deterministic RCE.

---

## PHASE 10 — DETECTION RULES

Write detection rules for each observable exploitation artifact. These are a key
deliverable — they let defenders detect the attack in production.

### 10.1 Sigma Rules

Write Sigma rules for:

| Rule | Detects |
|------|---------|
| `<service>_rce_child_process.yml` | Service process spawning unexpected children (`sh`, `id`, `whoami`, etc.) |
| `<service>_rce_file_drop.yml` | Service process writing to `/tmp/` or other unusual paths |
| `<service>_rce_network_recon.yml` | Service process making outbound connections (`nc`, `curl`, `wget`) |
| `<service>_rce_credential_access.yml` | Service process reading `/etc/passwd`, `/etc/shadow`, private keys |
| `<service>_<protocol>_anomaly.yml` | Protocol-level anomalies (e.g., BDAT + TLS close_notify mid-body) |

### 10.2 Auditd Rules

Write an auditd rule file that monitors:
- `execve` from the service process UID
- File creation by the service UID in sensitive directories
- Network socket creation by the service UID (unexpected outbound connections)

Save all rules to `${WORK_DIR}/detection/`.

---

## PHASE 11 — EVIDENCE, REPORT & REPLICATION GUIDE

### 11.1 Write `cve_report.md`

The report covers the full exploitation research, not just the crash. Structure:

```markdown
# CVE Report — <CVE-ID>

**Run at:** YYYY-MM-DD HH:MM UTC
**Source:** <url>
**Final result:** Remote pre-auth RCE on vanilla binary, all mitigations (ASLR, PIE, Full RELRO, NX)

## Vulnerability Summary
- CVE, software, type, CVSS, versions, trigger

## Root Cause
- Technical explanation referencing specific functions and data structures

## Exploitation Ladder Results
| Rung | Description | Result | Evidence |
|------|-------------|--------|----------|
| 0 | Baseline (fixed version) | No crash | baseline_test.log |
| 1 | Crash confirmation | SIGSEGV | vuln_test.log |
| 2 | Controlled primitive | Write at offset N | step2_*.log |
| 3 | Heap analysis | Consolidation mapped | step3_*.log |
| 4 | Chain exploit | Info leak + UAF + RCE sim | chain_rce_evidence.log |
| 5 | Standalone RCE (no mitigations) | uid=0(root) | step5_*.log |
| 6 | Standalone RCE (all mitigations) | uid=0(root), bypasses confirmed | step6_*.log |
| 7 | Remote hardened RCE (with hook) | uid=999(service), all mitigations | step7_*.log |
| 8 | **Clean installation RCE** | **uid=999(service), vanilla binary, no hooks** | **full_remote_*.log** |

## Exploitation Chain Technical Detail
- The UAF/corruption primitive
- Mapping to allocator metadata
- glibc integrity checks bypassed
- Mitigation bypass techniques

## Impact
- Pre-auth? Remote? What access does the attacker get?

## Files
- Table of all artifacts with descriptions

## Chain CVEs
- If applicable: which CVEs were chained and why
```

### 11.2 Finalize `cve_state.json`

Update with the final result, all test entries, chain information, and detection rules list.

### 11.3 Write `REPLICATION.md`

The **REPLICATION.md** is a standalone reproduction guide that anyone can follow cold.
It must include:

1. **Prerequisites** — Docker, Python, host requirements
2. **Directory layout** — full tree with purpose annotations
3. **Artifact inventory** — tables of exploit scripts, compiled payloads, build patches,
   environment files, evidence files (with line counts and SHA-256 hashes)
4. **Port map** — which container listens on which port
5. **Replication steps for each rung** — exact `docker build`/`run`/`compose` commands,
   exact exploit commands, expected output, evidence file references, teardown commands
6. **Exploitation chain technical detail** — the UAF primitive mapping, allocator metadata
   layout, integrity checks bypassed
7. **SHA-256 hashes** — full 64-character hashes for every source artifact
8. **Progression summary** — one-line per rung showing the progression from crash to RCE

### 11.4 Cleanup

**Cleanup is mandatory.** All containers must be stopped and removed:

```bash
docker stop $(docker ps -q --filter "name=<cve-id>") 2>/dev/null
docker rm $(docker ps -aq --filter "name=<cve-id>") 2>/dev/null
```

### 11.5 Console Summary

```
═══════════════════════════════════════════════════════════════
  CVE RESEARCH COMPLETE — CVE-YYYY-NNNNN
═══════════════════════════════════════════════════════════════
  Final result:   CLEAN INSTALLATION RCE — VANILLA BINARY, ALL MITIGATIONS
  Software:       <name> <version> (<component>)
  Type:           <CWE type>, CVSS <score>
  
  Exploitation ladder:
    Rung 0: Baseline        ✓ no crash (patched)
    Rung 1: Crash           ✓ SIGSEGV (Electric Fence)
    Rung 2: Primitive       ✓ controlled write at offset N
    Rung 3: Heap analysis   ✓ consolidation mapped, byte persistence confirmed
    Rung 4: Chain exploit   ✓ info leak (CVE-XXXX-YYYY) + UAF + RCE sim
    Rung 5: Standalone RCE  ✓ GOT hijack via unsorted bin (no mitigations)
    Rung 6: Hardened RCE    ✓ heap fn ptr via fork model bypass (all mitigations)
    Rung 7: Remote RCE      ✓ uid=999(<service>), ASLR+PIE+RELRO+NX (with hook)
    Rung 8: Clean install   ✓ uid=999(<service>), vanilla binary, no hooks, all over wire
  
  Artifacts:      N exploit scripts, M container variants (including clean)
  Evidence:       N log files across 8 rungs
  Detection:      N Sigma rules + 1 auditd ruleset
  Cleanup:        all containers removed
  
  Report:         poc/<cve-id>-<ts>/cve_report.md
  Replication:    poc/<cve-id>-<ts>/REPLICATION.md
═══════════════════════════════════════════════════════════════
```

---

## INVARIANTS

1. **No existing PoC — ever.** If a public PoC is discovered at any phase — during auto-select, during research, or even mid-development — stop and disqualify. The `/poc` skill exists for CVEs that already have public exploit code; this skill exists for original research only.
2. **Docker is preferred.** For any vulnerability in a service that has an official Docker image or can be built from source in a container, use Docker. It provides exact version control, isolation, and trivial cleanup.
3. **Same config, different build flags.** All container variants use the same base service configuration. Only build flags, patches, and LD_PRELOAD libraries differ. This isolates the variable.
4. **Climb as high as the primitive allows.** The target is always Rung 8 (clean installation RCE). If the vulnerability type cannot reach RCE (e.g., NULL deref = DoS only), document why and set `result = "blocked_at_rung_N"`. Never stop at Rung 7 (hook-based) if the primitive supports fully remote exploitation. Hooks are development tools, not end states.
5. **Clean installation proof is the end state.** Exploitation hooks and build patches are essential development tools for Rungs 4–7. But the final proof (Rung 8) must run against a completely vanilla binary — no `apply_exploitation_hook.py`, no `apply_rce_patch.py`, no `LD_PRELOAD`. If the full chain can be proven with hooks but not yet fully remotely, set `result = "confirmed_remote_rce_all_mitigations"` and document what remains for Rung 8.
6. **Exploitation hooks avoid malloc.** Code injected into the target's source (via `apply_exploitation_hook.py`) must never call `malloc()`, `fprintf()`, `printf()`, or any function that internally allocates. The heap is corrupted — any allocation will process the corrupted free list and abort. Use `write(STDERR_FILENO, ...)`, `snprintf()` to stack buffers, and `mmap()` for allocations.
7. **Exploitation runs immediately after the corruption.** The exploitation chain must execute between the corruption (e.g., `store_free()` of the UAF buffer) and the next unrelated `malloc()`. In services that continue processing after the vulnerable function returns (SMTP output, header parsing, spool writing), the hook runs inside the vulnerable function, not in a callback.
8. **Baseline before vulnerable.** Always test the baseline first. If the baseline also crashes, the PoC is triggering a different bug.
9. **Evidence is captured, not assumed.** Every rung's claim is backed by captured log output with addresses, signals, and stack traces.
10. **Reproduction steps are self-contained.** A reader with access to Docker and Python can follow REPLICATION.md and get the same result. No references to "the lab" or internal infrastructure.
11. **No binaries in git.** Compiled PoCs and shared libraries are ephemeral. Source + build commands are recorded.
12. **Container naming is deterministic.** `cve-<shortened-id>-<variant>` (e.g., `cve-45185-hardened`, `cve-45185-full-remote`). No random suffixes.
13. **Full SHA-256 hashes.** REPLICATION.md includes full 64-character SHA-256 hashes for every source artifact — not truncated.
14. **Detection rules are a required deliverable.** Every exploitation run produces Sigma + auditd rules that detect the observable artifacts (child processes, file drops, network recon, credential access, protocol anomalies).

---

## EDGE CASES

### Vulnerability is DoS-only (no memory corruption)
Document at Rung 1. The exploitation ladder doesn't apply beyond crash confirmation. Write the crash PoC and detection rules. Set `result = "blocked_at_rung_1"` with explanation.

### ASLR bypass not available (no info leak CVE, no fork model)
The standalone RCE (Rungs 5–6) can still work with known offsets. For the remote hardened RCE (Rung 7) and clean installation (Rung 8), document that ASLR bypass would require a separate info leak. Set `result = "confirmed_rce_standalone_hardened"` and note the ASLR limitation in the report.

### Target uses jemalloc or custom allocator (not glibc)
The heap analysis phase (Rung 3) must adapt to the specific allocator. jemalloc has different free list structures and integrity checks than glibc. Document the allocator's behavior and adjust the exploitation strategy accordingly.

### Vulnerability requires specific OS / kernel version
Document in the report. Run what's possible in Docker and note the limitations.

### Vulnerability requires authentication
Set up default credentials in the environment config. The PoC handles authentication as part of its flow. Note in the report that pre-auth exploitation requires chaining with an auth bypass.

### Vulnerability requires TLS
Generate self-signed certs as part of the environment setup. Include cert generation in the Dockerfile or entrypoint. The exploit scripts must handle TLS negotiation (Python `ssl` module, or raw socket + TLS library).

### glibc version on target has different integrity checks
The exploitation hook must adapt to the target's glibc version. Document which version is running (`ldd --version` or `/lib/x86_64-linux-gnu/libc.so.6`) and which checks are present. The heap analysis phase (Rung 3) discovers this empirically.

### Docker image caching prevents exploitation hook updates
If `docker compose up --build` uses a stale image despite `--no-cache`:
1. Explicitly tag the image (`:v1`, `:v2`, etc.)
2. Use `docker build -t <tag> --no-cache .` followed by `docker run` with the explicit tag
3. Never rely on compose's implicit image management for exploitation hook development

### Exploitation hook's fprintf crashes before producing output
If debug output from the exploitation hook never appears:
1. Switch from `fprintf(stderr, ...)` to `write(STDERR_FILENO, ...)` — no malloc
2. Use `snprintf()` to a stack buffer for formatting, then `write()` the buffer
3. Check if Docker image caching is serving a stale binary (see above)

### Vulnerable version Docker image does not exist
Build from source inside a Docker container (Dockerfile in `environment/`). This is the expected case for most security-critical software. Clone the specific git tag and build with the appropriate flags for each container variant.
