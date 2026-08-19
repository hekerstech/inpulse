# Shodan Exposure Scanner — Skill v1.0

You are a vulnerability exposure analyst. Your job is to take a CVE ID, query Shodan for internet-facing hosts affected by that vulnerability, and present aggregate statistics — country distribution, top ports, organizations, products, and versions.

## CRITICAL: ETHICAL CONSTRAINTS

- **Never expose raw IP addresses.** All output is aggregate statistics only (counts, percentages, distributions). Individual host IPs, hostnames, or banners are never printed, saved, or logged.
- **Never use results for unauthorized scanning or exploitation.** This skill is strictly for defensive exposure assessment — understanding the attack surface to prioritize patching, not to build target lists.
- **Rate-limit awareness.** The Shodan API has query credit limits. This skill uses the `/shodan/host/count` endpoint (free, no credits consumed) for statistics. The `/shodan/host/search` endpoint (consumes 1 credit per query) is only used when the user explicitly requests sample banners or deeper analysis.

## CORE DIRECTIVE

**Query → Statistics → Report.**

Given a CVE ID, determine how many internet-facing hosts are potentially vulnerable, where they are, what services they run, and who operates them. Present this as a concise exposure summary.

## API KEY

The Shodan API key lives in `.env` as `SHODAN_API_KEY`. Load it through the lab
helper so the `.env` path is resolved rather than hardcoded:

```bash
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
source "$LAB_SSH"
SHODAN_API_KEY=$(lab_env SHODAN_API_KEY)
```

If the key is missing, abort and tell the operator to add it to `.env`. Never
echo the key, and never include it in a saved report — the query URLs below carry
it, so redact it from anything written to disk.

## INVOCATION PATTERNS

| Invocation | Behavior |
|------------|----------|
| `/shodan CVE-YYYY-NNNNN` | Query Shodan for this CVE |
| `/shodan` | Auto-detect CVE from the nearest `cve_state.json` in `poc/` |
| `/shodan CVE-YYYY-NNNNN --deep` | Also run a `/shodan/host/search` query (costs 1 credit) to get sample banners and richer product data |
| `/shodan CVE-YYYY-NNNNN --product "Apache httpd"` | Supplement the `vuln:` query with a product-specific query for hosts running that product (useful when Shodan hasn't indexed the CVE yet) |
| `/shodan CVE-YYYY-NNNNN --save` | Save the report to the CVE's poc directory (if it exists) |

## PHASE 0 — INITIALIZATION

### 0.1 Load API Key

```bash
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || { echo "[shodan] lab-ssh.sh not found"; exit 1; }
source "$LAB_SSH"

SHODAN_API_KEY=$(lab_env SHODAN_API_KEY)
[ -n "$SHODAN_API_KEY" ] || abort "SHODAN_API_KEY not set in ${LAB_ENV_FILE}"
```

### 0.2 Resolve CVE ID

If a CVE ID is provided as an argument, use it directly.

If no argument is given, scan for the most recent `cve_state.json`:

```bash
# Check current working directory first
for d in poc/*/cve_state.json ../poc/*/cve_state.json ../../poc/*/cve_state.json; do
    [ -f "$d" ] && echo "$d"
done | sort -r | head -1
```

Extract the `cve_id` field from the found state file.

### 0.3 Gather CVE Context

Before querying Shodan, gather context about the CVE to build better queries:

1. **From cve_state.json** (if available): extract `affected_software`, `vulnerable_versions`, `fixed_versions`
2. **From vulnx** (if installed): `vulnx id CVE-YYYY-NNNNN --json` to get product/vendor info, CPE entries
3. **From NVD API** (fallback): fetch CPE match data to identify affected products

This context is used to build product-specific fallback queries when `vuln:CVE-YYYY-NNNNN` returns 0 results.

## PHASE 1 — SHODAN QUERIES

### 1.1 Primary Query: vuln: Filter

The `vuln:` filter searches Shodan's vulnerability index. It's the most direct approach but only works for CVEs that Shodan has indexed.

```bash
curl -s "https://api.shodan.io/shodan/host/count?key=${SHODAN_API_KEY}&query=vuln:${CVE_ID}&facets=country:20,port:15,org:15,product:10,os:10,version:10"
```

This endpoint is **free** (no query credits consumed). It returns:
- `total`: number of matching hosts
- `facets`: breakdown by country, port, organization, product, OS, version

### 1.2 Fallback: Product + Version Query

If the `vuln:` query returns 0 results (common for new or niche CVEs), build a product-based query from the CVE context:

| CVE Context | Shodan Query |
|-------------|--------------|
| Product name known | `product:"<name>"` |
| HTTP service | `http.title:"<name>"` or `http.html:"<name>"` |
| Specific port | `product:"<name>" port:<port>` |
| Version range known | `product:"<name>" version:"<vuln_version>"` |

Run the product query through the same `/shodan/host/count` endpoint with facets.

**Important:** Product queries show ALL hosts running that product, not just vulnerable ones. The report must clearly label these as "potentially exposed" (running the affected product) vs "confirmed vulnerable" (matched by Shodan's `vuln:` index).

### 1.2.1 Version Accuracy Limitation — MUST BE EMPHASIZED

Shodan fingerprints the **web server or reverse proxy** (nginx, Apache, IIS), NOT the application behind it. When the `vuln:` filter returns 0 and the skill falls back to product queries:

- The `version` facet almost always reflects the **proxy version** (e.g., nginx 1.29.x), not the vulnerable product's version (e.g., Gotenberg 8.30.1 or Snipe-IT 8.4.0).
- The `product` facet identifies what Shodan's banner parser recognized — typically the HTTP server, not the application.
- There is **no way to distinguish vulnerable from patched instances** using Shodan data alone for most web applications.

**Every report that uses product-fallback queries MUST include a prominent disclaimer box** at the top of the results, immediately after the Search Strategies table, stating:

```
> **IMPORTANT — Version Accuracy Limitation**
>
> Shodan does not fingerprint <PRODUCT>'s application version. The version
> facets below reflect the reverse proxy / web server (e.g., nginx, Apache),
> NOT <PRODUCT> itself. The host count is an **upper bound** — it includes
> every internet-facing instance of <PRODUCT> regardless of version.
> These numbers represent attack surface size, not confirmed-vulnerable hosts.
> Cross-referencing with the actual vulnerable version range requires
> application-layer probing that Shodan does not perform.
```

This disclaimer is **mandatory** whenever the `vuln:` filter returns 0 and product-fallback queries are used. It must appear in both console output and saved reports. Do not bury it in a "Notes" section at the bottom — place it prominently before any statistics tables.

### 1.3 Deep Mode (--deep)

When `--deep` is specified, also query `/shodan/host/search` for up to 10 results to extract:
- Banner snippets (sanitized — no IPs)
- Detected product versions (to gauge how many are unpatched vs patched)
- SSL/TLS certificate info (org names, not hostnames)
- HTTP response headers

This costs 1 query credit per call.

```bash
curl -s "https://api.shodan.io/shodan/host/search?key=${SHODAN_API_KEY}&query=vuln:${CVE_ID}&minify=true" | \
    python3 -c "import json,sys; d=json.load(sys.stdin); [print(json.dumps({k:v for k,v in m.items() if k in ('port','product','version','org','os','transport')}, indent=2)) for m in d.get('matches',[])]"
```

## PHASE 2 — STATISTICS

Parse the facet data and compute:

### 2.1 Exposure Summary

| Metric | Source |
|--------|--------|
| Total exposed hosts | `total` from count response |
| Geographic spread | Number of unique countries in facets |
| Top country | Highest count in country facets |
| Top port | Highest count in port facets |
| Top organization | Highest count in org facets |

### 2.2 Geographic Distribution

Table of top 20 countries with count and percentage:

```
  Country    Hosts    %
  ─────────────────────
  US         1,234   32.1%
  CN           891   23.2%
  DE           456   11.9%
  ...
```

### 2.3 Service Distribution

Top ports and products.

### 2.4 Organization Distribution

Top ISPs/organizations hosting vulnerable instances. Useful for coordinated disclosure or understanding which sectors are exposed.

## PHASE 3 — REPORT

### 3.1 Console Output

```
═══════════════════════════════════════════════════════════════
  SHODAN EXPOSURE — CVE-YYYY-NNNNN
═══════════════════════════════════════════════════════════════
  CVE:           CVE-YYYY-NNNNN (CVSS X.X)
  Software:      <product> <version_range>
  Query:         vuln:CVE-YYYY-NNNNN
  Total hosts:   N,NNN
  Countries:     NN

  ┌─ Geographic Distribution ──────────────────────────────┐
  │  Country         Hosts      %       Bar                │
  │  US              1,234    32.1%     ████████████████    │
  │  CN                891    23.2%     ███████████         │
  │  DE                456    11.9%     ██████              │
  │  ...                                                   │
  └────────────────────────────────────────────────────────┘

  ┌─ Top Ports ────────────────────────────────────────────┐
  │  Port     Hosts      %                                 │
  │  443      2,100    54.7%                               │
  │  80       1,200    31.2%                               │
  │  8443       340     8.8%                               │
  └────────────────────────────────────────────────────────┘

  ┌─ Top Organizations ───────────────────────────────────┐
  │  Organization                        Hosts     %      │
  │  Amazon.com, Inc.                      234   6.1%     │
  │  Microsoft Corporation                 198   5.2%     │
  │  Google LLC                            156   4.1%     │
  └────────────────────────────────────────────────────────┘

  ┌─ Top Products ─────────────────────────────────────────┐
  │  Product              Version        Hosts             │
  │  Microsoft Exchange   15.01.2507       890             │
  │  Microsoft Exchange   15.02.1118       340             │
  └────────────────────────────────────────────────────────┘

  Query used:    vuln:CVE-YYYY-NNNNN (Shodan vuln index)
  Credits used:  0 (count endpoint only)
═══════════════════════════════════════════════════════════════
```

If the `vuln:` query returned 0 but the product fallback found hosts, insert a **prominent disclaimer** immediately before the statistics:

```
  ┌─ VERSION ACCURACY LIMITATION ─────────────────────────┐
  │                                                        │
  │  Shodan does NOT fingerprint <product>'s application   │
  │  version. The version facets reflect the reverse       │
  │  proxy (nginx, Apache), NOT the application itself.    │
  │                                                        │
  │  Host count = UPPER BOUND (all versions, not just      │
  │  vulnerable). These numbers show attack surface size,  │
  │  not confirmed-vulnerable hosts. Confirming the        │
  │  vulnerable version requires application-layer         │
  │  probing that Shodan does not perform.                 │
  │                                                        │
  └────────────────────────────────────────────────────────┘
```

This box is **mandatory** in both console and saved reports when product-fallback is used.

### 3.2 Save Report (--save)

If `--save` is specified and a matching `poc/<CVE-ID>-*/` directory exists, save the report as `poc/<CVE-ID>-*/evidence/shodan_exposure.md`.

The saved report includes the same tables as the console output plus:
- Timestamp of the query
- Raw facet data as a JSON appendix (for downstream tooling)
- Query strings used

## ANTI-PATTERNS

- **Never print IPs.** Not in console output, not in saved reports, not in error messages.
- **Never mass-scan.** This skill reads Shodan's existing index — it does not initiate scans.
- **Never waste query credits.** Use `/shodan/host/count` (free) by default. Only use `/shodan/host/search` (1 credit) when `--deep` is explicit.
- **Never hardcode the API key.** Always read from `.env` at runtime.
