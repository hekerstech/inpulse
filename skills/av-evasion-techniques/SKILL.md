---
name: av-evasion-techniques
description: AV/EDR evasion knowledge base for the /improve skill. Covers shellcode loaders, process injection, syscall evasion, AMSI/ETW bypass, sleep obfuscation, sandbox detection, EDR unhooking, obfuscation, and tooling references. NOT invoked directly — referenced by /improve when composing prompts for the BugTraceAI model.
---

# AV/EDR Evasion Techniques — Knowledge Base v1.0

> **Purpose:** This document is a structured reference for the `/improve` skill. When `/improve` composes a prompt for the BugTraceAI model, it should consult the relevant sections here to select specific evasion techniques appropriate to the payload being improved. This is NOT a standalone skill — it is never invoked directly by the user.

---

## 1. SHELLCODE GENERATION AND TRANSFORMATION

### 1.1 Frameworks

| Tool | Language | Notes |
|------|----------|-------|
| msfvenom | — | Standard shellcode generator. Use `--format raw` for position-independent shellcode. |
| Sliver | Go | `generate beacon --format shellcode` produces raw PIC shellcode (~19MB for HTTP beacon). |
| Cobalt Strike | Java | Generates stageless/staged shellcode via Artifact Kit. |
| Havoc | C/Go | Demon agent supports shellcode output. |

### 1.2 PE-to-Shellcode Conversion

| Tool | Method |
|------|--------|
| **Donut** | Converts .NET assemblies, PE, DLL to PIC shellcode. Supports compression (aPLib, LZNT1), encryption (AES-128-CTR), bypass for AMSI/WLDP/ETW. Use `-e 3` for random key AES. |
| **pe_to_shellcode** | Adds PIC stub to PE; output is a valid PE that also runs as shellcode. |
| **sRDI** (shellcode Reflective DLL Injection) | Converts DLL to PIC shellcode via reflective loader stub. |

### 1.3 Shellcode Encryption

| Method | Implementation | Detection Risk |
|--------|---------------|----------------|
| **XOR** | Single-byte or multi-byte key. Simple but effective for static signature evasion. Decrypt at runtime before injection. | Low entropy change; easy to brute-force key. |
| **AES-256-CBC/CTR** | Use OS crypto APIs (BCryptEncrypt) or embedded implementation. Key derived from environment (hostname, username, CPUID). | Higher entropy blob; pair with entropy reduction. |
| **RC4** | Lightweight stream cipher. Common in real malware (APT29, FIN7). | Recognizable if key is adjacent to ciphertext. |
| **ChaCha20** | Modern stream cipher. Less common in malware = fewer signatures. | — |

---

## 2. LOADERS AND DROPPERS

### 2.1 Loader Languages (ranked by AV detection rate, low to high)

| Language | Strengths | Weaknesses |
|----------|-----------|------------|
| **Nim** | Compiles to C; small binaries; good Win32 FFI; low detection rate. | Smaller community; fewer examples. |
| **Rust** | Memory safety; complex binaries confuse static analysis; growing offensive use. | Large binaries; steep learning curve. |
| **Go** | Cross-compile; large binaries dilute signatures; easy C interop via cgo. | Large default binary size (~7MB+). |
| **C/C++** | Full control; smallest binaries; direct API access. | Well-understood by AV; more signatures exist. |
| **Crystal** | Ruby-like syntax; compiles to native; very rare in malware. | Limited Windows support. |
| **.NET (C#)** | Rich API; reflection; emit IL at runtime. | Heavily monitored by AMSI; JIT artifacts. |

### 2.2 Loader Patterns

**Staged loader:** Downloads shellcode from C2 at runtime. Smaller on-disk footprint. Risk: network signature.

**Stageless loader:** Embeds encrypted shellcode in PE resource section (.rsrc), overlay, or data section. Larger binary. Risk: entropy analysis.

**Sideload loader:** DLL placed next to legitimate EXE that loads it via search-order hijack (T1574.002). The EXE is signed, the DLL is not — but the process tree looks benign.

---

## 3. STATIC EVASION

### 3.1 String Obfuscation

- **Compile-time encryption:** XOR/AES strings at compile time, decrypt at runtime. Prevents static string extraction.
- **Stack strings:** Build strings character-by-character on the stack instead of storing in .rdata.
- **Hash-based API resolution:** Hash function names (djb2, CRC32, FNV-1a) and resolve at runtime via PEB walking. Eliminates IAT entries for suspicious APIs.

### 3.2 Import Address Table (IAT) Hiding

- **Dynamic resolution via GetProcAddress:** Load DLLs with `LoadLibraryA`, resolve functions with `GetProcAddress`. Only kernel32!LoadLibraryA and kernel32!GetProcAddress appear in IAT.
- **PEB walking:** Traverse `PEB->Ldr->InMemoryOrderModuleList` to find module base addresses without any API calls. Resolve exports by walking the PE export directory.
- **API hashing:** Combine PEB walking with hash comparison to resolve exports by hash value instead of string name.

### 3.3 Entropy Management

High-entropy encrypted payloads trigger static analysis. Mitigations:
- **Shelltropy:** Encode shellcode as English words from a dictionary, decode at runtime. Dramatically lowers Shannon entropy.
- **Padding with legitimate data:** Append chunks of legitimate DLL code or string tables.
- **Resource embedding:** Store encrypted payload in PE resource section among legitimate resources (icons, version info, manifests).

### 3.4 Code Signing

- **Self-signed certificates:** Some AV engines reduce scrutiny on signed binaries.
- **Signature cloning (SigThief):** Copy the Authenticode signature from a legitimate Microsoft binary. The signature won't verify, but some AV only checks presence, not validity.
- **Timestamping:** Use a legitimate timestamping server to make the signature appear more credible.
- **Catalog signing abuse:** Leverage Windows catalog files for implicit trust.

### 3.5 Packing and Crypters

| Tool | Technique |
|------|-----------|
| **UPX** | Standard packer. Heavily signatured — use only as a base, then modify headers. |
| **Themida/VMProtect** | Commercial protectors. Virtualisation-based obfuscation. Suspicious but effective. |
| **Custom packers** | XOR/AES-encrypt .text section, add unpacking stub. Most effective when unique. |

---

## 4. DYNAMIC EVASION

### 4.1 Direct and Indirect Syscalls

**Problem:** EDR hooks user-mode API functions (ntdll.dll) to monitor behavior. Calling `NtAllocateVirtualMemory` through ntdll hits the hook.

**Direct syscalls:** Execute the `syscall` instruction directly with the correct SSN (System Service Number) in EAX, bypassing ntdll entirely.

| Tool | Method | Notes |
|------|--------|-------|
| **SysWhispers2** | Embedded syscall stubs in .asm files. SSNs sorted at compile time. | Detectable via `syscall` instruction outside ntdll memory range. |
| **SysWhispers3** | Four modes: (1) **embedded** — inline `syscall` in .asm; (2) **egg-hunter** — runtime SSN resolution from ntdll; (3) **jumper** — `jmp` to ntdll's `syscall` instruction (avoids out-of-range detection); (4) **jumper-randomized** — same but randomizes which ntdll function's `syscall` gadget is used per call. |
| **Hell's Gate** | Runtime SSN resolution by reading ntdll's .text section for `mov eax, SSN` patterns. Works even if ntdll is hooked (reads bytes before the hook). |
| **Halo's Gate** | Extension of Hell's Gate — if the target function is hooked, walk to neighboring syscall stubs (±1, ±2...) and calculate the target SSN by offset. |
| **Tartarus' Gate** | Further extension — handles cases where neighboring stubs are also hooked. |
| **RecycledGate** | Reuses existing `syscall;ret` gadgets in ntdll rather than embedding its own. |

**Indirect syscalls:** Set up arguments and SSN, then `jmp` into ntdll's legitimate `syscall` instruction. The return address on the stack points to ntdll, evading call-stack analysis.

### 4.2 AMSI Bypass (Anti-Malware Scan Interface)

AMSI intercepts script content (PowerShell, VBScript, JScript, .NET) before execution.

**Memory patching (AmsiScanBuffer):**
```c
// Patch AmsiScanBuffer to return E_INVALIDARG (0x80070057)
// Bytes: B8 57 00 07 80 C3 (mov eax, 0x80070057; ret)
HMODULE hAmsi = LoadLibraryA("amsi.dll");
void *pAmsiScanBuffer = GetProcAddress(hAmsi, "AmsiScanBuffer");
DWORD oldProtect;
VirtualProtect(pAmsiScanBuffer, 6, PAGE_EXECUTE_READWRITE, &oldProtect);
memcpy(pAmsiScanBuffer, "\xB8\x57\x00\x07\x80\xC3", 6);
VirtualProtect(pAmsiScanBuffer, 6, oldProtect, &oldProtect);
```

**Alternative AMSI bypasses:**
- Patch `AmsiOpenSession` to return error
- Unhook `amsi.dll` by reloading clean copy from disk
- Set `amsiInitFailed` field in the AMSI context to force failure
- CLR hooking to prevent AMSI provider registration

### 4.3 ETW Bypass (Event Tracing for Windows)

ETW feeds telemetry to EDR and Defender. Patching disables runtime visibility.

**Patch EtwEventWrite:**
```c
// Patch ntdll!EtwEventWrite to return immediately
// Bytes: C2 14 00 (ret 0x14 — cleans 5 DWORDs from stack, matching calling convention)
void *pEtw = GetProcAddress(GetModuleHandleA("ntdll.dll"), "EtwEventWrite");
DWORD oldProtect;
VirtualProtect(pEtw, 3, PAGE_EXECUTE_READWRITE, &oldProtect);
memcpy(pEtw, "\xC2\x14\x00", 3);
VirtualProtect(pEtw, 3, oldProtect, &oldProtect);
```

**Additional targets:** `EtwEventWriteFull`, `EtwEventWriteEx`, `NtTraceEvent` (kernel-level).

### 4.4 EDR Unhooking

EDR products hook ntdll.dll (and sometimes kernel32/kernelbase) by overwriting function prologues with `jmp` instructions to their monitoring DLLs.

**Methods to restore clean copies:**

| Method | Technique |
|--------|-----------|
| **Disk read** | Read `C:\Windows\System32\ntdll.dll` from disk, map it manually, copy clean `.text` section over the hooked in-memory copy. |
| **KnownDLLs** | Open `\KnownDlls\ntdll.dll` via `NtOpenSection` + `NtMapViewOfSection`. This is the cached clean copy Windows uses for new processes. |
| **Suspended process** | Spawn a suspended child process, read its ntdll (which is clean before EDR injects), copy `.text` section to current process. |
| **Direct file mapping** | `NtCreateFile` + `NtCreateSection` + `NtMapViewOfSection` on ntdll.dll — maps a fresh, unhooked copy. |

**ScareCrow** automates this: loads a clean ntdll copy, replaces hooked `.text` section, then executes shellcode through the restored APIs.

### 4.5 Sleep Obfuscation

Memory scanners detect injected shellcode by scanning RWX/RX regions. Sleep obfuscation hides the payload during sleep intervals.

| Technique | Method |
|-----------|--------|
| **Ekko** | Before sleep: encrypt shellcode region with `SystemFunction032` (RC4), set page to `PAGE_NOACCESS`, queue APC to `NtContinue` with timer. On wake: decrypt, restore RX, resume. |
| **Foliage** | Similar to Ekko but uses `NtApcQueueWorkerItem` for APC delivery — works without creating new threads. |
| **DeathSleep** | Terminates the executing thread entirely. Before termination: saves full context (`RtlCaptureContext`), encrypts all RW/RX regions, sets a thread-pool timer callback that decrypts and calls `NtContinue` to resume. The process has zero executable injected memory during sleep. |

### 4.6 Delayed Execution / Sandbox Evasion

Sandboxes typically run samples for 2-5 minutes. Delaying execution past this window evades dynamic analysis.

**Timing-based:**
- `NtDelayExecution` / `Sleep` — trivially detected; sandbox can fast-forward.
- **API flooding:** Call thousands of benign APIs (file enumeration, registry reads) to consume sandbox time without an obvious sleep call.
- **Time-bomb:** Check system time; only execute after a specific date.

**Environment checks (T1497):**
- CPU count: `GetSystemInfo` → `dwNumberOfProcessors >= 2` (sandboxes often have 1 CPU).
- RAM: `GlobalMemoryStatusEx` → `ullTotalPhys >= 2GB`.
- Disk size: `GetDiskFreeSpaceExA` → total > 60GB.
- Process count: `CreateToolhelp32Snapshot` → > 50 processes.
- Username: Avoid "john", "malware", "sandbox", "virus", "sample".
- Computer name: Avoid "DESKTOP-" patterns common in automated sandboxes.
- Screen resolution: `GetSystemMetrics(SM_CXSCREEN)` → > 800 pixels.
- Recent files: Check `%APPDATA%\Microsoft\Windows\Recent` — real systems have dozens.
- Mouse movement: `GetCursorPos` in a loop — real users move the mouse.
- USB history: Check `HKLM\SYSTEM\CurrentControlSet\Enum\USB` — real machines have USB history.
- **CPUID timing:** `rdtsc` before and after `cpuid` — hypervisors add measurable overhead (~100+ cycle delta).

---

## 5. PROCESS INJECTION TECHNIQUES

### 5.1 Classic Remote Thread Injection (T1055.003)

```
OpenProcess → VirtualAllocEx(RW) → WriteProcessMemory → VirtualProtectEx(RX) → CreateRemoteThread/NtCreateThreadEx
```
- Use RW→RX transition (not RWX) to avoid `PAGE_EXECUTE_READWRITE` alerts.
- Prefer `NtCreateThreadEx` over `CreateRemoteThread` — fewer EDR hooks.
- Target processes: `RuntimeBroker.exe`, `explorer.exe`, `svchost.exe`, `sihost.exe`.

### 5.2 APC Injection (T1055.004)

```
OpenProcess → VirtualAllocEx → WriteProcessMemory → QueueUserAPC(target_thread)
```
- APC executes when thread enters alertable wait state (`SleepEx`, `WaitForSingleObjectEx`).
- **Early Bird variant:** Create suspended process, inject, queue APC to main thread, resume. APC fires before EDR hooks are installed.

### 5.3 Process Hollowing (T1055.012)

```
CreateProcess(SUSPENDED) → NtUnmapViewOfSection → VirtualAllocEx(ImageBase) → WriteProcessMemory(headers + sections) → SetThreadContext(EIP/RIP = entry) → ResumeThread
```
- Must handle relocations if `ImageBase` differs.
- Target: create `svchost.exe` suspended, hollow it, replace with payload PE.

### 5.4 Thread Hijacking

```
OpenThread(SUSPEND_RESUME) → SuspendThread → GetThreadContext → VirtualAllocEx → WriteProcessMemory → SetThreadContext(RIP = shellcode) → ResumeThread
```
- No new thread created — evades thread-creation monitoring.
- Risk: target thread may be in a state that crashes on context switch.

### 5.5 DLL Injection (T1055.001)

```
OpenProcess → VirtualAllocEx(path) → WriteProcessMemory(dll_path) → CreateRemoteThread(LoadLibraryA, path)
```
- Classic but heavily monitored. Use for legitimacy when the DLL is plausible.

### 5.6 Module Stomping / Phantom DLL Hollowing

- Load a legitimate DLL (e.g., `amsi.dll`) into the target process.
- Overwrite its `.text` section with shellcode.
- Execute from the legitimate module's memory range — call stack shows a known DLL.

### 5.7 Process Doppelganging (T1055.013)

```
NtCreateTransaction → CreateFileTransacted(write PE) → NtCreateSection(from transacted file) → NtRollbackTransaction → NtCreateProcessEx(from section)
```
- The file never exists on disk (transaction is rolled back).
- Creates a process from a section that has no file backing.

---

## 6. TOOLING REFERENCE

### 6.1 Offensive Frameworks

| Tool | Purpose | Key Feature |
|------|---------|-------------|
| **ScareCrow** | Loader generator | EDR unhooking + code signing + AMSI/ETW patch + 6 loader types (wscript, msiexec, control, rundll32, binary, dll). Encryption: AES, RC4, ELZMA. |
| **Freeze** | Shellcode loader | Suspended-process ntdll restoration + ASLR exploitation + ETW patching + AES-256 encryption + direct syscalls. |
| **Donut** | PE→shellcode | .NET/PE/DLL to PIC shellcode with compression + AES encryption + AMSI/WLDP/ETW bypass. |
| **Nimcrypt2** | Nim packer | AES-encrypted shellcode, direct syscalls (GetSyscallStub), sandbox checks, unhooking, Ekko sleep obfuscation. |
| **Mangle** | PE manipulation | Remove known signatures, manipulate Rich header, modify timestamps, strip debug info. |
| **SignThief** | Signature cloning | Copy Authenticode signatures between PEs. |

### 6.2 Build Pipeline Integration

When `/improve` selects a technique from this knowledge base, the build pipeline (`build_and_stage.sh`) may need updates:

| Technique | Build Requirement |
|-----------|-------------------|
| PE resource embedding | `windres payload.rc -o payload.o` before gcc link |
| Direct syscalls (.asm stubs) | NASM: `nasm -f win64 syscalls.asm -o syscalls.o` |
| Nim loader | `nim c --cpu:amd64 --os:windows -d:mingw` |
| Rust loader | `cargo build --target x86_64-pc-windows-gnu --release` |
| .NET assembly | `mcs -target:library` or `dotnet publish` |

---

## 7. TECHNIQUE SELECTION GUIDE

When `/improve` is deciding which evasion techniques to apply, use this decision tree:

```
Is the payload flagged by Defender?
├── YES — static detection (file on disk triggers alert)
│   ├── Check entropy → if high, apply entropy reduction (Shelltropy, padding)
│   ├── Check IAT → if suspicious imports visible, apply dynamic resolution / API hashing
│   ├── Check strings → if lab-tells / debug strings, apply string obfuscation
│   └── Check signatures → if known packer/tool signature, rewrite loader or use custom crypter
│
├── YES — behavioral detection (runs then gets killed)
│   ├── Process injection flagged → switch injection method (APC, hollowing, thread hijack)
│   ├── API call sequence flagged → use direct/indirect syscalls for critical calls
│   ├── Memory pattern flagged → add sleep obfuscation (Ekko/DeathSleep)
│   └── ETW/AMSI telemetry → patch EtwEventWrite and/or AmsiScanBuffer before payload
│
└── NO — improve for realism
    ├── Add anti-sandbox checks appropriate to threat actor profile
    ├── Replace obvious stub patterns with production-grade equivalents
    └── Add appropriate TTP comments for new techniques
```

### 7.1 Priority Matrix

| Technique | Impact on Detection | Implementation Complexity | Recommended When |
|-----------|--------------------|--------------------------|--------------------|
| XOR/AES shellcode encryption | High (static) | Low | Always for embedded shellcode |
| Dynamic API resolution | High (static) | Medium | When IAT shows suspicious imports |
| AMSI bypass | High (dynamic) | Low | .NET or PowerShell payloads |
| ETW bypass | Medium (dynamic) | Low | Any payload running in monitored process |
| Direct syscalls | High (dynamic) | High | When specific NT APIs are hooked |
| Sleep obfuscation | Medium (dynamic) | High | Long-running implants/beacons |
| Process hollowing | Medium (dynamic) | Medium | When CRT injection is detected |
| EDR unhooking | High (dynamic) | Medium | When multiple API hooks detected |
| Entropy reduction | Medium (static) | Low | Large encrypted payloads |
| Code signing | Low-Medium (static) | Low | Optional realism improvement |

---

## 8. KNOWN DEFENDER BEHAVIORAL SIGNATURES (as of 2026-Q2)

These are behavioral patterns known to trigger Defender, based on lab observations:

| Trigger | Signature Family | Evasion |
|---------|-----------------|---------|
| Sliver DLL loaded directly | Trojan:Win64/Sliver | Don't use DLL format; use shellcode + loader |
| Sliver EXE process | Trojan:Win64/Sliver | Use shellcode injected into legitimate process |
| RWX memory allocation + thread creation | Behavior:Win32/Injection | Use RW→RX transition; prefer NtCreateThreadEx |
| CreateRemoteThread into explorer.exe | Behavior:Win32/RemoteThread | Use APC injection or NtCreateThreadEx |
| Unbacked executable memory in svchost | Behavior:Win32/SuspiciousMemory | Target RuntimeBroker.exe or sihost.exe instead |
| PowerShell -enc with suspicious decoded content | Behavior:Win32/PSObfuscation | Avoid -enc; use cradle or AMSI bypass first |
| WinInet callbacks from unsigned DLL | Behavior:Win32/SuspiciousNetwork | Use WinHTTP or raw sockets; or inject into signed process |
