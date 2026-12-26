#!/bin/sh
# Builder loop for the memory-vault viewer (cjfinnell/homelab#124; multi-vault
# since cjfinnell/homelab#297, design #123).
#
# Polls main of every vault repo every POLL_SECONDS. When any of them moves:
# single-branch clones of every vault into $SITE/src/<vault>/, hub's index.md
# promoted to the root index.md (without a root index the site serves a 404
# home and the caddy startup probe dies, #124), pre-build passes, quartz build
# into $SITE/builds/<hash>, then an atomic $SITE/current symlink swap. A
# failed ls-remote, a failed clone, a missing root index or a failed build
# leaves the previous site up; the error and its stderr go to the pod logs.
#
# Required env (set by the chart):
#   VAULT_REPOS  space-separated name=url pairs, e.g.
#                "hub=ssh://git@gitea.default.svc/cfin/hub.git ops=ssh://..."
#   GIT_SSH_COMMAND pins the read-only site user's key and the Gitea host key.
# Optional:
#   ROOT_INDEX_VAULT  vault whose index.md becomes the root page (default hub).
#
# Legacy single-repo deployments (chart before #297) still set VAULT_REPO: one
# clone at the tree root, no root-index promotion. Drop this branch once the
# homelab chart sets VAULT_REPOS.
set -eu

BRANCH="${VAULT_BRANCH:-main}"
POLL_SECONDS="${POLL_SECONDS:-300}"
KEEP_BUILDS="${KEEP_BUILDS:-3}"
ROOT_VAULT="${ROOT_INDEX_VAULT:-hub}"

SITE="${VAULT_SITE:-/site}"
SRC="$SITE/src"
BUILDS="$SITE/builds"
# stderr of the most recent ls-remote. Captured to a file (never merged into
# the sha: ssh can print warnings on success) and printed only on failure.
# Lives next to $BUILDS, which is writable and outside the served tree.
ERRF="$SITE/.ls-remote.err"

mkdir -p "$BUILDS"

report_err() {
  # Print the stderr captured by the last failed ls-remote, one indented line
  # each, labeled with "$1" (pass "" for no label). Anything that looks like
  # URL userinfo (user:pass@ or token@) is redacted before it reaches the
  # log; ssh never prints key material and GIT_SSH_COMMAND is never echoed,
  # so URL userinfo is the only credential that can appear in git's stderr.
  # The file is truncated afterwards so a later failure cannot reprint it.
  sed -i 's#://[^/@]*@#://<redacted>@#g' "$ERRF" 2>/dev/null || true
  if [ -s "$ERRF" ]; then
    while IFS= read -r line; do
      if [ -n "$1" ]; then
        printf '    %s: %s\n' "$1" "$line"
      else
        printf '    %s\n' "$line"
      fi
    done < "$ERRF"
  else
    echo "    (no stderr captured)"
  fi
  : > "$ERRF"
}

if [ -n "${VAULT_REPOS:-}" ]; then
  # Multi-vault: one dir per vault repo under $SRC; composite of every vault's
  # HEAD decides when to rebuild.
  last=""
  while true; do
    current=""
    ok=1
    for pair in $VAULT_REPOS; do
      name="${pair%%=*}"
      url="${pair#*=}"
      # No pipe between ls-remote and cut: /bin/sh offers no pipefail, and a
      # pipe would make cut's exit status stand in for git's. ls-remote runs
      # alone so its own status decides, then the sha is cut from $out.
      if ! out=$(git ls-remote "$url" "refs/heads/$BRANCH" 2>"$ERRF"); then
        echo "ls-remote failed for $name; retrying in ${POLL_SECONDS}s"
        report_err "$name"
        ok=0
        break
      fi
      sha=$(printf '%s\n' "$out" | cut -f1)
      if [ -z "$sha" ]; then
        echo "no refs/heads/$BRANCH on $name (ls-remote ok, branch missing); retrying in ${POLL_SECONDS}s"
        ok=0
        break
      fi
      current="$current $name=$sha"
    done
    if [ "$ok" = 1 ] && [ "$current" != "$last" ]; then
      echo "vault heads changed; building"
      rm -rf "$SRC"
      ready=1
      for pair in $VAULT_REPOS; do
        name="${pair%%=*}"
        url="${pair#*=}"
        if ! git clone --quiet --single-branch --branch "$BRANCH" "$url" "$SRC/$name"; then
          echo "clone failed for $name; keeping previous site"
          ready=0
        fi
      done
      if [ "$ready" = 1 ]; then
        node drop-bad-frontmatter.mjs "$SRC" || echo "frontmatter check failed; building anyway"
        node title-from-h1.mjs "$SRC" || echo "title pass failed; building anyway"
        if [ -f "$SRC/$ROOT_VAULT/index.md" ]; then
          mv "$SRC/$ROOT_VAULT/index.md" "$SRC/index.md"
        else
          echo "no $ROOT_VAULT/index.md for the root page; keeping previous site"
          ready=0
        fi
      fi
      if [ "$ready" = 1 ]; then
        node rewrite-vault-links.mjs "$SRC" "$ROOT_VAULT" || echo "vault-link pass failed; building anyway"
        # created-modified-date prefers git history, but the tree root is not
        # a repo (each vault's .git sits one level down), so it would fall back
        # to filesystem dates — clone time — and every page would claim it was
        # modified at the last rebuild. Restore each file's mtime from the
        # newest commit in its vault that touched it.
        for pair in $VAULT_REPOS; do
          name="${pair%%=*}"
          git -C "$SRC/$name" log --format=%ct --name-only --no-renames |
            awk '/^[0-9]+$/ { ts = $1; next } NF && ts && !($0 in seen) { seen[$0]; print ts "\t" $0 }' |
            while IFS="$(printf '\t')" read -r ts f; do
              if [ -f "$SRC/$name/$f" ]; then
                touch -d "@$ts" "$SRC/$name/$f"
              fi
            done
        done
        root_ts=$(git -C "$SRC/$ROOT_VAULT" log -1 --format=%ct -- index.md || true)
        if [ -n "$root_ts" ]; then
          touch -d "@$root_ts" "$SRC/index.md"
        fi
        built=""
        for pair in $VAULT_REPOS; do
          name="${pair%%=*}"
          built="$built $name=$(git -C "$SRC/$name" rev-parse HEAD)"
        done
        out="$BUILDS/$(printf '%s' "$built" | sha256sum | cut -c1-16)"
        rm -rf "$out"
        # Not `npx quartz`: npx links this package into its cache and chmods
        # the bin, which fails under readOnlyRootFilesystem (EROFS).
        if node quartz/bootstrap-cli.mjs build -d "$SRC" -o "$out"; then
          ln -sfn "$out" "$SITE/current.next"
          mv -Tf "$SITE/current.next" "$SITE/current"
          last="$built"
          echo "now serving:$built"
          ls -1dt "$BUILDS"/*/ 2>/dev/null | tail -n "+$((KEEP_BUILDS + 1))" | xargs -r rm -rf
        else
          echo "build failed; keeping previous site"
          rm -rf "$out"
        fi
      fi
    fi
    sleep "$POLL_SECONDS"
  done
else
  # Legacy single-repo loop (#124): remove when the chart sets VAULT_REPOS.
  REPO="${VAULT_REPO:?VAULT_REPOS or VAULT_REPO must be set}"
  last=""
  while true; do
    if ! out=$(git ls-remote "$REPO" "refs/heads/$BRANCH" 2>"$ERRF"); then
      echo "ls-remote failed; retrying in ${POLL_SECONDS}s"
      report_err ""
      sleep "$POLL_SECONDS"
      continue
    fi
    sha=$(printf '%s\n' "$out" | cut -f1)
    if [ -z "$sha" ]; then
      echo "ls-remote ok but no refs/heads/$BRANCH found (branch missing); retrying in ${POLL_SECONDS}s"
      sleep "$POLL_SECONDS"
      continue
    fi
    if [ "$sha" != "$last" ]; then
      echo "building $sha"
      rm -rf "$SRC"
      if ! git clone --quiet --single-branch --branch "$BRANCH" "$REPO" "$SRC"; then
        echo "clone failed; keeping previous site"
        sleep "$POLL_SECONDS"
        continue
      fi
      node drop-bad-frontmatter.mjs "$SRC" || echo "frontmatter check failed; building anyway"
      node title-from-h1.mjs "$SRC" || echo "title pass failed; building anyway"
      out="$BUILDS/$(printf '%s' "$sha" | cut -c1-16)"
      rm -rf "$out"
      if node quartz/bootstrap-cli.mjs build -d "$SRC" -o "$out"; then
        ln -sfn "$out" "$SITE/current.next"
        mv -Tf "$SITE/current.next" "$SITE/current"
        last="$sha"
        echo "now serving $sha"
        ls -1dt "$BUILDS"/*/ 2>/dev/null | tail -n "+$((KEEP_BUILDS + 1))" | xargs -r rm -rf
      else
        echo "build failed; keeping previous site"
        rm -rf "$out"
      fi
    fi
    sleep "$POLL_SECONDS"
  done
fi
