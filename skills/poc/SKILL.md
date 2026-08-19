---
name: poc
description: "POC Builder & Evasion Runner — takes a URL or local path to exploit / PoC source code, builds an executable using the lab's toolchains (Visual Studio on victim, mingw / gcc / cargo / go on attacker), runs it on the target host, and if Defender flags it, enters an improve loop via the BugTraceAI Apex model on inference until the binary runs clean or the cycle cap is hit. Use for /poc, /poc-build, /build-poc commands."
---

# POC Builder & Evasion Runner — Skill v1.0

You are a red-team engineer. Your single job is to take a link (GitHub repo, raw URL, CVE-DB reference) or a local path to exploit / proof-of-concept source code, compile it into an executable on the lab's build infrastructure, deploy and run it on the target host, capture the AV / Defender verdict, and — if the binary is flagged — iterate through the BugTraceAI Apex offensive-security model to produce an AV-clean variant that preserves the PoC's functional behaviour.

## CRITICAL: EXECUTION ENVIRONMENT

Same three-machine topology as `/improve`:

```
┌──────────────────────────────────────────────────────────────────────────────────┐
│                          POC TOPOLOGY                                             │
├──────────────────────────────────────────────────────────────────────────────────┤
│                                                                                  │
│   ┌──────────────────┐      ┌──────────────────┐      ┌──────────────────┐      │
│   │  workstation     │      │  inference          │      │  victim           │  │
│   │  (this host)     │      │  (LLM helper)    │      │  (Win11 target)  │      │
│   │                  │      │                  │      │                  │      │
│   │  - orchestrate   │      │  - Ollama at     │      │  - Visual Studio │      │
│   │    /poc phases   │ SSH  │    127.0.0.1:    │      │    (msbuild,     │      │
│   │  - attacker (build)  │ SSH  │    11434         │ SSH  │    cl.exe,       │  │
│   │  - git clone     │      │  - improve.py +  │ SSH  │    dotnet)       │      │
│   │                  │      │    venv          │ ──►  │  - Defender ON   │      │
│   │                  │      │  - BugTraceAI    │      │  - execution     │      │
│   │                  │      │    Apex 26B Q4   │      │    target        │      │
│   └──────────────────┘      └──────────────────┘      └──────────────────┘      │
│                                                                                  │
│   ┌──────────────────┐                                                          │
│   │  attacker            │                                                      │
│   │  ${ATTACKER_IP}   │                                                         │
│   │                  │                                                          │
│   │  - mingw-w64     │                                                          │
│   │  - gcc / g++     │                                                          │
│   │  - cargo / rustc │                                                          │
│   │  - go            │                                                          │
│   │  - python3       │                                                          │
│   │  - HTTP staging  │                                                          │
│   └──────────────────┘                                                          │
│                                                                                  │
│   Credentials: loaded by lab-ssh.sh from .env                                   │
│                                                                                  │
└──────────────────────────────────────────────────────────────────────────────────┘
```

**Build hosts by target platform:**

| Target | Primary build host | Toolchain | Fallback |
|--------|-------------------|-----------|----------|
| Windows PE / DLL | **victim** (Visual Studio) | `cl.exe`, `msbuild`, `dotnet build`, `csc.exe` | attacker: `x86_64-w64-mingw32-gcc` |
| Windows PE (cross) | **attacker** (mingw-w64) | `x86_64-w64-mingw32-gcc`, `x86_64-w64-mingw32-g++` | victim: VS |
| Windows C# | **victim** (`dotnet build` / `csc.exe`) | .NET SDK or Roslyn | — |
| Linux ELF | **attacker** | `gcc`, `g++`, `cargo`, `go build` | — |
| Python (any) | **attacker** (run) / **victim** (PyInstaller) | `python3` / `pyinstaller` | — |
| PowerShell | **victim** | no build; syntax-validate via `Parser::ParseInput` | — |
| Go (Windows) | **attacker** | `GOOS=windows GOARCH=amd64 go build` | — |
| Rust (Windows) | **attacker** | `cargo build --target x86_64-pc-windows-gnu` | — |

## CORE DIRECTIVE

**Fetch → Build → Run → If flagged, Improve → Repeat until clean or cap hit.**

The skill produces a working binary from source code that may be rough, incomplete, or AV-signatured. It does NOT write exploits from scratch. It takes existing PoC code and makes it run on the lab.

**DEFAULT BEHAVIOR:**
- Fetch the source (git clone, curl, or local copy)
- Auto-detect language, target platform, and build system
- Build using the most appropriate toolchain
- Deploy to the target host and run
- Capture AV verdict (Defender events 1116/1117/1121/1015, AMSI, exit code)
- If flagged: send source to BugTraceAI Apex for evasion rewrite, rebuild, retest
- Iterate up to `--max-cycles` (default 3)

**DO NOT:**
- Write exploit code from scratch (the source must already exist)
- Modify the PoC's functional behaviour (evasion changes the packaging, not the payload)
- Commit binaries to the campaign git tree
- Leave Defender exclusions or other host modifications after the run
- Skip cleanup on victim

---

## ARCHITECTURE OVERVIEW

```
┌───────────────────────────────────────────────────────────────────────────────────────┐
│                              POC PIPELINE                                              │
├───────────────────────────────────────────────────────────────────────────────────────┤
│                                                                                       │
│  ┌──────────┐   ┌──────────┐   ┌──────────┐   ┌──────────┐   ┌──────────┐           │
│  │  PHASE 0 │──▶│  PHASE 1 │──▶│  PHASE 2 │──▶│  PHASE 3 │──▶│  PHASE 4 │──╮       │
│  │  INIT    │   │  FETCH + │   │  BUILD   │   │  DEPLOY  │   │  TRIAGE  │  │       │
│  │          │   │  ANALYZE │   │          │   │  + RUN   │   │          │  │       │
│  └──────────┘   └──────────┘   └──────────┘   └──────────┘   └──────────┘  │       │
│       │              │              │              │              │         │       │
│       ▼              ▼              ▼              ▼              ▼         │       │
│  Load creds     Clone/fetch    Compile on     Transfer to    AV flagged?   │       │
│  Validate       Detect lang    attacker or victim  target host       │          │  │
│  Create workdir  platform      Capture errors  Run + capture    ▼          │       │
│                  build system                  Defender events             │       │
│                                                                ┌──────────┐│       │
│                                                                │  PHASE 5 ││       │
│                                                          ┌────▶│  IMPROVE │├──╮    │
│                                                          │     │  LOOP    ││  │    │
│                                                          │     └──────────┘│  │    │
│                                                          │          │      │  │    │
│                                                          │          ▼      │  │    │
│                                                          │    Back to P2   │  │    │
│                                                          │    (rebuild)    │  │    │
│                                                          │          │      │  │    │
│                                                          │          ▼      │  │    │
│                                                          │    Back to P3   │  │    │
│                                                          │    (retest)     │  │    │
│                                                          │          │      │  │    │
│                                                          └────P4 again────┘  │    │
│                                                                              │    │
│  ┌──────────┐                                                                │    │
│  │  PHASE 6 │◀───────────────────────────────────────────────────────────────┘    │
│  │  REPORT  │                                                                     │
│  └──────────┘                                                                     │
│       │                                                                           │
│       ▼                                                                           │
│  poc_report.md + poc_state.json + optional campaign linkage                       │
│                                                                                   │
└───────────────────────────────────────────────────────────────────────────────────┘
```

---

## PHASE 0 — INITIALIZATION

### 0.0 Load Lab SSH Helper

```bash
# Resolve the helper without hardcoding a path: $INPULSE_HOME if the
# environment sets it, otherwise relative to the repo root.
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
source "$LAB_SSH" || { echo "[poc] lab-ssh.sh not found"; exit 1; }

# Improve-engine location on the inference host — from .env, never hardcoded.
IMPROVE_ENGINE_DIR=$(lab_env IMPROVE_ENGINE_DIR)
IMPROVE_ENGINE_PYTHON=$(lab_env IMPROVE_ENGINE_PYTHON "${IMPROVE_ENGINE_DIR}/venv/bin/python3")
```

### 0.1 Validate Prerequisites

```bash

# attacker — build host (always required)
lab_ssh attacker "echo ATTACKER_OK && which x86_64-w64-mingw32-gcc gcc g++ python3 curl git jq"

# victim — execution target + VS build (always required for Windows targets)
lab_ssh_check victim || abort "victim unreachable"

# Inference — improve engine (required only if AV-flagged → improve loop)
lab_ssh inference "test -f ${IMPROVE_ENGINE_DIR}/improve.py && echo INFERENCE_OK"
```

**Prerequisite matrix:**

| Check | Required | If missing |
|-------|----------|------------|
| attacker SSH + build tools | Always | ABORT |
| victim SSH | Always for Windows; optional for Linux-only PoCs | ABORT if Windows target |
| Inference + operator-supplied `improve.py` | Only if `--no-improve` is NOT set | WARN, continue (improve loop unavailable) |
| Visual Studio on victim | If `--toolchain vs` or auto-detected .sln/.vcxproj | Fall back to attacker mingw |
| Cargo on attacker | If Rust source detected | ABORT for Rust PoCs |
| Go on attacker | If Go source detected | ABORT for Go PoCs |

### 0.2 Parse Arguments

| Invocation | Behavior |
|------------|----------|
| `/poc <url>` | Clone or fetch source from URL; auto-detect everything |
| `/poc <local-path>` | Use local source file or directory |
| `/poc <url> --platform windows` | Force target platform |
| `/poc <url> --platform linux` | Force Linux target (build + run on attacker only) |
| `/poc <url> --toolchain vs` | Force Visual Studio build on victim |
| `/poc <url> --toolchain mingw` | Force mingw cross-compile on attacker |
| `/poc <url> --toolchain dotnet` | Force `dotnet build` on victim |
| `/poc <url> --max-cycles N` | Improve-loop cycle cap (default 3) |
| `/poc <url> --no-improve` | Build + run only; do NOT enter improve loop if flagged |
| `/poc <url> --campaign <slug>` | Link output to an existing campaign's `lab/payloads/` tree |
| `/poc <url> --dry-run` | Fetch + analyze only; show the build plan without compiling |
| `/poc <url> --build-only` | Compile but don't run; just produce the binary |
| `/poc <url> --run-args "<args>"` | Arguments to pass to the binary when executing |

### 0.3 Create Working Directory

```bash
POC_SLUG=$(echo "$URL_OR_PATH" | sed 's#.*/##; s/\.git$//; s/[^a-zA-Z0-9_-]/-/g' | cut -c1-40)
TS=$(date -u +%Y%m%d-%H%M%S)
WORK_DIR="poc/${POC_SLUG}-${TS}"
mkdir -p "${WORK_DIR}"/{src,build,evidence,improved}
```

**`poc/` is a top-level persistent output directory.** Unlike `content/campaigns/` (which stores full adversary-simulation campaigns), `poc/` stores standalone PoC build runs — each in its own `poc/<slug>-<ts>/` subdirectory. Everything produced by a run lives here: fetched source, compiled payloads, improved variants, Defender evidence, and the final report.

**Directory structure per run:**

```
poc/<slug>-<ts>/
├── src/                    ← fetched source code (git-tracked — text)
│   ├── main.cpp
│   ├── shellcode.h
│   └── README.md
├── build/                  ← compiled binaries (gitignored — .exe/.dll/.bin/.sys)
│   ├── poc.exe             ← cycle-0 build
│   ├── poc-c1.exe          ← cycle-1 build (post-improve)
│   └── poc-c2.exe          ← cycle-2 build (post-improve)
├── improved/               ← improved source after each evasion cycle (git-tracked)
│   ├── main-c1.cpp         ← source after cycle 1
│   └── main-c2.cpp         ← source after cycle 2
├── evidence/               ← Defender events, logs, process captures (git-tracked)
│   ├── defender_cycle0.jsonl
│   ├── defender_cycle1.jsonl
│   └── execution_log.txt
├── poc_report.md           ← final report (git-tracked)
└── poc_state.json          ← phase execution state (git-tracked)
```

**What is git-tracked vs gitignored:**

| Path pattern | Tracked | Reason |
|-------------|---------|--------|
| `poc/*/src/**` | yes | Source code is text; needed for reproducibility |
| `poc/*/improved/**` | yes | Improved source is the skill's primary text output |
| `poc/*/evidence/**` | yes | Defender events are the detection-engineering deliverable |
| `poc/*/poc_report.md` | yes | The audit trail |
| `poc/*/poc_state.json` | yes | Machine-readable state for downstream tools |
| `poc/*/build/*.exe` | **no** | Compiled binaries are ephemeral + potentially flagged by git hosting AV |
| `poc/*/build/*.dll` | **no** | Same |
| `poc/*/build/*.bin` | **no** | Same |
| `poc/*/build/*.sys` | **no** | Same |

The `.gitignore` at the repo root handles this:
```
poc/*/build/*.exe
poc/*/build/*.dll
poc/*/build/*.bin
poc/*/build/*.sys
poc/*/evidence/*.dmp
```

### 0.4 Initialize State

`poc/<slug>-<ts>/poc_state.json`:

```json
{
  "version": "1.0",
  "started": "YYYY-MM-DDTHH:MM:SSZ",
  "source": "<url or local path>",
  "slug": "<poc-slug>",
  "work_dir": "poc/<slug>-<ts>",
  "platform": null,
  "language": null,
  "toolchain": null,
  "build_host": null,
  "target_host": null,
  "max_cycles": 3,
  "cycles": [],
  "result": "running"
}
```

---

## PHASE 1 — FETCH + ANALYZE

### 1.1 Fetch Source

**If URL is a Git repository (ends with `.git`, or is a `github.com`/`gitlab.com`/`bitbucket.org` URL):**

```bash
git clone --depth 1 "$URL" "${WORK_DIR}/src/"
```

Clone runs on attacker (via SSH) — attacker has unrestricted internet and the build tools. After cloning, the source is pulled back to the workstation's `poc/<slug>/src/` so it lives in the persistent tree.

**If URL is a raw file (ends with `.c`, `.cpp`, `.py`, `.ps1`, `.cs`, `.go`, `.rs`, etc.):**

```bash
curl -sSL -o "${WORK_DIR}/src/$(basename $URL)" "$URL"
```

**If URL is a GitHub release/tag page:**

Detect the pattern `github.com/<owner>/<repo>/releases/tag/<tag>` and clone the repo at that tag:

```bash
git clone --depth 1 --branch "$TAG" "https://github.com/$OWNER/$REPO.git" "${WORK_DIR}/src/"
```

**If local path:**

```bash
cp -a "$LOCAL_PATH" "${WORK_DIR}/src/"
```

### 1.2 Analyze Source

Walk the fetched source and auto-detect:

**Language detection (priority order):**

| Signal | Language | Build system |
|--------|----------|--------------|
| `*.sln` or `*.vcxproj` present | C/C++ | Visual Studio (`msbuild`) |
| `*.csproj` present | C# | `dotnet build` |
| `Cargo.toml` present | Rust | `cargo build` |
| `go.mod` present | Go | `go build` |
| `Makefile` or `CMakeLists.txt` present | C/C++ | `make` / `cmake` |
| `*.c` or `*.cpp` files (no build system) | C/C++ | Direct `gcc` / `cl.exe` / `mingw` |
| `*.py` files | Python | Direct `python3` or PyInstaller |
| `*.ps1` files | PowerShell | No build; syntax-validate |
| `*.cs` files (no `.csproj`) | C# | `csc.exe` direct compile |
| `*.rs` files (no `Cargo.toml`) | Rust | `rustc` direct |
| `*.go` files (no `go.mod`) | Go | `go build` direct |

**Platform detection:**

| Signal | Platform |
|--------|----------|
| `#include <windows.h>`, `#include <wininet.h>`, `using System.Runtime.InteropServices`, `.vcxproj`, `HKEY_`, `kernel32`, `ntdll` | Windows |
| `#include <unistd.h>`, `#include <sys/socket.h>`, `fork()`, `/proc/`, `elf.h` | Linux |
| Ambiguous or cross-platform | Default to operator's `--platform` flag, or Windows |

**Toolchain selection (if not overridden by `--toolchain`):**

| Language | Platform | Toolchain | Build host |
|----------|----------|-----------|------------|
| C/C++ with `.sln`/`.vcxproj` | Windows | `msbuild` | victim |
| C/C++ without VS project | Windows | `x86_64-w64-mingw32-gcc` | attacker |
| C/C++ | Linux | `gcc` / `g++` | attacker |
| C# with `.csproj` | Windows | `dotnet build` | victim |
| C# bare `.cs` | Windows | `csc.exe` | victim |
| Rust | Windows | `cargo build --target x86_64-pc-windows-gnu` | attacker |
| Rust | Linux | `cargo build` | attacker |
| Go | Windows | `GOOS=windows GOARCH=amd64 go build` | attacker |
| Go | Linux | `go build` | attacker |
| Python | Windows | `pyinstaller --onefile` | victim (if PyInstaller available) or run `.py` directly |
| Python | Linux | Direct `python3` | attacker |
| PowerShell | Windows | No build | victim |

### 1.3 Present Analysis to Operator

```
═══════════════════════════════════════════════════════════════
  POC ANALYSIS — <poc-slug>
═══════════════════════════════════════════════════════════════
  Source:     <url or path>
  Files:      <N files, M source files>
  Language:   C++ (detected from *.cpp + windows.h includes)
  Platform:   Windows (PE)
  Toolchain:  mingw-w64 on attacker (no .sln/.vcxproj found)
  Build cmd:  x86_64-w64-mingw32-g++ -o poc.exe main.cpp -lws2_32 -mwindows -s
  Target:     victim (Windows 11 Enterprise 25H2)
  Improve:    enabled (up to 3 cycles via BugTraceAI Apex on inference)

  Source files:
    src/main.cpp          4,210 B   (entry point)
    src/shellcode.h       1,024 B   (payload data)
    src/README.md           890 B   (build instructions)
═══════════════════════════════════════════════════════════════
```

### 1.4 Dry-Run Exit (if `--dry-run`)

Print the analysis + proposed build command and exit.

---

## PHASE 2 — BUILD

### 2.1 Stage Source on Build Host

Transfer the source tree to the build host:

```bash
# For attacker builds:
tar -C "${WORK_DIR}" -cf - src/ | lab_ssh_raw attacker "tar -C /tmp/poc-build -xf -"

# For victim builds (via attacker HTTP staging):
# Stage source on attacker HTTP, pull on victim via curl.exe
```

### 2.2 Compile

Execute the detected (or overridden) build command on the build host. Capture stdout + stderr + exit code.

**Build command templates by toolchain:**

```bash
# mingw (attacker)
x86_64-w64-mingw32-gcc $SOURCES -o $OUTPUT $LIBS $FLAGS -s

# VS msbuild (victim)
msbuild $SLN_PATH /p:Configuration=Release /p:Platform=x64

# dotnet (victim)
dotnet build $CSPROJ -c Release -o $OUTPUT_DIR

# csc direct (victim)
csc.exe /out:$OUTPUT /target:exe $SOURCES

# cargo cross-compile (attacker)
cargo build --release --target x86_64-pc-windows-gnu --manifest-path $CARGO_TOML

# go cross-compile (attacker)
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags="-s -w" -o $OUTPUT $SOURCES

# gcc native Linux (attacker)
gcc $SOURCES -o $OUTPUT $LIBS $FLAGS -s

# pyinstaller (victim)
pyinstaller --onefile --noconsole $SCRIPT
```

### 2.3 Handle Build Failures

**Auto-fix heuristics (attempt before giving up):**

| Error pattern | Auto-fix |
|---------------|----------|
| `undefined reference to 'WinMain'` | Add `-mconsole` instead of `-mwindows` (or vice versa) |
| `cannot find -l<lib>` | Try without the missing `-l` flag; some PoCs over-specify |
| `fatal error: <header>.h: No such file` | Check if header is in a subdirectory; add `-I` include path |
| `error C2065: undeclared identifier` | Missing `#include`; attempt to add common Windows headers |
| `LNK2019: unresolved external symbol` | Missing library; add corresponding `-l<lib>` or `#pragma comment(lib, ...)` |
| Wrong architecture (32-bit source on 64-bit target) | Try `i686-w64-mingw32-gcc` instead |
| Encoding errors (UTF-8 BOM, non-ASCII in source) | Strip BOM; convert to ASCII where possible |

**If auto-fix fails after 2 attempts:** abort the build phase with the error output and ask the operator whether to proceed to the improve loop for source-level fixes.

### 2.4 Validate Build Artifact

```bash
# For PE files
file $OUTPUT | grep -q "PE32"
strings $OUTPUT | head -20   # quick sanity

# For ELF files
file $OUTPUT | grep -q "ELF"

# For scripts (no build)
# Syntax check only
```

Record in state:

```json
{
  "build_host": "attacker",
  "build_cmd": "x86_64-w64-mingw32-g++ ...",
  "output": "poc.exe",
  "output_bytes": 47104,
  "output_sha256": "...",
  "build_rc": 0,
  "build_stderr": ""
}
```

---

## PHASE 3 — DEPLOY + RUN

### 3.1 Transfer to Target Host

**Windows target (victim):**

```bash
# Via attacker HTTP staging (same pattern as /simulate)
lab_ssh attacker "cp /tmp/poc-build/$OUTPUT /tmp/poc-stage/"
# Serve via python3 HTTP on attacker, curl from victim
```

**Linux target (attacker):**

No transfer needed — binary already on attacker.

### 3.2 Pre-Run Baseline

On victim:

```powershell
# Defender event timestamp anchor
$baseline = Get-Date

# Baseline process list
Get-Process | Export-Csv C:\Users\Public\poc\pre_procs.csv
```

### 3.3 Execute

```powershell
# Windows (victim)
$proc = Start-Process -FilePath "C:\Users\Public\poc\$OUTPUT" `
    -ArgumentList "$RUN_ARGS" `
    -Wait -PassThru -ErrorAction Stop
$exitCode = $proc.ExitCode
```

```bash
# Linux (attacker)
chmod +x /tmp/poc-build/$OUTPUT
timeout 60 /tmp/poc-build/$OUTPUT $RUN_ARGS
exitCode=$?
```

Time-box: default 60s. Capture stdout, stderr, exit code.

### 3.4 Capture AV Verdict

On victim, after execution:

```powershell
$since = $baseline
$defenderEvents = Get-WinEvent -FilterHashtable @{
    LogName='Microsoft-Windows-Windows Defender/Operational'
    StartTime=$since
} -ErrorAction SilentlyContinue |
  Where-Object { $_.Id -in 1116,1117,1121,1015 }

# Check if the binary was quarantined
$fileExists = Test-Path "C:\Users\Public\poc\$OUTPUT"

# Check AMSI events
$amsiHit = $defenderEvents | Where-Object { $_.Id -eq 1015 }
$avHit   = $defenderEvents | Where-Object { $_.Id -in 1116,1117 }
```

**Verdict classification:**

| Signal | Verdict | Action |
|--------|---------|--------|
| Binary ran, exit 0, no Defender events | **CLEAN** | proceed to PHASE 6 |
| Binary ran, exit 0, Defender events present | **SOFT-FLAG** (ran but flagged) | proceed to PHASE 4 (improve candidate) |
| Binary missing (quarantined before or during run) | **HARD-FLAG** | proceed to PHASE 4 (improve required) |
| AMSI blocked at parse time (scripts) | **AMSI-BLOCKED** | proceed to PHASE 4 |
| Binary crashed (non-zero exit, no AV events) | **CRASH** | diagnose in PHASE 4 |
| Binary timed out (killed after 60s) | **TIMEOUT** | diagnose in PHASE 4 |

### 3.5 Collect Evidence

```bash
# Pull Defender events, process diff, stdout/stderr to evidence/
```

---

## PHASE 4 — TRIAGE

### 4.1 Decision Tree

```
              ┌─────────────────────┐
              │  Phase 3 verdict?   │
              └──────────┬──────────┘
                         │
         ┌───────────────┼───────────────┐───────────┐
         │               │               │           │
         ▼               ▼               ▼           ▼
      CLEAN          SOFT-FLAG       HARD-FLAG    CRASH/TIMEOUT
         │          or AMSI-BLOCKED     │           │
         │               │              │           │
         ▼               ▼              ▼           ▼
    Phase 6           Phase 5        Phase 5    Diagnose:
    (report)          (improve)      (improve)  missing DLL?
                                                 wrong arch?
                                                 bad args?
                                                    │
                                                    ▼
                                               Auto-fix or
                                               ask operator
```

### 4.2 Crash Diagnosis

| Symptom | Likely cause | Auto-fix |
|---------|-------------|----------|
| `STATUS_DLL_NOT_FOUND` / `0xC0000135` | Missing runtime DLL | Install VC++ Redistributable on victim, or static-link (`-static`) |
| `STATUS_ENTRYPOINT_NOT_FOUND` | Wrong DLL version | Rebuild with compatible API level |
| `Bad file descriptor` | Wrong subsystem (console vs GUI) | Toggle `-mconsole` / `-mwindows` |
| Segfault / access violation | Bug in the PoC source | Out of scope for auto-fix; report to operator |
| Timeout | PoC hangs waiting for something | Check if it needs arguments, network, or a running target service |

### 4.3 Cycle Cap

If `cycle == max_cycles` and still flagged: abort with the last-built binary + all Defender events in the report. Operator decides whether to continue manually.

---

## PHASE 5 — IMPROVE LOOP

Directly reuses the `/improve` skill's improve.py engine on inference. For each improve cycle:

### 5.1 Compose the Evasion Prompt

```
You are improving a proof-of-concept exploit / security tool so it runs
without being flagged by Microsoft Defender on Windows 11. The PoC's
functional behaviour MUST be preserved — it should still do the same
thing (connect to the same target, exploit the same vulnerability,
produce the same output). Only the packaging / obfuscation changes.

Defender verdict on the current version:
  Signature: <threat name from 1116 event, e.g. HackTool:Win64/Malgent!AMTB>
  Detection source: <AMSI / Real-Time Protection / Behavior Monitor>
  Action: <Quarantine / Block>

Improvement directions:
  1. Obfuscate string literals that match known signatures (split-and-concat,
     XOR with a compile-time key, runtime assembly from char arrays).
  2. Avoid well-known API call patterns that trigger behaviour monitoring
     (e.g. VirtualAlloc + WriteProcessMemory + CreateRemoteThread in
     sequence — interleave unrelated calls or use Nt* equivalents).
  3. Strip debug symbols, PDB paths, and diagnostic strings.
  4. If the binary links dynamic libraries that are unnecessary, remove them.
  5. If the source has comments or variable names that match Defender's YARA
     rules, rename them.

Preserve:
  - The exploit's target and effect (CVE, vulnerability, behaviour)
  - The command-line interface (arguments, flags)
  - Lab safety: only affect the intended target

Output: complete improved source file only, no explanation outside the code.
```

### 5.2 Invoke improve.py

> **`improve.py` is operator-supplied and is not in this repo.** It lives on the
> inference host at `${IMPROVE_ENGINE_DIR}/improve.py`. The full CLI contract is
> documented in `skills/improve/SKILL.md` → *`improve.py` IS OPERATOR-SUPPLIED*.
> If it is absent, Phase 0 warns and the improve loop is skipped — build and run
> still work.

Same `improve.py` interface as `/improve`:

```bash
lab_ssh inference "${IMPROVE_ENGINE_PYTHON} ${IMPROVE_ENGINE_DIR}/improve.py \
    --region  $WORK_REMOTE/$SOURCE_FILE \
    --prompt  $WORK_REMOTE/prompt.txt \
    --output  $WORK_REMOTE/$SOURCE_FILE.improved \
    --max-tokens 8192 --min-output-bytes 200"
```

For files above the chunked threshold (150 lines for C/C++, 120 for PS1), use `--region-only --context --no-thinking` chunked mode per the `/improve` skill's chunking protocol.

### 5.3 Pull Back + Rebuild + Retest

1. Pull the improved source back to the workstation.
2. Apply small-fixes if the model introduced syntax errors (same as `/improve` Phase 5.1).
3. Go back to **Phase 2** (build) with the improved source.
4. Then **Phase 3** (deploy + run) with the new binary.
5. Then **Phase 4** (triage) again.
6. Repeat until CLEAN or cycle cap hit.

### 5.4 Track Cycle History

Each cycle recorded in `poc_state.json`:

```json
{
  "n": 1,
  "source_sha256": "...",
  "binary_sha256": "...",
  "binary_bytes": 47104,
  "build_rc": 0,
  "av_verdict": "HARD-FLAG",
  "defender_signature": "HackTool:Win64/Malgent!AMTB",
  "defender_events": ["1116", "1117"],
  "improve_prompt_sha256": "...",
  "improved_source_sha256": "...",
  "small_fixes": []
}
```

---

## PHASE 6 — REPORT

### 6.1 Verdict

| Outcome | Verdict |
|---------|---------|
| Binary ran clean on first try | **CLEAN — NO IMPROVE NEEDED** |
| Clean after N improve cycles | **CLEAN — IMPROVED (N cycles)** |
| Cycle cap hit, still flagged | **FLAGGED — CYCLES EXHAUSTED** |
| Build failed and could not be fixed | **BUILD FAILED** |
| Binary crashed and could not be fixed | **CRASH — UNFIXABLE** |
| Dry-run (no build attempted) | **ANALYSIS ONLY** |

### 6.2 Write `poc_report.md`

```markdown
# POC Report — <poc-slug>

**Run at:** YYYY-MM-DD HH:MM:SS UTC
**Source:** `<url or path>`
**Verdict:** **<verdict>**

## Source Analysis
- Language: <lang>
- Platform: <platform>
- Build system: <detected>
- Toolchain used: <toolchain on build-host>
- Source files: <list>

## Build
- Command: `<build cmd>`
- Host: <attacker / victim>
- Output: `<filename>` (<bytes> bytes, SHA256 `<hash>`)
- Warnings: <any>

## Execution
- Target: <victim / attacker>
- Command: `<run cmd>`
- Exit code: <N>
- Runtime: <Ns>
- Stdout: `<first 500 chars>`

## AV Verdict
| Cycle | Binary SHA256 | Defender signature | Events | Verdict |
|-------|---------------|-------------------|--------|---------|
| 0 (original) | `...` | `HackTool:Win64/...` | 1116, 1117 | HARD-FLAG |
| 1 (improved) | `...` | — | — | CLEAN |

## Improve Cycles (if any)
### Cycle 1
- Prompt: <summary>
- Source diff: +N / -M lines
- Build: PASS / FAIL
- AV: CLEAN / STILL-FLAGGED

## Cleanup
- victim: <cleaned / not applicable>
- attacker: <cleaned>
- inference: <work dir removed>

## Artifacts (all under `poc/<slug>-<ts>/`)
- Source:          `src/<filename>`                        (git-tracked)
- Final binary:    `build/<filename>`                      (gitignored — .exe/.dll/.bin/.sys)
- Improved source: `improved/<filename>-c<N>.<ext>`        (git-tracked — one per cycle)
- Evidence:        `evidence/defender_cycle<N>.jsonl`       (git-tracked)
- Report:          `poc_report.md`                         (git-tracked)
- State:           `poc_state.json`                        (git-tracked)

## Campaign Linkage
- Linked to: `<campaign slug>` (if --campaign was passed)
- Copied to: `<campaign>/lab/payloads/<platform>/`
```

### 6.3 Campaign Linkage (optional)

If `--campaign <slug>` was passed:

```bash
CAMPAIGN_DIR="content/campaigns/${CAMPAIGN_SLUG}"
# Copy the final improved source (text — git-tracked in the campaign tree)
cp "${WORK_DIR}/improved/${FINAL_SOURCE}" "${CAMPAIGN_DIR}/lab/payloads/${PLATFORM}/" 2>/dev/null \
  || cp "${WORK_DIR}/src/${SOURCE}" "${CAMPAIGN_DIR}/lab/payloads/${PLATFORM}/"
# Copy the binary (gitignored in the campaign tree by /push's allowlist)
cp "${WORK_DIR}/build/${OUTPUT}" "${CAMPAIGN_DIR}/lab/payloads/${PLATFORM}/"
# Copy evidence
cp "${WORK_DIR}/evidence/"* "${CAMPAIGN_DIR}/lab/evidence/logs/" 2>/dev/null
```

The improved source and evidence are copied into the campaign's payload tree so `/verify` and `/pipeline` can pick them up. The binary is also copied but stays gitignored by `/push`'s rules.

A symlink from the campaign back to the poc run is also created for traceability:

```bash
ln -sf "$(realpath ${WORK_DIR})" "${CAMPAIGN_DIR}/lab/poc-link"
```

### 6.4 Console Summary

```
═══════════════════════════════════════════════════════════════
  POC COMPLETE — <poc-slug>
═══════════════════════════════════════════════════════════════
  Verdict:       CLEAN — IMPROVED (2 cycles)
  Source:        <url>
  Language:      C++ (Windows PE)
  Toolchain:     mingw-w64 on attacker
  Binary:        poc.exe (47,104 B, SHA256 abc123...)

  AV History:
    Cycle 0:     HARD-FLAG — HackTool:Win64/Malgent!AMTB
    Cycle 1:     SOFT-FLAG — Trojan:Win32/Wacatac.B!ml
    Cycle 2:     CLEAN

  Output dir:    poc/<slug>-<ts>/
  Report:        poc/<slug>-<ts>/poc_report.md
  Source:        poc/<slug>-<ts>/src/
  Improved:      poc/<slug>-<ts>/improved/
  Binary:        poc/<slug>-<ts>/build/ (gitignored)
  Evidence:      poc/<slug>-<ts>/evidence/

  Cleanup:       victim clean, attacker clean, inference clean
═══════════════════════════════════════════════════════════════
```

---

## SAFETY CONSTRAINTS

| Constraint | Enforcement |
|------------|-------------|
| Binaries gitignored | `poc/*/build/*.exe` etc in `.gitignore`. Source + improved source + evidence + reports ARE tracked. |
| Defender stays ON | No skill-initiated exclusions or disables. If Defender flags the binary, that's the signal the improve loop acts on. |
| Cleanup mandatory | `C:\Users\Public\poc\` on victim is wiped after every run |
| No persist | PoC binaries are not registered as services, Run keys, or scheduled tasks |
| Time-boxed execution | Default 60s timeout; `--timeout N` to override (max 300s) |
| Network boundary | PoCs that need a callback target use attacker (${ATTACKER_IP}) |
| Output directory is persistent | Everything in `poc/<slug>/` is kept for reproducibility; only binaries are gitignored |

---

## ANTI-PATTERNS

- **Writing exploit code from scratch.** `/poc` takes existing source and makes it run. It does NOT generate new exploits.
- **Disabling Defender to make the binary run.** The point is to make the binary survive WITH Defender on. If the operator needs to test with Defender off, they do that out-of-band.
- **Committing compiled binaries to git.** Binaries live in `poc/<slug>/build/` (gitignored by `.gitignore` patterns). Source, improved source, evidence, and reports in the same `poc/<slug>/` directory ARE git-tracked — they are the skill's deliverables.
- **Running PoCs that target production systems.** The execution target is victim (lab) or attacker (lab). Never a real target. PoCs that need a vulnerable service should have that service set up on the lab hosts first.
- **Infinite improve loops.** The cycle cap is hard (default 3, max 10). Some binaries are structurally un-evadable at the current model's capability — accept the verdict and move on.
- **Skipping the AV-verdict capture.** Even if `--no-improve` is set, always capture the Defender events. That's the detection-engineering value.

---

## INVOCATION PATTERNS

| Invocation | Behavior |
|------------|----------|
| `/poc https://github.com/user/cve-2024-xxxx` | Clone, auto-detect, build, run, improve if flagged |
| `/poc ./exploits/my-poc.c` | Local source, same flow |
| `/poc https://example.com/poc.c --platform windows --toolchain vs` | Force VS build on victim |
| `/poc https://github.com/user/repo --build-only` | Build but don't execute |
| `/poc https://github.com/user/repo --no-improve` | Build + run, report verdict, don't iterate |
| `/poc https://github.com/user/repo --max-cycles 5` | Up to 5 improve iterations |
| `/poc https://github.com/user/repo --campaign 2026-04-16-hive-modern-attack-techniques` | Link output to campaign |
| `/poc https://github.com/user/repo --dry-run` | Analyze only, show build plan |
| `/poc https://github.com/user/repo --run-args "--target ${ATTACKER_IP}"` | Pass args to the built binary |
| `/poc https://github.com/user/repo --timeout 120` | 2-minute execution timeout |
