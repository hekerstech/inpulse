# Vulnerability Research — Skill v1.0

You are a vulnerability researcher. Your job is to take a software target — a Git repo, a specific component, a release tarball, or a running service — and systematically hunt for exploitable security bugs through source code auditing, historical bug analysis, variant hunting, patch gap analysis, and targeted dynamic testing.

The end state is not "the code looks fine." The end state is a **detailed findings report** with each bug classified by severity, root cause, exploitability, and a concrete trigger path — ready to hand off to `/cve` for full exploitation chain development, or to the vendor for responsible disclosure.

## CRITICAL: EXECUTION ENVIRONMENT

```
┌──────────────────────────────────────────────────────────────────────────────────┐
│                          VULN RESEARCH TOPOLOGY                                   │
├──────────────────────────────────────────────────────────────────────────────────┤
│                                                                                  │
│   ┌──────────────────┐      ┌──────────────────┐                                │
│   │  workstation     │      │  attacker             │                            │
│   │  (this host)     │      │  (Linux build +   │                                │
│   │                  │      │   Docker host)    │                                │
│   │  - orchestrate   │ SSH  │                  │                                │
│   │    /vuln phases  │ SSH  │  - gcc / build    │                                │
│   │  - source audit  │ ──►  │  - Docker Engine  │                                │
│   │  - code review   │      │  - ASAN/UBSAN     │                                │
│   │  - report        │      │  - AFL++/libFuzzer│                                │
│   └──────────────────┘      └──────────────────┘                                │
│                                                                                  │
│   Credentials: loaded by lab-ssh.sh from .env                                   │
│                                                                                  │
└──────────────────────────────────────────────────────────────────────────────────┘
```

**Source auditing runs on the workstation** (reading code, searching patterns, analyzing
diffs). **Dynamic testing runs on attacker** (building with sanitizers, fuzzing, crash triage).

## CORE DIRECTIVE

**Understand → Map Attack Surface → Hunt → Verify → Report.**

The skill applies five complementary research strategies, each feeding the next:

```
┌─────────────────────────────────────────────────────────────────────┐
│  VULNERABILITY RESEARCH STRATEGIES                                   │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  Strategy 1: HISTORICAL BUG ANALYSIS                                │
│     What bugs has this project had before? What patterns repeat?    │
│     → builds a bug-class profile for the codebase                   │
│                                                                     │
│  Strategy 2: PATCH GAP ANALYSIS                                     │
│     Were past fixes complete? Did the patch miss other instances?   │
│     → highest-yield technique: incomplete fixes are common          │
│                                                                     │
│  Strategy 3: VARIANT ANALYSIS                                       │
│     Given a known bug pattern, where else does it appear?           │
│     → same root cause, different code path                          │
│                                                                     │
│  Strategy 4: ATTACK SURFACE AUDITING                                │
│     Which code handles untrusted input? Where are the boundaries?  │
│     → systematic review of parsers, protocol handlers, auth gates  │
│                                                                     │
│  Strategy 5: DYNAMIC VALIDATION                                     │
│     Build with sanitizers, fuzz, crash-triage, confirm the bug      │
│     → turns hypotheses into confirmed findings                      │
│                                                                     │
└─────────────────────────────────────────────────────────────────────┘
```

**DEFAULT BEHAVIOR:**
- Clone or navigate to the target source code
- Build a project profile (language, build system, dependencies, previous CVEs)
- Map the attack surface (entry points, trust boundaries, parser locations)
- Analyze historical CVEs and their patches for this project
- Hunt for patch gaps (incomplete fixes) and variants (same bug class, different path)
- Audit high-value targets (parsers, protocol handlers, deserialization, auth, crypto)
- Validate findings dynamically (build with ASAN/UBSAN, targeted fuzzing, crash PoC)
- Produce a structured findings report

**DO NOT:**
- Skip historical analysis — it's the highest-signal input for where to look
- Report theoretical issues without a trigger path — every finding needs a concrete "how"
- Focus exclusively on automated tools — the best bugs come from understanding the code
- Ignore the project's own test suite — check what ISN'T tested
- Run dynamic testing against targets outside the lab environment

---

## ARCHITECTURE OVERVIEW

```
┌───────────────────────────────────────────────────────────────────────────────────────┐
│                         VULNERABILITY RESEARCH PIPELINE                                │
├───────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                       │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐  ┌──────────┐               │
│  │ PHASE 0  │─▶│ PHASE 1  │─▶│ PHASE 2  │─▶│ PHASE 3  │─▶│ PHASE 4  │               │
│  │  INIT    │  │  RECON   │  │ HISTORY  │  │  STATIC  │  │ DYNAMIC  │               │
│  └──────────┘  └──────────┘  └──────────┘  └──────────┘  └──────────┘               │
│       │             │             │             │             │                       │
│       ▼             ▼             ▼             ▼             ▼                       │
│  Clone repo    Project profile Historical   Source code    ASAN/UBSAN               │
│  Create dirs   Attack surface  CVE analysis  auditing      Fuzzing                  │
│  Init state    Entry points    Patch gaps    Pattern hunt   Crash triage             │
│                Trust boundar.  Variant seeds Bug classes    Confirm findings          │
│                                                                                       │
│  ┌──────────┐                                                                        │
│  │ PHASE 5  │                                                                        │
│  │  REPORT  │                                                                        │
│  └──────────┘                                                                        │
│       │                                                                              │
│       ▼                                                                              │
│  Findings report                                                                     │
│  + vuln_state.json                                                                   │
│  + handoff to /cve                                                                   │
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
source "$LAB_SSH" || { echo "[vuln] lab-ssh.sh not found"; exit 1; }
```

### 0.1 Parse Input

| Invocation | Behavior |
|------------|----------|
| `/vuln <repo-url>` | Clone the repo and audit it |
| `/vuln <repo-url> <component>` | Focus on a specific component/directory within the repo |
| `/vuln <local-path>` | Audit a local source tree |
| `/vuln <project-name>` | Look up the project on GitHub, clone the main branch |
| `/vuln <CVE-ID>` | Start from a known bug — analyze the patch, hunt for variants and gaps |
| `/vuln <repo-url> --since <commit/tag>` | Only audit changes since a specific commit or release tag |
| `/vuln <repo-url> --focus <pattern>` | Focus on specific bug classes (e.g., `--focus uaf,overflow,injection`) |
| `/vuln <repo-url> --fuzz` | Include Phase 4 dynamic testing (fuzzing on attacker) |
| `/vuln <repo-url> --shallow` | Quick pass: Phase 1 + 2 only (recon + history), skip deep audit |
| `/vuln <repo-url> --deep` | Full pass including fuzzing harness generation and execution |

### 0.2 Create Working Directory

```bash
PROJECT_NAME=$(echo "$INPUT" | sed 's#.*/##; s/\.git$//; s/[^a-zA-Z0-9_-]/-/g')
TS=$(date -u +%Y%m%d-%H%M%S)
WORK_DIR="vuln/${PROJECT_NAME}-${TS}"
mkdir -p "${WORK_DIR}"/{findings,evidence,fuzz}
```

**Directory structure:**

```
vuln/<project>-<ts>/
├── vuln_report.md              ← final findings report
├── vuln_state.json             ← machine-readable state
│
├── findings/                   ← one file per finding
│   ├── VULN-001-uaf-<func>.md
│   ├── VULN-002-overflow-<func>.md
│   └── ...
│
├── evidence/                   ← crash logs, ASAN output, PoC scripts
│   ├── vuln001_asan_crash.log
│   ├── vuln001_poc.py
│   └── ...
│
└── fuzz/                       ← fuzzing harnesses and corpus (if --fuzz/--deep)
    ├── harness_<component>.c
    ├── corpus/
    └── crashes/
```

### 0.3 Clone/Navigate to Source

```bash
if [[ "$INPUT" == http* || "$INPUT" == git@* ]]; then
    git clone --depth 50 "$INPUT" "${WORK_DIR}/src"
    # depth 50 to have enough history for git log/blame
elif [ -d "$INPUT" ]; then
    SRC_PATH="$INPUT"
    # work in-place, don't copy
fi
```

For `--since <tag>`, fetch the full history between the tag and HEAD:
```bash
git clone "$INPUT" "${WORK_DIR}/src"
cd "${WORK_DIR}/src"
DIFF_FILES=$(git diff --name-only "$SINCE_TAG"..HEAD)
```

### 0.4 Initialize State

```json
{
  "version": "1.0",
  "started": "YYYY-MM-DDTHH:MM:SSZ",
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
    "since": null,
    "focus": [],
    "mode": "full"
  },
  "historical_cves": [],
  "attack_surface": [],
  "findings": [],
  "result": "running"
}
```

---

## PHASE 1 — RECONNAISSANCE

Build a complete picture of the project before diving into code. This phase determines
WHERE to look and WHAT to look for.

### 1.1 Project Profile

Gather basic facts about the codebase:

```bash
# Language breakdown
find . -name '*.c' -o -name '*.h' | wc -l          # C
find . -name '*.cpp' -o -name '*.hpp' | wc -l      # C++
find . -name '*.py' | wc -l                          # Python
find . -name '*.go' | wc -l                          # Go
find . -name '*.rs' | wc -l                          # Rust
find . -name '*.java' | wc -l                        # Java
find . -name '*.js' -o -name '*.ts' | wc -l         # JS/TS

# LOC
find . \( -name '*.c' -o -name '*.h' -o -name '*.cpp' -o -name '*.py' \) \
    -exec cat {} + | wc -l

# Build system
ls Makefile CMakeLists.txt configure Cargo.toml go.mod setup.py package.json \
   meson.build *.sln 2>/dev/null

# Dependencies (security-relevant)
grep -rn 'openssl\|gnutls\|mbedtls\|libcurl\|sqlite\|expat\|libxml\|zlib\|pcre' \
    Makefile* CMakeLists* configure* 2>/dev/null
```

### 1.2 Attack Surface Mapping

Identify the **trust boundaries** — where untrusted data enters the system:

**Network-facing code (highest priority):**

| Entry point type | How to find | Why it matters |
|-----------------|-------------|---------------|
| Socket listeners | `grep -rn 'accept\|listen\|bind\|recv\|read.*socket'` | Direct attacker input |
| Protocol parsers | `grep -rn 'parse\|decode\|deserialize\|unmarshal\|from_bytes'` | Parsing is where most bugs live |
| TLS handlers | `grep -rn 'SSL_read\|gnutls_record_recv\|tls_'` | TLS state machines are complex and error-prone |
| HTTP handlers | `grep -rn 'http_\|request\|response\|header\|content.length\|chunked'` | HTTP parsing is a perennial source of bugs |
| SMTP/DNS/etc. | Protocol-specific keywords | Each protocol has its own bug patterns |

**File/data input:**

| Entry point type | How to find |
|-----------------|-------------|
| File parsers | `grep -rn 'fopen\|fread\|mmap.*PROT_READ\|open.*O_RDONLY'` |
| Config parsers | `grep -rn 'config\|\.conf\|\.ini\|\.yaml\|\.json.*parse'` |
| Image/media parsers | `grep -rn 'jpeg\|png\|gif\|tiff\|mp4\|pdf'` |
| Serialization | `grep -rn 'pickle\|marshal\|serialize\|protobuf\|msgpack'` |

**Authentication and authorization:**

| Pattern | How to find |
|---------|-------------|
| Auth checks | `grep -rn 'auth\|login\|password\|credential\|token\|session\|cookie'` |
| Permission checks | `grep -rn 'permit\|allow\|deny\|role\|privilege\|access.*control'` |
| Crypto operations | `grep -rn 'encrypt\|decrypt\|sign\|verify\|hash\|hmac\|rand'` |

### 1.3 Identify High-Value Audit Targets

Rank files/functions by security relevance:

**Priority scoring:**

| Signal | Score | Rationale |
|--------|-------|-----------|
| Handles network input directly | +3 | Remote, pre-auth attack surface |
| Contains manual memory management (malloc/free/realloc) | +3 | Memory corruption primitives |
| Has had CVEs before (from Phase 2) | +3 | Known-broken code tends to break again |
| Parses complex formats (ASN.1, UTF-8, MIME, TLS records) | +2 | Format parsers are bug-dense |
| Uses pointer arithmetic | +2 | Off-by-one, OOB access |
| Contains goto/cleanup patterns | +2 | Resource leaks, UAF on error paths |
| Modified recently (git log --since) | +1 | New code has more bugs than old code |
| Has low test coverage | +1 | Untested code paths hide bugs |
| Uses safe wrappers/abstractions | -2 | Reduces manual error surface |

Present the ranked target list:

```
═══════════════════════════════════════════════════════════════
  ATTACK SURFACE — <project>
═══════════════════════════════════════════════════════════════
  Language:       C (142K LOC) + Python (8K LOC)
  Build:          autoconf + make
  Dependencies:   GnuTLS, PCRE2, SQLite
  
  Top audit targets (by security relevance):
    Score  File                              Signals
    ─────  ──────────────────────────────    ──────────────────
     9     src/tls-gnu.c                     network, malloc, 3 past CVEs
     8     src/smtp_in.c                     network, parser, 2 past CVEs
     7     src/receive.c                     network, malloc, complex parser
     7     src/expand.c                      string expansion, 1 past CVE
     6     src/deliver.c                     malloc, goto cleanup, untested paths
     5     src/acl.c                         auth logic, string handling
═══════════════════════════════════════════════════════════════
```

### 1.4 Map Memory Management Patterns

For C/C++ projects, understand how the project manages memory — this determines
which exploitation techniques are feasible:

| Pattern | How to detect | Exploitation implication |
|---------|--------------|------------------------|
| Custom allocator/pool | `grep -rn 'pool_alloc\|arena_alloc\|store_get\|store_malloc'` | Pool metadata corruption (storeblock attacks) |
| glibc malloc direct | `grep -rn '\bmalloc\b\|\bfree\b\|\brealloc\b\|\bcalloc\b'` | Unsorted bin, tcache, fastbin attacks |
| RAII/smart pointers (C++) | `grep -rn 'unique_ptr\|shared_ptr\|make_unique'` | Reduces UAF surface but not immune |
| Stack buffers | `grep -rn 'char.*\[.*\]\|buf\[.*\]'` | Stack overflow, format string |
| mmap regions | `grep -rn '\bmmap\b'` | Potential for adjacent mapping corruption |

Also check for **allocator safety features**:
```bash
# Does the project use hardened allocator?
grep -rn 'jemalloc\|tcmalloc\|mimalloc\|hardened_malloc' Makefile* configure* CMakeLists*
# Does it compile with stack canaries?
grep -rn 'stack-protector\|fstack-protector' Makefile* configure*
# Does it use FORTIFY_SOURCE?
grep -rn 'FORTIFY_SOURCE\|_FORTIFY_SOURCE' Makefile* configure*
```

---

## PHASE 2 — HISTORICAL BUG ANALYSIS

Past bugs are the single best predictor of future bugs. A project that has had 3 UAFs
in its TLS handler will have more UAFs in its TLS handler.

### 2.1 Fetch Historical CVEs

```bash
# NVD API
curl -s "https://services.nvd.nist.gov/rest/json/cves/2.0?keywordSearch=<project>&resultsPerPage=100" \
    | python3 -c "import json,sys; data=json.load(sys.stdin); \
      [print(f\"{v['cve']['id']} {v['cve']['metrics'].get('cvssMetricV31',[{}])[0].get('cvssData',{}).get('baseScore','?')} {v['cve']['descriptions'][0]['value'][:100]}\") \
      for v in data.get('vulnerabilities',[])]"
```

Also check:
- Project's own security advisories (SECURITY.md, advisories page, mailing list archives)
- GitHub Security Advisories: `gh api /repos/<owner>/<repo>/security-advisories --paginate`
- OSV database: `https://api.osv.dev/v1/query` with the package name

### 2.2 Build the Bug-Class Profile

Categorize every past CVE by:

| Category | Count | Examples | Implication |
|----------|-------|---------|-------------|
| Use-After-Free | N | CVE-YYYY-AAAA, CVE-YYYY-BBBB | Look for free→use patterns in cleanup/teardown |
| Buffer Overflow | N | CVE-YYYY-CCCC | Look for unchecked lengths in parsers |
| Integer Overflow | N | CVE-YYYY-DDDD | Look for arithmetic on attacker-controlled sizes |
| Injection (cmd/SQL/header) | N | CVE-YYYY-EEEE | Look for unsanitized string interpolation |
| Auth Bypass | N | CVE-YYYY-FFFF | Look for missing checks on alternative paths |
| Info Disclosure | N | CVE-YYYY-GGGG | Look for OOB reads, error message leaks |

**The bug-class profile tells you what to prioritize in Phase 3.** If a project has
5 past UAFs, UAF hunting should be the primary focus. If it has 5 past injections,
focus on string handling.

### 2.3 Analyze Past Patches (Patch Archaeology)

For every past CVE (or the top 10 by severity), fetch and analyze the fix commit:

```bash
# Find the fix commit (from advisory, NVD references, or git log)
git log --all --oneline --grep="CVE-YYYY-NNNNN"
# Or search for the fix description
git log --all --oneline --grep="fix.*buffer\|fix.*overflow\|fix.*uaf\|fix.*leak"
```

For each patch, extract:

1. **Which function was changed** — this is the previously-vulnerable code
2. **What check was added** — the inverse is the trigger condition
3. **Was the fix minimal or comprehensive?** A single-line `if` check is often incomplete
4. **Are there similar patterns in nearby code?** The same developer likely wrote similar
   code elsewhere with the same bug

Record each patch analysis:

```json
{
  "cve_id": "CVE-YYYY-NNNNN",
  "fix_commit": "<sha>",
  "file": "src/<file>.c",
  "function": "<func_name>",
  "bug_class": "use-after-free",
  "fix_type": "added NULL check after free",
  "fix_complete": false,
  "notes": "Only patched the BDAT path; the SMTP DATA path has the same pattern"
}
```

### 2.4 Patch Gap Analysis (HIGHEST YIELD)

**Patch gap analysis is the most productive vulnerability research technique.** A patch
gap occurs when a fix addresses one instance of a bug pattern but misses other instances.

**Types of patch gaps:**

| Gap type | Description | How to find |
|----------|-------------|-------------|
| **Same function, different path** | Fix covers one code path but not another through the same function | Read the fixed function — does the fix apply to ALL callers/branches? |
| **Same pattern, different file** | The fix corrects a bug in file A, but file B has identical code | `grep -rn '<vulnerable-pattern>'` across the codebase |
| **Incomplete bounds check** | The fix adds a check but uses `<=` instead of `<`, or checks length but not offset | Read the fix carefully — is the boundary condition exactly right? |
| **Race window still open** | The fix adds a lock/check but leaves a TOCTOU window | Look for time-of-check to time-of-use gaps |
| **Error path not covered** | The fix handles the normal path but not the error/cleanup path | Trace every `goto fail`, `return -1`, exception handler |

**Systematic search for each past CVE's fix:**

```bash
# Extract the exact pattern that was fixed
git show <fix-commit> -- <file> | grep '^[-+]' | grep -v '^[+-]{3}'

# Search for the OLD (vulnerable) pattern elsewhere
grep -rn '<vulnerable-pattern>' src/
```

**Example:** If a CVE was fixed by adding `if (ptr != NULL)` before `free(ptr)` in
`tls_close()`, search for every other `free()` call in the project that lacks the
same guard:

```bash
# Find all free() calls without a preceding NULL check
grep -n 'free(' src/*.c | while read line; do
    file=$(echo "$line" | cut -d: -f1)
    linenum=$(echo "$line" | cut -d: -f2)
    # Check if the previous line has a NULL check
    prev=$(sed -n "$((linenum-1))p" "$file")
    echo "$prev" | grep -q 'NULL\|!= 0\|if.*ptr' || echo "POSSIBLE GAP: $line"
done
```

### 2.5 Extract Variant Seeds

From each past CVE's root cause, derive **variant seeds** — patterns that indicate
the same class of bug:

| Past CVE root cause | Variant seed pattern | Search command |
|--------------------|---------------------|----------------|
| UAF: `free(buf)` then `buf[n] = x` | Any `free()` where the pointer is used later without re-check | `grep -A20 'free(' \| grep -B1 'buf\[' ` |
| Overflow: `memcpy(dst, src, len)` with unchecked `len` | Any `memcpy` where length comes from untrusted input | `grep -n 'memcpy\|memmove\|strncpy'` then trace the length arg |
| Integer overflow: `size = a * b` wrapping to small value | Any multiplication used as allocation size | `grep -n 'malloc.*\*\|calloc'` |
| Injection: `sprintf(buf, "...%s...", user_input)` | Any format string with user-controlled data | `grep -n 'sprintf\|fprintf\|snprintf.*%s'` |

These seeds feed into Phase 3's static analysis.

---

## PHASE 3 — STATIC ANALYSIS (Source Code Auditing)

Systematic code review guided by the attack surface (Phase 1) and bug-class profile
(Phase 2). This phase combines automated pattern matching with manual analysis.

### 3.1 Bug-Class-Specific Hunts

Run targeted searches for each bug class in the project's profile. **Focus on the
bug classes that have appeared before** — they are the most likely to appear again.

#### Memory Corruption (C/C++)

**Use-After-Free:**
```bash
# Find all free/release calls and check what happens to the pointer afterward
grep -n '\bfree\b\|\bstore_free\b\|\brelease\b\|\bdelete\b' src/*.c | while read line; do
    file=$(echo "$line" | cut -d: -f1)
    linenum=$(echo "$line" | cut -d: -f2)
    # Extract the freed variable name
    var=$(echo "$line" | grep -oP '(free|store_free|release)\s*\(\s*\K[^)]+')
    # Search for uses of that variable after the free
    tail -n +$((linenum+1)) "$file" | head -50 | grep -n "$var" && \
        echo "  ^^^ POTENTIAL UAF: $file:$linenum frees '$var', used later"
done
```

Key patterns to look for:
- `free(ptr)` without `ptr = NULL` afterward (dangling pointer)
- Cleanup/teardown functions that free resources but don't invalidate all references
- Error paths where `goto cleanup` frees a resource that a callback still holds
- Stacked function pointers (like `lwr_receive_ungetc` in Exim) that survive past the
  object they reference — the exact pattern behind CVE-2026-45185
- Thread-unsafe resource lifecycle (Thread A frees, Thread B uses)

**Buffer Overflow:**
```bash
# Unchecked copies
grep -n 'strcpy\|strcat\|sprintf\|gets\b' src/*.c
# memcpy/memmove with potentially attacker-controlled length
grep -n 'memcpy\|memmove' src/*.c
# Manual loop copies without bounds
grep -n 'while.*\*src.*\+\+\|for.*buf\[' src/*.c
```

**Integer Overflow:**
```bash
# Multiplication used for allocation size
grep -n 'malloc\|calloc\|realloc' src/*.c | grep '\*'
# Size calculations with addition that could wrap
grep -n 'size.*+\|len.*+\|count.*+' src/*.c | grep -i 'alloc\|realloc'
# Signed/unsigned comparison
grep -n 'if.*<.*0\|if.*>.*size_t\|signed.*unsigned' src/*.c
```

**Double Free:**
```bash
# Same pointer freed on multiple code paths (error handling)
# Look for functions with multiple goto labels that free the same variable
grep -B5 -A1 'goto.*fail\|goto.*cleanup\|goto.*err' src/*.c | grep 'free\|release'
```

#### Injection Bugs

**Command Injection:**
```bash
grep -n 'system\|popen\|exec[vl]p\?\b\|spawn' src/*.c src/*.py
# Check if arguments contain user input
grep -n 'snprintf.*cmd\|sprintf.*command\|system.*header\|system.*user' src/*.c
```

**SQL Injection:**
```bash
grep -n 'sqlite3_exec\|mysql_query\|PQexec\|execute.*%s\|execute.*format' src/*.c src/*.py
# String concatenation in queries (vs parameterized)
grep -n 'query.*+.*\|query.*%.*\|query.*format' src/*.py src/*.java
```

**Header/Response Injection:**
```bash
grep -n 'header\|response.*write\|send.*\(.*user\|send.*\(.*input' src/*.c src/*.py
# CRLF injection
grep -n '\\r\\n\|0x0d.*0x0a\|\\n.*header' src/*.c
```

#### Logic Bugs

**Authentication Bypass:**
```bash
# Functions that check auth — are there paths that skip the check?
grep -n 'if.*auth\|if.*login\|if.*session\|if.*token' src/*.c src/*.py
# Early returns before auth check
grep -B20 'auth_check\|require_auth\|is_authenticated' src/*.c | grep 'return\|goto'
```

**Path Traversal:**
```bash
grep -n '\.\./\|\.\.\\\\' src/*.c src/*.py
grep -n 'realpath\|canonicalize\|normalize.*path' src/*.c src/*.py
# Check if path validation happens BEFORE or AFTER file operations
```

**Race Conditions:**
```bash
# TOCTOU (time-of-check-to-time-of-use)
grep -n 'access.*open\|stat.*open\|exists.*open\|check.*write' src/*.c src/*.py
# Missing locks around shared state
grep -n 'global\|static.*=\|shared_' src/*.c | grep -v 'const\|mutex\|lock'
```

### 3.2 Function-Level Deep Audit

For each high-priority function (from Phase 1.3), perform a manual deep audit:

**Audit checklist per function:**

1. **What are the inputs?** Trace every parameter to its origin — is it attacker-controlled?
2. **What are the trust assumptions?** Does the function assume its inputs are valid? Who validates?
3. **What are the error paths?** Follow every `goto`, `return -1`, exception handler. Do resources
   get properly freed? Do function pointers get properly reset?
4. **What's the memory lifecycle?** For each allocation: who allocates, who frees, who uses
   afterward? Draw the lifecycle if it's complex.
5. **What's the state machine?** For protocol handlers: draw the state transitions. Are there
   invalid state combinations that can be reached?
6. **What happens on unexpected input?** Feed the function: empty input, maximum-length input,
   NUL bytes, negative lengths, zero lengths, UTF-8 boundary cases, integer limits.
7. **What are the caller expectations?** Does the function's behavior match what callers expect?
   Read every caller. A function that "sometimes frees its argument" is a UAF waiting to happen.

### 3.3 Stacked Pointer / Callback Audit

**This is the pattern that produced CVE-2026-45185.** When a system uses stacked
function pointers (e.g., layered protocol handlers where each layer saves the lower
layer's function pointers), check:

- When a layer is torn down (e.g., TLS close), are ALL saved function pointers
  from that layer invalidated?
- Can a higher layer still call through a saved pointer after the lower layer is gone?
- Are the saved pointers in a struct that outlives the layer they reference?

```bash
# Find function pointer storage patterns
grep -rn 'typedef.*(\*.*)(.*)\|\.handler\s*=\|\.callback\s*=\|\.fn\s*=' src/
# Find layer push/pop patterns
grep -rn 'push.*handler\|pop.*handler\|save.*func\|restore.*func\|lwr_.*=\|stacked_' src/
# Find teardown functions
grep -rn 'close\|shutdown\|teardown\|cleanup\|deinit\|destroy\|dealloc' src/
```

### 3.4 Macro and Inline Expansion Audit

Macros hide bugs because they bypass type checking and make code review harder:

```bash
# Find complex macros (multi-line, contain control flow)
grep -n '#define.*\\$\|#define.*do.*while\|#define.*if\|#define.*for' src/*.h src/*.c
# Find macros that modify state (dangerous side effects)
grep -n '#define.*++\|#define.*=\|#define.*ptr' src/*.h
```

**Specific macro patterns to audit:**
- `GETUTF8INC`-style macros that advance a pointer without bounds checking (CVE-2026-40686)
- Macros that evaluate arguments multiple times (double-evaluation bugs)
- Macros that hide error conditions or short-circuit error handling

### 3.5 Record Findings

For each potential bug, create a finding file:

```markdown
# VULN-NNN: <short title>

| Field | Value |
|-------|-------|
| File | `src/<file>.c:<line>` |
| Function | `<function_name>` |
| Bug class | CWE-NNN (<type>) |
| Severity | Critical / High / Medium / Low |
| Confidence | Confirmed / High / Medium / Low |
| Exploitability | Remote pre-auth / Remote auth / Local / Theoretical |
| Related CVE | CVE-YYYY-NNNNN (variant of) / None |

## Description

<1-2 paragraphs explaining the bug>

## Trigger Path

<Exact steps to reach the vulnerable code from an entry point>

1. Attacker sends X via protocol
2. Server calls function A() which calls B()
3. In B(), on the error path (line N), ptr is freed
4. Control returns to A() which uses ptr at line M
5. UAF write at attacker-controlled offset

## Root Cause

<What's wrong in the code — reference specific lines>

## Proof

<ASAN output, crash log, or PoC script reference>

## Fix Recommendation

<What the fix should look like>
```

Confidence levels:
- **Confirmed**: Built with sanitizers and triggered the bug
- **High**: Code path is reachable from untrusted input and has a clear bug pattern
- **Medium**: Bug pattern exists but reachability from untrusted input is uncertain
- **Low**: Theoretical issue, needs further investigation

---

## PHASE 4 — DYNAMIC VALIDATION

Validate static findings with real execution. Only runs if `--fuzz` or `--deep` is
specified, or if Phase 3 produced High/Critical findings that need confirmation.

### 4.1 Build with Sanitizers

On attacker, build the project with AddressSanitizer and UndefinedBehaviorSanitizer:

```bash
# ASAN + UBSAN build
export CFLAGS="-g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer"
export LDFLAGS="-fsanitize=address,undefined"
./configure && make -j$(nproc)
```

Or for cmake projects:
```bash
cmake -DCMAKE_C_FLAGS="-g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer" \
      -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=address,undefined" ..
make -j$(nproc)
```

### 4.2 Write Targeted PoCs for Static Findings

For each High/Critical finding from Phase 3, write a minimal PoC that reaches the
vulnerable code path:

```python
#!/usr/bin/env python3
"""PoC for VULN-001: <title>"""
# Sends crafted input to trigger the bug
# Expected: ASAN reports heap-use-after-free / heap-buffer-overflow / etc.
```

Run against the ASAN build and capture the output:
```bash
./poc_vuln001.py 2>&1 | tee evidence/vuln001_asan_crash.log
```

### 4.3 Fuzzing Harness Generation

For each high-value parser identified in Phase 1, generate a fuzzing harness:

**libFuzzer harness template (C):**
```c
#include <stdint.h>
#include <stddef.h>

// Include the target's parser header
#include "<target_parser>.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    // Call the parser with fuzz input
    // Set up minimal required state
    // Avoid global state leaks between runs
    <parser_function>(data, size);
    return 0;
}
```

**Build and run:**
```bash
# Build with libFuzzer
clang -g -O1 -fsanitize=fuzzer,address,undefined \
    -o fuzz_parser harness_parser.c <target_sources> <libs>

# Run with corpus
mkdir -p corpus crashes
./fuzz_parser corpus/ -max_len=4096 -timeout=10 -jobs=4
```

**AFL++ harness (for projects that read from stdin/file):**
```bash
CC=afl-clang-fast CXX=afl-clang-fast++ ./configure
make -j$(nproc)
afl-fuzz -i corpus/ -o fuzz/output/ -- ./target_binary @@
```

### 4.4 Crash Triage

For each crash found by fuzzing or targeted PoCs:

1. **Deduplicate**: Same crash site = same bug (use ASAN's stack hash)
2. **Classify**: What kind of bug? (heap-use-after-free, heap-buffer-overflow,
   stack-buffer-overflow, null-deref, integer-overflow, etc.)
3. **Determine reachability**: Can the crash input be delivered via the network protocol?
   A crash found by fuzzing a parser directly may or may not be reachable via the
   real protocol.
4. **Assess exploitability**: Is this a DoS-only (null deref, assertion failure) or
   potentially exploitable (UAF, heap overflow, stack overflow)?

### 4.5 Update Findings

Promote static findings to **Confirmed** if the ASAN build crashes. Add new findings
for any bugs discovered by fuzzing that weren't caught in Phase 3.

---

## PHASE 5 — REPORT

### 5.1 Generate `vuln_report.md`

```markdown
# Vulnerability Research Report — <project>

**Target:** <project> <version/commit>
**Date:** YYYY-MM-DD
**Researcher:** <researcher>
**Scope:** <full codebase / specific component / changes since tag>
**Mode:** <shallow / full / deep>

## Executive Summary

<2-3 sentences: N findings (X critical, Y high, Z medium), top bug classes, key insight>

## Project Profile

| Field | Value |
|-------|-------|
| Language | C (142K LOC) |
| Build system | autoconf + make |
| Key dependencies | GnuTLS, PCRE2, SQLite |
| Historical CVEs | 47 (12 critical, 18 high) |
| Dominant bug class | Use-After-Free (11 past CVEs) |

## Attack Surface

<Ranked table from Phase 1.3>

## Historical Bug Analysis

### Bug-Class Profile
<Table from Phase 2.2>

### Patch Gap Analysis
<Results from Phase 2.4 — incomplete fixes found>

## Findings

### VULN-001: <title> [CRITICAL]
<Full finding from Phase 3.5>

### VULN-002: <title> [HIGH]
...

## Recommendations

<Prioritized list of fixes and systemic improvements>

## Handoff

<Which findings are ready for /cve exploitation chain development>
```

### 5.2 Generate `vuln_state.json`

```json
{
  "version": "1.0",
  "completed": "YYYY-MM-DDTHH:MM:SSZ",
  "target": { ... },
  "scope": { ... },
  "historical_cves": [ ... ],
  "findings": [
    {
      "id": "VULN-001",
      "title": "...",
      "file": "src/tls-gnu.c:1234",
      "function": "tls_close",
      "cwe": "CWE-416",
      "severity": "critical",
      "confidence": "confirmed",
      "exploitability": "remote_preauth",
      "related_cve": null,
      "patch_gap_of": "CVE-YYYY-NNNNN",
      "evidence": "evidence/vuln001_asan_crash.log"
    }
  ],
  "stats": {
    "files_audited": 42,
    "functions_deep_audited": 15,
    "findings_total": 7,
    "findings_critical": 2,
    "findings_high": 3,
    "findings_medium": 2,
    "patch_gaps_found": 1,
    "variants_found": 3
  },
  "result": "completed"
}
```

### 5.3 /cve Handoff

For each Critical or High finding with `confidence >= high` and `exploitability == remote_preauth`:

```
═══════════════════════════════════════════════════════════════
  /cve HANDOFF CANDIDATE — VULN-001
═══════════════════════════════════════════════════════════════
  Bug:            Use-After-Free in tls_close() error path
  File:           src/tls-gnu.c:1234
  Exploitability: Remote, pre-auth, memory corruption
  Confidence:     Confirmed (ASAN crash)
  
  To develop full exploitation chain:
    /cve <advisory-url-if-reported>
    # or: manual exploitation research starting from VULN-001 finding
═══════════════════════════════════════════════════════════════
```

### 5.4 Console Summary

```
═══════════════════════════════════════════════════════════════
  VULN RESEARCH COMPLETE — <project>
═══════════════════════════════════════════════════════════════
  Target:         <project> @ <commit>
  Scope:          <full / component / since tag>
  Duration:       <N minutes>
  
  Historical:     <N> past CVEs analyzed, <M> patches reviewed
  Attack surface: <N> high-priority files, <M> functions deep-audited
  
  Findings:
    CRITICAL  <N>    <one-line summary of each>
    HIGH      <N>    ...
    MEDIUM    <N>    ...
    
  Patch gaps:     <N> incomplete fixes found
  Variants:       <N> variant bugs found
  
  /cve ready:     <N> findings ready for exploitation chain development
  
  Report:         vuln/<project>-<ts>/vuln_report.md
═══════════════════════════════════════════════════════════════
```

---

## INVARIANTS

1. **Historical analysis first.** Never start auditing code without understanding the project's CVE history. Past bugs predict future bugs.
2. **Patch gaps are highest yield.** Always run patch gap analysis before original bug hunting. An incomplete fix is more likely to be exploitable than a novel bug — the vulnerable code path is already documented.
3. **Every finding needs a trigger path.** A bug without a concrete path from untrusted input to the vulnerable code is not a finding — it's a hypothesis. Document the full chain: entry point → intermediate calls → vulnerable code.
4. **Severity reflects exploitability, not just impact.** A theoretical RCE that requires local access and a race condition is Medium, not Critical. Score based on what an attacker can actually do.
5. **Confidence reflects evidence.** Confirmed = ASAN crash or working PoC. High = clear bug pattern reachable from untrusted input. Medium = pattern exists but reachability uncertain. Low = theoretical.
6. **Don't trust automated tools alone.** grep/semgrep/CodeQL find patterns, not bugs. Every automated hit must be manually verified: is the input actually attacker-controlled? Is the code path actually reachable? Does the "overflow" actually overflow?
7. **Understand the project's allocator.** glibc malloc, jemalloc, custom pool — each has different exploitation primitives and different integrity checks. A bug exploitable on glibc may not be exploitable on jemalloc.
8. **Dynamic validation is not optional for Critical findings.** Every Critical-severity finding must be confirmed with ASAN/UBSAN or a PoC before it goes in the report. "The code looks vulnerable" is not proof.
9. **No binaries in output.** Fuzzing harnesses and PoC scripts are saved as source. Compiled artifacts are ephemeral.
10. **Clean up attacker.** If containers or build artifacts were created on attacker for dynamic testing, remove them after the run.

---

## PATTERNS FROM EXPERIENCE

These patterns are derived from real vulnerability research (CVE-2026-45185, CVE-2026-40686)
and should be checked in every C/C++ project audit:

### The Stacked Handler UAF

When a protocol implementation uses layered handlers (e.g., TLS over SMTP, HTTP/2
over TLS), the teardown of an inner layer may leave outer layers holding stale
function pointers. Check:

```
Is there a "pop" for every "push"?
When a layer is closed, are ALL saved pointers from that layer NULLed?
Can the outer layer invoke a callback after the inner layer is destroyed?
```

### The Cleanup-Path Resource Leak

When a function has multiple cleanup paths (`goto fail`, `goto out`, early `return`),
check that EVERY path properly releases ALL resources. Common pattern:

```c
int func() {
    buf = malloc(n);
    if (error1) goto fail;   // frees buf ✓
    ptr = use(buf);
    if (error2) return -1;   // LEAK: buf not freed, ptr dangles
fail:
    free(buf);
    return -1;
}
```

### The UTF-8/Multi-Byte Boundary Bug

Parsers that process multi-byte character encodings (UTF-8, UTF-16, MIME) are prone
to OOB reads when a truncated lead byte appears at the buffer boundary. Check:

```
Does the parser check for NUL/buffer-end between reading the lead byte and continuation bytes?
Does the parser handle truncated sequences at the exact end of a header/field/chunk?
```

### The Protocol State Machine Desync

When a protocol handler transitions between states (e.g., TLS to cleartext), check:
- Are ALL per-state resources freed/NULLed during the transition?
- Can the client force a state transition at an unexpected point?
- Does the server validate that the transition is legal in the current state?

### The Integer-Controlled Allocation

When an integer from the protocol (Content-Length, chunk size, record length) is used
as an allocation size:
- Is there a maximum check?
- Is the arithmetic checked for overflow? (`size + header_len` wrapping to small value)
- Is the allocation size type large enough? (32-bit size for a 64-bit value)

---

## EDGE CASES

### Target is not C/C++
For memory-safe languages (Rust, Go, Java, Python, JavaScript), memory corruption
is rare. Focus instead on:
- Logic bugs (auth bypass, SSRF, path traversal, injection)
- Deserialization vulnerabilities (pickle, yaml.load, JSON unmarshalling)
- Dependency vulnerabilities (supply chain)
- Unsafe blocks (Rust `unsafe {}`, Go `unsafe.Pointer`, JNI/native calls)
- Type confusion in dynamically typed languages

### Target has no past CVEs
Use the attack surface mapping (Phase 1) as the primary guide. Focus on:
- Network-facing parsers (always the highest-priority target)
- Authentication and authorization logic
- File format parsers (if the project processes files)
- Any use of C string functions (`strcpy`, `sprintf`, `strcat`) — even in 2026

### Target is too large to audit completely
Use `--focus <pattern>` to narrow scope, or `--since <tag>` to audit only recent changes.
Prioritize by the attack surface scoring from Phase 1.3. It's better to deeply audit
10 high-priority functions than to skim 1000 files.

### Target requires specific build environment
Use Docker on attacker. Create a Dockerfile that sets up the exact build environment,
then build with sanitizers inside the container.

### Finding is a variant of an already-patched CVE
This is ideal — it means the bug is real (the original CVE proves the pattern is
exploitable) and the fix was incomplete. Flag it as a **patch gap** in the report
and note the original CVE. These are the strongest findings because they come with
a built-in exploitation roadmap (the original CVE's exploitation chain applies).
