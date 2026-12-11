#!/usr/bin/env bash
# sync-fork.sh: bring your working branch (and main) up to date with the upstream repo
# without losing local commits, then push both to your fork.
#
# What it does, in order:
#   1. refuses to start on a dirty tree, a detached HEAD or a half-finished merge
#   2. fetches upstream
#   3. saves a backup branch of your branch as it is now
#   4. fast-forwards local main to upstream/main (never rewrites it)
#   5. MERGES upstream/main into your branch (never rebases, never force-pushes)
#   6. runs the repo's checks; a failure stops before anything is pushed
#   7. pushes main and your branch to origin, then prints what changed
#   8. prunes old backups: keeps the newest 5 per branch (a backup with unmerged commits is never deleted)
#
# On a merge conflict it stops, lists the files and tells you how to finish:
#   resolve, `git add` the files, `git commit`, then run: scripts/sync-fork.sh --finish
#
# Usage: scripts/sync-fork.sh [--dry-run] [--no-checks | --full] [--no-push] [--finish]
#   --dry-run    fetch, then show what would happen and predict conflicts; changes nothing
#   --no-checks  skip the verification scripts
#   --full       run every command in .maintainer-policy.json gates.local_commands (slow)
#   --no-push    merge and check, but do not push
#   --finish     after resolving a conflict by hand: run the checks and push
#   --keep N     keep the newest N backups of this branch (default 5)
#   --no-prune   do not delete any old backups
#
# Settings (environment variables): SYNC_UPSTREAM (upstream), SYNC_ORIGIN (origin), SYNC_BASE (main),
# SYNC_KEEP_BACKUPS (5).
# Run it in your own terminal. Fetch and push need your SSH key and GPG key, which a sandbox hides.

set -euo pipefail

UPSTREAM=${SYNC_UPSTREAM:-upstream}
ORIGIN=${SYNC_ORIGIN:-origin}
BASE=${SYNC_BASE:-main}

# Quick checks: the ones that catch a bad merge of this repo. A script that no longer exists is skipped.
QUICK_CHECKS=(
  "python3 scripts/verify-docs-sync.py"
  "python3 scripts/verify-doctor.py"
  "python3 scripts/verify-plugin-package.py --current-only"
  "python3 scripts/test-verify-docs-sync.py"
  "python3 scripts/test-verify-doctor.py"
  "python3 scripts/test-plugin-package.py"
  "python3 scripts/test-export-svg-standalone.py"
  "python3 scripts/test-export-wait.py"
  "python3 scripts/test-report-issue.py"
)

KEEP=${SYNC_KEEP_BACKUPS:-5}
DRY=0; CHECKS=quick; PUSH=1; FINISH=0; PRUNE=1

say()  { printf '==> %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY=1 ;;
    --no-checks) CHECKS=none ;;
    --full)      CHECKS=full ;;
    --no-push)   PUSH=0 ;;
    --finish)    FINISH=1 ;;
    --no-prune)  PRUNE=0 ;;
    --keep)      shift; KEEP=${1:-} ;;
    -h|--help)   usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done

case "$KEEP" in ''|*[!0-9]*|0) die "--keep / SYNC_KEEP_BACKUPS must be a whole number of 1 or more" ;; esac

git rev-parse --git-dir >/dev/null 2>&1 || die "not inside a git repository"
cd "$(git rev-parse --show-toplevel)"
GITDIR=$(git rev-parse --git-dir)

git remote get-url "$UPSTREAM" >/dev/null 2>&1 || die "no remote named '$UPSTREAM'. Add it: git remote add $UPSTREAM <original repo url>"
git remote get-url "$ORIGIN"   >/dev/null 2>&1 || die "no remote named '$ORIGIN'"

BRANCH=$(git symbolic-ref --quiet --short HEAD) || die "detached HEAD: check out your working branch first"

run_checks() {
  local list fail=0 pass=0 skipped=0 cmd file log
  [ "$CHECKS" = none ] && { say "Checks skipped (--no-checks)"; return 0; }
  if [ "$CHECKS" = full ]; then
    [ -f .maintainer-policy.json ] || die "--full needs .maintainer-policy.json"
    list=$(python3 -I -c 'import json;print("\n".join(json.load(open(".maintainer-policy.json"))["gates"]["local_commands"]))')
    say "Running the full gate (gates.local_commands). This can take a while."
  else
    list=$(printf '%s\n' "${QUICK_CHECKS[@]}")
    say "Running quick checks"
  fi
  log=$(mktemp "${TMPDIR:-/tmp}/sync-fork.XXXXXX") || die "cannot create a temp file in ${TMPDIR:-/tmp}"
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    file=$(printf '%s' "$cmd" | grep -o 'scripts/[A-Za-z0-9_.-]*\.py' | head -1 || true)
    if [ "$CHECKS" = quick ] && [ -n "$file" ] && [ ! -f "$file" ]; then
      note "skip  $cmd (script not in this checkout)"; skipped=$((skipped + 1)); continue
    fi
    if PYTHONDONTWRITEBYTECODE=1 bash -c "$cmd" >"$log" 2>&1; then
      note "PASS  $cmd"; pass=$((pass + 1))
    else
      note "FAIL  $cmd"; tail -n 6 "$log" | sed 's/^/          /'; fail=$((fail + 1))
    fi
  done <<EOF
$list
EOF
  rm -f "$log"
  say "Checks: $pass passed, $fail failed, $skipped skipped"
  [ "$fail" -eq 0 ]
}

# Keep only the newest $KEEP date-stamped backups of this branch. `git branch -d` refuses a backup that
# holds commits not merged anywhere, so nothing unique is ever deleted. Other branches' backups and
# hand-named ones (backup/foo-pre-rewrite) are never touched.
prune_backups() {
  [ "$PRUNE" -eq 1 ] || return 0
  local prefix name n=0 removed=0 held=0
  prefix="backup/$(printf '%s' "$BRANCH" | tr '/' '-')-"
  while IFS= read -r name; do
    case "$name" in
      "$prefix"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]|"$prefix"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
      *) continue ;;
    esac
    n=$((n + 1))
    [ "$n" -gt "$KEEP" ] || continue
    if git branch -d "$name" >/dev/null 2>&1; then removed=$((removed + 1)); else held=$((held + 1)); fi
  done <<EOF
$(git for-each-ref --format='%(refname:short)' 'refs/heads/backup/' | sort -r)
EOF
  if [ "$removed" -gt 0 ] || [ "$held" -gt 0 ]; then
    say "Pruned $removed old backup(s), keeping the newest $KEEP"
    [ "$held" -eq 0 ] || note "$held older backup(s) kept because they hold commits that are not merged anywhere"
  fi
}

push_all() {
  if [ "$PUSH" -eq 0 ]; then say "Not pushing (--no-push)"; return 0; fi
  say "Pushing $BASE and $BRANCH to $ORIGIN"
  if [ "$BRANCH" = "$BASE" ]; then
    git push "$ORIGIN" "$BASE"
  elif git show-ref --verify --quiet "refs/heads/$BASE"; then
    git push "$ORIGIN" "$BASE" "$BRANCH"
  else
    git push "$ORIGIN" "$BRANCH"
  fi
}

# ---------- --finish: after a hand-resolved conflict ----------
if [ "$FINISH" -eq 1 ]; then
  [ ! -f "$GITDIR/MERGE_HEAD" ] || die "a merge is still in progress. Run: git add <files> && git commit, then rerun with --finish"
  [ -z "$(git diff --name-only --diff-filter=U)" ] || die "unresolved conflicts remain"
  git merge-base --is-ancestor "$UPSTREAM/$BASE" HEAD || die "$BRANCH does not contain $UPSTREAM/$BASE yet; run the script without --finish"
  if run_checks; then push_all; prune_backups; else
    say "Checks failed, nothing pushed. Fix them, commit, and rerun with --finish."; exit 3
  fi
  say "Done"; exit 0
fi

# ---------- preflight ----------
[ ! -f "$GITDIR/MERGE_HEAD" ] || die "a merge is in progress. Finish it (git commit) and run with --finish, or abort it: git merge --abort"
[ ! -d "$GITDIR/rebase-merge" ] && [ ! -d "$GITDIR/rebase-apply" ] || die "a rebase is in progress"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  git status --short --untracked-files=no | sed 's/^/    /' >&2
  die "uncommitted changes. Commit or stash them first so nothing is lost"
fi

say "Fetching $UPSTREAM"
git fetch "$UPSTREAM"
git rev-parse --verify --quiet "refs/remotes/$UPSTREAM/$BASE" >/dev/null || die "$UPSTREAM/$BASE does not exist after fetch"

OLD=$(git rev-parse HEAD)
BEHIND=$(git rev-list --count "HEAD..$UPSTREAM/$BASE")
AHEAD=$(git rev-list --count "$UPSTREAM/$BASE..HEAD")
say "$BRANCH is $AHEAD commit(s) ahead of and $BEHIND behind $UPSTREAM/$BASE"

if [ "$BEHIND" -gt 0 ]; then
  say "Incoming from $UPSTREAM/$BASE (release bumps hidden)"
  git log --no-merges --pretty='    %h %s' "HEAD..$UPSTREAM/$BASE" | grep -v 'chore(release)' || true
fi

# ---------- dry run ----------
if [ "$DRY" -eq 1 ]; then
  say "Dry run: nothing will be changed"
  [ "$BRANCH" != "$BASE" ] && note "would back up $BRANCH, fast-forward $BASE, merge $UPSTREAM/$BASE into $BRANCH"
  if [ "$BEHIND" -gt 0 ] && [ "$AHEAD" -gt 0 ]; then
    if out=$(git merge-tree --write-tree --name-only HEAD "$UPSTREAM/$BASE" 2>&1); then
      note "predicted merge: clean, no conflicts"
    else
      note "predicted merge: CONFLICTS in:"
      printf '%s\n' "$out" | sed -n '2,/^$/p' | sed 's/^/          /'
    fi
  fi
  exit 0
fi

# ---------- back up, update base, merge ----------
if [ "$BEHIND" -gt 0 ]; then
  BACKUP="backup/$(printf '%s' "$BRANCH" | tr '/' '-')-$(date +%F)"
  git show-ref --verify --quiet "refs/heads/$BACKUP" && BACKUP="$BACKUP-$(date +%H%M%S)"
  git branch "$BACKUP" HEAD
  say "Backup branch: $BACKUP"
fi

if [ "$BRANCH" != "$BASE" ]; then
  if git show-ref --verify --quiet "refs/heads/$BASE"; then
    if git merge-base --is-ancestor "$BASE" "$UPSTREAM/$BASE"; then
      if git fetch . "$UPSTREAM/$BASE:$BASE" >/dev/null 2>&1; then
        say "Fast-forwarded local $BASE to $UPSTREAM/$BASE"
      else
        say "WARNING: could not fast-forward local $BASE (checked out in another worktree?); leaving it"
      fi
    else
      say "WARNING: local $BASE has commits that are not in $UPSTREAM/$BASE; leaving it alone"
    fi
  else
    git branch "$BASE" "$UPSTREAM/$BASE"
    say "Created local $BASE at $UPSTREAM/$BASE"
  fi
fi

if [ "$BEHIND" -gt 0 ]; then
  say "Merging $UPSTREAM/$BASE into $BRANCH"
  if [ "$BRANCH" = "$BASE" ]; then
    git merge --ff-only "$UPSTREAM/$BASE" || die "$BASE has diverged from $UPSTREAM/$BASE; run this from your working branch instead"
  elif ! git merge --no-edit -m "Merge remote-tracking branch '$UPSTREAM/$BASE' into $BRANCH" "$UPSTREAM/$BASE"; then
    CONFLICTS=$(git diff --name-only --diff-filter=U)
    if [ -n "$CONFLICTS" ]; then
      say "Merge conflict in:"
      printf '%s\n' "$CONFLICTS" | sed 's/^/    /'
      cat <<MSG

Nothing was pushed and nothing is lost. Choose one:
  Resolve:  edit the files (keep both sides where both added something), then
            git add <files> && git commit        (the merge message is already filled in)
            scripts/sync-fork.sh --finish
  Back out: git merge --abort                      (your branch is exactly as it was)
  Restore:  git reset --hard $BACKUP               (only if you need the pre-sync state after committing)
MSG
      exit 2
    fi
    die "the merge failed for a reason other than conflicts (see the git message above). Your branch is unchanged; backup is $BACKUP"
  fi
else
  say "$BRANCH already contains $UPSTREAM/$BASE; nothing to merge"
fi

# ---------- checks, push, summary ----------
if ! run_checks; then
  cat <<MSG

Checks failed, so nothing was pushed. The merge is committed locally.
  Fix and rerun:  fix the problem, commit, then: scripts/sync-fork.sh --finish
  Undo the merge: git reset --hard ${BACKUP:-$OLD}
MSG
  exit 3
fi
push_all
prune_backups

NEW=$(git rev-parse HEAD)
say "Summary"
if [ "$OLD" != "$NEW" ]; then
  note "$(git diff --shortstat "$OLD" "$NEW" -- . ':!docs/screenshots' ':!docs/pr-previews' 2>/dev/null || true)"
  TYPES=$(git diff --name-status --diff-filter=A "$OLD" "$NEW" -- 'skills/*/references/type-*.md' 2>/dev/null | sed -E 's#.*/type-##; s#\.md$##' | tr '\n' ' ')
  [ -z "$TYPES" ] || note "new diagram types: $TYPES"
  note "your branch: $(git rev-list --count "$UPSTREAM/$BASE..HEAD") commit(s) ahead of upstream, 0 behind"
  [ -z "${BACKUP:-}" ] || note "backup (local only): $BACKUP   (the newest $KEEP are kept automatically)"
else
  note "no changes"
fi
say "Done"
