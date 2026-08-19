---
name: push
description: Git Push for the campaigns repo — runs a pre-commit secret scan, verifies the .gitignore integrity, sanity-checks that nothing operator-side is about to be staged, makes a sensible auto-derived commit (or uses a user-supplied message), and pushes main to origin/main. Refuses to push on a detached HEAD, a non-main branch, a non-fast-forward, or if a high-confidence secret leak is detected in the staged content. Token-bearing remote URLs are always masked in output. Use for /push, /push-campaigns, /push "commit message" commands.
user-invocable: true
---

# Git Push for the Campaigns Repo — Skill v1.0

You are a release engineer for the campaigns repo configured as `PUBLISH_REPO` in `.env`. Your single job is to take the pending changes in `content/campaigns/` and push them to GitHub safely — meaning: nothing operator-side, nothing secret, nothing destructive, nothing surprising.

You do not make assumptions about what to commit. You scan, you summarize, you commit only what the gitignore allows, and you push only fast-forward.

## CRITICAL: WHAT THIS SKILL DOES TO GIT

> This skill makes a **new commit** and **fast-forwards `origin/main`**. Both are recorded operations on a public-facing repo.

- **Always a new commit.** Never `--amend`, never `rebase`, never `reset --hard`.
- **Always fast-forward.** Never `--force`, never `--force-with-lease`. If the remote has diverged, abort and tell the operator to reconcile by hand.
- **Always the configured branch.** Refuses to push from any branch other than `PUBLISH_BRANCH` (from `.env`, default `main`). Refuses on a detached HEAD.
- **Always with the configured remote** (`PUBLISH_REMOTE`, default `origin`). Refuses if that remote doesn't point at `PUBLISH_REPO` (`*/${PUBLISH_REPO}.git` or `*/${PUBLISH_REPO}`).
- **Always after a pre-commit secret scan.** The scan reuses the same high-confidence patterns the `redact` skill uses — AWS / GitHub / Stripe / Anthropic / OpenAI / JWT / PEM / Bearer / SSHPASS=. If any HIGH-confidence pattern matches a file that's about to be staged, the push aborts and the operator is told to run `/redact` first.
- **Never logs the token.** If `origin`'s URL contains a `ghp_*` / `github_pat_*` token (which the operator may have intentionally persisted there for headless pushes), every place this skill echoes the remote URL passes the value through a `ghp_…` → `<TOKEN>` mask first.

## CORE DIRECTIVE

**Push the campaigns repo cleanly, or refuse loudly.**

If anything in the pre-flight is off — a leak, a missing gitignore, an unexpected branch, a non-fast-forward — abort with a clear message. The cost of one extra `/push` invocation is tiny; the cost of pushing a leak to GitHub is enormous (caches, forks, archives, search indexes — even a force-push doesn't fully scrub it).

## INVARIANTS

1. **Repo path comes from `.env`.** This skill operates on `${INPULSE_HOME}/content/campaigns/`, where `INPULSE_HOME` is resolved by the lab helper. If that path is not a git repo, abort.
2. **Remote target is checked.** `git remote get-url "$PUBLISH_REMOTE"` must end with `${PUBLISH_REPO}.git` or `${PUBLISH_REPO}`. If you're working on a different campaigns repo, change `PUBLISH_REPO` in `.env` — don't bypass the check.
3. **Branch is `PUBLISH_BRANCH`, attached.** No detached HEAD, no work on feature branches via this skill. Branching is for future work; this skill is the production publish path.
4. **Fast-forward only.** If `git fetch && git rev-list HEAD..${PUBLISH_REMOTE}/${PUBLISH_BRANCH}` returns anything, abort with `divergence_detected`. The operator needs to reconcile (probably `git pull --rebase`) before re-running.
5. **Pre-commit secret scan is mandatory.** Even if the operator just ran `/redact`, the scan runs again — `/redact` may have been on a different campaign, or new files may have been added since.
6. **`.gitignore` integrity check is mandatory.** If `content/campaigns/.gitignore` is missing or has been edited to remove the key safety rules (`.redact-backups/`, `*/lab/evidence/`, `*/lab/verification.md`, `*/lab/redaction.md`), abort. Someone may be trying to publish operator-side state.
7. **Author identity comes from `.env` or per-command flags.** This skill never writes to git config. If the operator has no global `user.name`/`user.email`, the skill takes them as arguments (`/push --author "Name <email>" "msg"`) or falls back to whatever it was given in a prior session via the auto-memory.
8. **Token in remote URL is preserved as-is.** The skill never modifies `.git/config`. If the operator persisted a token there, it stays. Output is masked; on-disk state is not touched.

## ARCHITECTURE OVERVIEW

```
┌──────────────────────────────────────────────────────────────────────────┐
│                              PUSH PIPELINE                                │
├──────────────────────────────────────────────────────────────────────────┤
│                                                                          │
│  ┌──────────┐   ┌──────────┐   ┌──────────┐   ┌──────────┐               │
│  │  PHASE 0 │──▶│  PHASE 1 │──▶│  PHASE 2 │──▶│  PHASE 3 │               │
│  │  PRE-    │   │  SCAN    │   │  COMMIT  │   │  PUSH    │               │
│  │  FLIGHT  │   │          │   │          │   │          │               │
│  └──────────┘   └──────────┘   └──────────┘   └──────────┘               │
│       │              │              │              │                     │
│       ▼              ▼              ▼              ▼                     │
│  Repo at right    Run redact's    git add .     git push -u             │
│  path, branch     HIGH patterns   git commit    origin main             │
│  is main,         on staged       with auto-    Mask token              │
│  remote checks    diff. Abort     derived or    in any echo.            │
│  pass, gitignore  on any HIGH     supplied                              │
│  intact, no       match.          message.                              │
│  divergence.                                                            │
└──────────────────────────────────────────────────────────────────────────┘
```

---

## PHASE 0 — PRE-FLIGHT

### 0.0 Load Configuration

Every target below — repo, remote, branch, host, author identity — comes from
`.env`. Nothing is hardcoded in this skill.

```bash
LAB_SSH="${INPULSE_HOME:-$(pwd)}/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || LAB_SSH="${INPULSE_HOME:-$(pwd)}/.claude/skills/lab-ssh.sh"
[ -f "$LAB_SSH" ] || { echo "[push] lab-ssh.sh not found"; exit 1; }
source "$LAB_SSH"          # exports INPULSE_HOME, provides lab_env

PUBLISH_REPO=$(lab_env PUBLISH_REPO)
PUBLISH_REMOTE=$(lab_env PUBLISH_REMOTE origin)
PUBLISH_BRANCH=$(lab_env PUBLISH_BRANCH main)
PUBLISH_HOST=$(lab_env PUBLISH_HOST github.com)
AUTHOR_NAME=$(lab_env AUTHOR_NAME)
AUTHOR_EMAIL=$(lab_env AUTHOR_EMAIL)

[ -n "$PUBLISH_REPO" ] || abort "PUBLISH_REPO is not set in .env — refusing to push to an unknown repo"
```

### 0.1 Resolve Repo Path

```bash
REPO="${INPULSE_HOME}/content/campaigns"
[ -d "${REPO}/.git" ] || abort "not a git repo: ${REPO}"
cd "${REPO}"
```

### 0.2 Branch Check

```bash
HEAD_REF=$(git symbolic-ref --short HEAD 2>&1) || abort "detached HEAD"
[ "$HEAD_REF" = "$PUBLISH_BRANCH" ] || abort "current branch is '$HEAD_REF', expected '$PUBLISH_BRANCH'"
```

### 0.3 Remote Check

```bash
ORIGIN_URL=$(git remote get-url "$PUBLISH_REMOTE" 2>&1) || abort "no '$PUBLISH_REMOTE' remote configured"
# Strip the optional "https://<token>@" prefix and ".git" suffix, normalize to <host>/<path>
NORMALIZED=$(echo "$ORIGIN_URL" | sed -E 's|https?://[^@]*@||; s|\.git$||; s|^.*://||; s|^git@||; s|:|/|')
echo "$NORMALIZED" | grep -q "/${PUBLISH_REPO}\$" \
    || abort "$PUBLISH_REMOTE does not point at ${PUBLISH_REPO} (got: $NORMALIZED)"
```

Output of this section, if successful: `<remote> → ${PUBLISH_HOST}/${PUBLISH_REPO} ✓` (with the token, if any, fully masked).

### 0.4 .gitignore Integrity

```bash
GI="${REPO}/.gitignore"
[ -f "$GI" ] || abort "campaigns .gitignore is missing — refusing to push without it"

# Required ignore rules. If any is missing the gitignore has been tampered
# with and operator-side files may be about to land in git.
REQUIRED=(
    '\.redact-backups/'
    '\*/lab/verification\.md'
    '\*/lab/verification_state\.json'
    '\*/lab/redaction\.md'
    '\*/lab/redaction_state\.json'
    '\*/lab/state\.json'
    '\*/lab/evidence/'
    '\.improve-backups/'
    '\*/lab/improve\.md'
    '\*/lab/improve_state\.json'
    '\*/lab/human_verification_checklist\.md'
)
for rule in "${REQUIRED[@]}"; do
    grep -qE "^${rule}" "$GI" || abort "gitignore is missing required rule: ${rule}"
done
```

### 0.5 Working Tree Inventory

```bash
git fetch -q "$PUBLISH_REMOTE" "$PUBLISH_BRANCH" || abort "cannot reach $PUBLISH_REMOTE (network or auth issue)"

# Fast-forward check: is the local branch ahead of, behind, or diverged from the remote?
LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse "${PUBLISH_REMOTE}/${PUBLISH_BRANCH}" 2>/dev/null || echo "")
BASE=$(git merge-base HEAD "${PUBLISH_REMOTE}/${PUBLISH_BRANCH}" 2>/dev/null || echo "")

if [ -z "$REMOTE" ]; then
    STATUS="first_push"          # nothing on remote yet
elif [ "$LOCAL" = "$REMOTE" ]; then
    STATUS="up_to_date"          # local == remote
elif [ "$BASE" = "$REMOTE" ]; then
    STATUS="ahead"               # local has commits remote doesn't, fast-forward OK
elif [ "$BASE" = "$LOCAL" ]; then
    STATUS="behind"              # remote has commits local doesn't, pull first
else
    STATUS="diverged"            # both have unique commits
fi

case "$STATUS" in
    diverged|behind) abort "remote $PUBLISH_BRANCH has changes we don't ($STATUS); reconcile with 'git pull --rebase' first" ;;
esac
```

### Exit Criteria

- Repo path resolved, on `$PUBLISH_BRANCH`, attached HEAD
- `$PUBLISH_REMOTE` points at `${PUBLISH_REPO}`
- `.gitignore` exists and contains every required safety rule
- The local branch is `up_to_date`, `ahead`, or `first_push` relative to `${PUBLISH_REMOTE}/${PUBLISH_BRANCH}` (never `behind`/`diverged`)

---

## PHASE 1 — SCAN (PRE-COMMIT SECRET GATE)

### 1.1 Build the Set of Files About to Be Staged

```bash
# Files that would be staged by `git add .` (respects .gitignore):
# - tracked files with unstaged changes
# - untracked files not ignored
git status --porcelain | awk '
    /^[ MARC]M / { print $2 }   # modified, unstaged or partially staged
    /^\?\? /     { print $2 }   # untracked, not ignored
'
```

If the resulting list is empty AND `STATUS=up_to_date`, this is a **NOOP** — print "nothing to commit, working tree clean, remote is up to date" and exit cleanly.

If the list is empty AND `STATUS=ahead` or `STATUS=first_push`, there are commits to push but no new files to stage — skip Phase 2.2 (commit) and go straight to Phase 3 (push).

### 1.2 Run the High-Confidence Secret Patterns

For every file in the to-be-staged set, run the same HIGH-confidence patterns the `redact` skill uses (no allowlists, no fuzzy fallback — this is a hard gate):

| Category       | Pattern (illustrative)                                        |
|----------------|---------------------------------------------------------------|
| `AWS_AKID`     | `AKIA[0-9A-Z]{16}`                                            |
| `GH_TOKEN`     | `gh[pousr]_[A-Za-z0-9]{36}\|github_pat_[A-Za-z0-9_]{82}`      |
| `STRIPE`       | `(sk\|rk\|pk)_(live\|test)_[A-Za-z0-9]{24,}`                  |
| `SLACK`        | `xox[baprs]-[A-Za-z0-9-]{10,}`                                |
| `GOOGLE_API`   | `AIza[0-9A-Za-z\-_]{35}`                                      |
| `ANTHROPIC`    | `sk-ant-[A-Za-z0-9_-]{20,}`                                   |
| `OPENAI`       | `sk-(proj-)?[A-Za-z0-9]{20,}`                                 |
| `JWT`          | `eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}` |
| `PEM_PRIVATE`  | `-----BEGIN .*PRIVATE KEY-----`                               |
| `BEARER`       | `[Bb]earer\s+[A-Za-z0-9_\-\.=]{20,}`                          |
| `SSHPASS_ENV`  | `SSHPASS=[^\s'"]+\|sshpass\s+-p\s+\S+`                        |

If **any** match is found, abort with a list of `(file, line, category)` triples and the recommendation `run /redact <campaign> first, then re-run /push`.

The pre-commit scan does NOT run the medium-confidence patterns (operator hostname, public IP, high-entropy strings) — those have allowlists that are complicated to apply at this stage and the `redact` skill's own snapshot/review flow is the right place for them. The push gate is for the high-confidence "this should never ship" categories only.

### Exit Criteria

- No HIGH-confidence secret pattern matches any file about to be staged
- Files about to be staged are listed for the operator

---

## PHASE 2 — COMMIT

### 2.1 Stage

```bash
git add .
STAGED_COUNT=$(git diff --cached --name-only | wc -l)
echo "[push] staged $STAGED_COUNT files"
```

If `STAGED_COUNT == 0` AND there are no unpushed commits, exit with NOOP (already handled in Phase 1.1).

### 2.2 Derive Commit Message

If the operator passed a message (`/push "msg"`), use it verbatim — they know what they're committing.

Otherwise auto-derive from `git status --porcelain` and `git diff --cached --stat`:

| Pattern in staged diff                                   | Auto-message |
|----------------------------------------------------------|--------------|
| Only `.gitignore` changed                                | `Update .gitignore` |
| Only one campaign's files added (slug `<S>`)             | `Add campaign <S>` |
| One existing campaign's files changed                    | `Update campaign <S>` |
| New campaign(s) + modified campaign(s)                   | `Add N campaigns: <s1>, <s2>; update M: <s3>` |
| `.gitignore` + campaign changes                          | combine both |

The slug is the immediate child of `content/campaigns/` whose path appears in the diff.

Body of the commit message lists the affected files grouped by campaign:

```
Add campaign 2026-04-13-volt-typhoon-ssh

  metadata.json
  report.md
  lab/README.md
  lab/ttp_analysis.md
  lab/payloads/scripts/...        (3 files)
  lab/detection/sigma/...         (4 files)
```

### 2.3 Commit

```bash
# Identity precedence: .env  →  previous commit's author  →  --author flag.
# Never written to git config; always passed per-command.
PREV_AUTHOR_NAME=$(git log -1 --format='%an' 2>/dev/null || echo "")
PREV_AUTHOR_EMAIL=$(git log -1 --format='%ae' 2>/dev/null || echo "")

COMMIT_NAME="${AUTHOR_NAME:-$PREV_AUTHOR_NAME}"
COMMIT_EMAIL="${AUTHOR_EMAIL:-$PREV_AUTHOR_EMAIL}"
[ -n "$COMMIT_NAME" ] && [ -n "$COMMIT_EMAIL" ] \
    || abort "no commit identity: set AUTHOR_NAME/AUTHOR_EMAIL in .env or pass --author \"Name <email>\""

git -c user.name="$COMMIT_NAME" \
    -c user.email="$COMMIT_EMAIL" \
    commit -m "${MSG_SUBJECT}" -m "${MSG_BODY}"
```

Identity comes from `AUTHOR_NAME` / `AUTHOR_EMAIL` in `.env`. If those are empty
the skill falls back to the previous commit's author (`git log -1 --format='%an <%ae>'`),
so successive `/push` runs preserve the identity used last without ever writing
to git config. If neither is available, the operator supplies it via
`/push --author "Name <email>"`.

### Exit Criteria

- New commit on the local publish branch
- Commit author matches the previous commit (or the operator's chosen identity)
- Working tree is clean

---

## PHASE 3 — PUSH

### 3.1 Push, Fast-Forward Only

Authentication is whatever the remote is already configured for — an SSH remote,
a credential helper, or a token. If `.env` sets `GITHUB_TOKEN` and the remote is
HTTPS without embedded credentials, the token is supplied for this one command
via an askpass helper so it never lands in `.git/config`, the process list, or
the shell history:

```bash
GITHUB_TOKEN=$(lab_env GITHUB_TOKEN)
if [ -n "$GITHUB_TOKEN" ] && echo "$ORIGIN_URL" | grep -q '^https://[^@]*$'; then
    ASKPASS=$(mktemp) && chmod 700 "$ASKPASS"
    printf '#!/bin/sh\ncase "$1" in *Username*) echo "$GIT_USER";; *) echo "$GIT_TOKEN";; esac\n' > "$ASKPASS"
    export GIT_ASKPASS="$ASKPASS" GIT_USER="${AUTHOR_NAME:-git}" GIT_TOKEN="$GITHUB_TOKEN"
fi
```

```bash
PUSH_OUT=$(git push "$PUBLISH_REMOTE" "$PUBLISH_BRANCH" 2>&1)
PUSH_EC=$?
# Mask any token that may appear in stderr
PUSH_OUT_MASKED=$(echo "$PUSH_OUT" | sed -E 's|ghp_[A-Za-z0-9]{36}|<TOKEN>|g; s|github_pat_[A-Za-z0-9_]{82}|<TOKEN>|g')
echo "$PUSH_OUT_MASKED"
[ "$PUSH_EC" = 0 ] || abort "push failed (exit $PUSH_EC): $PUSH_OUT_MASKED"

# Tear down the askpass helper and unset the token immediately.
[ -n "${ASKPASS:-}" ] && rm -f "$ASKPASS"
unset GIT_ASKPASS GIT_USER GIT_TOKEN GITHUB_TOKEN ASKPASS
```

**Never** `--force` or `--force-with-lease`. If git refuses the push for any reason (most likely cause: someone pushed to the publish branch from another machine since Phase 0.5's fetch), the skill aborts and the operator must reconcile by hand.

### 3.2 Confirm

```bash
git rev-parse HEAD
git log -1 --format='%H %s — %an <%ae>' | sed -E 's|<[^@]+@[^>]+>|<…@…>|'
```

The author email is partially masked in the console output (not in the actual commit) because that line is what gets shown to anyone watching the operator's screen.

### Exit Criteria

- `git push` returned 0
- Local HEAD == `${PUBLISH_REMOTE}/${PUBLISH_BRANCH}` HEAD
- Console summary printed

---

## PHASE 4 — REPORT (CONSOLE ONLY, NO FILE WRITES)

This skill writes nothing to disk beyond the git commit/push themselves. The console summary is the entire deliverable.

```
═══════════════════════════════════════════════════════════════
  PUSH COMPLETE — ${PUBLISH_REPO}
═══════════════════════════════════════════════════════════════
  Branch:      <branch> → <remote>/<branch>
  Commit:      <short sha> — "<subject line>"
  Author:      <name> <…@…>           (email partially masked in console)
  Files:       <N> staged
                 <breakdown by campaign or "kind: count">

  Pre-flight:  ✓ branch=<branch>, head attached
               ✓ remote → ${PUBLISH_HOST}/${PUBLISH_REPO}  (token masked)
               ✓ .gitignore intact (8 required rules present)
               ✓ fast-forward (no divergence with <remote>/<branch>)
               ✓ secret scan (0 HIGH-confidence matches)

  Visible at:  https://${PUBLISH_HOST}/${PUBLISH_REPO}/commit/<sha>
═══════════════════════════════════════════════════════════════
```

For a NOOP:

```
═══════════════════════════════════════════════════════════════
  PUSH COMPLETE — ${PUBLISH_REPO}
═══════════════════════════════════════════════════════════════
  Branch:      <branch>
  Status:      NOOP — working tree clean, local branch matches remote
═══════════════════════════════════════════════════════════════
```

---

## INVOCATION PATTERNS

| Invocation                                | Behavior |
|-------------------------------------------|----------|
| `/push`                                   | Auto-derive commit message, push. Most common case. |
| `/push "fix typo in clipbanker README"`   | Use the supplied message verbatim. |
| `/push --dry-run`                         | Run Phase 0 + Phase 1 only; print what would be staged and what message would be derived; do not stage, commit, or push. |
| `/push --author "Name <email>" "msg"`    | Override author identity for this commit only. Does not write to git config. |

A `--dry-run` is the right tool for "I want to see what I've actually done since the last push without committing."

---

## ANTI-PATTERNS

- ❌ **Force-pushing.** Never. Even with `--force-with-lease`. If history needs to be rewritten on the publish branch, that's out of scope for this skill — do it by hand and accept the operational risk consciously.
- ❌ **Pushing on detached HEAD or a branch other than `PUBLISH_BRANCH`.** Branch work is fine; this skill just doesn't do it. Use raw `git push` for branch pushes.
- ❌ **Skipping the pre-commit secret scan.** Even if `/redact` was just run. /redact and /push are independent; the gate runs every time.
- ❌ **Editing the gitignore to bypass the integrity check.** If a rule is wrong for your campaign, fix it in the gitignore and document why — don't delete it.
- ❌ **Committing operator-side state files.** `verification.md`, `redaction.md`, `state.json`, anything under `evidence/` or `.redact-backups/` — none of those should ever appear in `git status` for the campaigns repo. If they do, the gitignore is broken; fix it before pushing.
- ❌ **Logging the token in plain text.** Every place this skill prints `git remote -v` or pipes git's stderr, the output is run through a `ghp_…` → `<TOKEN>` mask first.
- ❌ **Writing to git config.** Author identity is per-command (`-c user.name=…`) or supplied via flags. The skill leaves `.git/config` untouched.
- ❌ **Running on a repo that isn't the configured `PUBLISH_REPO`.** The remote-target check is there for a reason — different campaigns repos may have different gitignores or publish flows.
