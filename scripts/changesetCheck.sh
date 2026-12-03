#!/usr/bin/env bash
set -euo pipefail

# Fails when the PR changes a file that is not on the allowlist and adds no .changeset/*.md entry.
# NO_CHANGESET_PATHS is an extended regex of the paths that need no changeset (docs, CI, tests).
# Every other path needs one, so a new kind of file fails the check until someone allowlists it.
#
# Dependabot PRs (PR_AUTHOR=dependabot[bot]) are decided by commit subject instead of the
# allowlist: every chore(deps-dev): bump is waived, a dependabot/npm_and_yarn branch whose
# Dependabot commits are all chore(deps): gets a patch changeset auto-created and committed
# to the PR branch via the Contents API, and anything else (mixed subjects, non-npm
# ecosystems touching package files) falls through to the allowlist so a human decides.
# Usage: NO_CHANGESET_PATHS='^(docs/|\.github/)' changesetCheck.sh <base-ref>

base="${1:?usage: changesetCheck.sh <base-ref>}"
no_changeset_paths="${NO_CHANGESET_PATHS:?set NO_CHANGESET_PATHS to a regex of the paths that need no changeset}"

if [[ "${PR_AUTHOR:-}" == "dependabot[bot]" ]]; then
  # Dependabot subjects only; --no-merges skips GitHub's pull/N/merge test commits.
  subjects="$(git log "${base}..HEAD" --no-merges --format='%an %s' | sed -n 's/^dependabot\[bot\] //p')"

  # devDependency-only bumps (chore(deps-dev):) never release.
  if [[ "${HEAD_REF:-}" == dependabot/* ]] && [[ -n "${subjects}" ]] && ! grep -qv '^chore(deps-dev):' <<<"${subjects}"; then
    echo "Dependabot devDependency bumps never release. No changeset needed."
    exit 0
  fi

  # Production bumps (chore(deps):) release as a patch, so add the changeset
  # Dependabot cannot write. Contents-API commits are GitHub-signed and
  # fast-forward only, so branch protection still holds.
  if [[ "${HEAD_REF:-}" == dependabot/npm_and_yarn/* ]] && [[ -n "${subjects}" ]] && ! grep -qv '^chore(deps):' <<<"${subjects}"; then
    deps="$(git log "${base}..HEAD" --no-merges --author='dependabot\[bot\]' --format=%B | sed -n 's/^- dependency-name: //p' | tr -d "\"'" | sort -u)"
    # The node program is fixed text; its ${...} must not expand.
    # shellcheck disable=SC2016
    releases="$(DEPS="${deps}" node -e '
      const fs = require("node:fs");
      const path = require("node:path");
      const deps = new Set(process.env.DEPS.split("\n").filter(Boolean));
      const root = require("./package.json");
      const config = require("./.changeset/config.json");
      const versionPrivate = config.privatePackages?.version !== false;
      const patterns = Array.isArray(root.workspaces) ? root.workspaces : (root.workspaces?.packages ?? []);
      for (const dir of patterns.flatMap((p) => fs.globSync(p))) {
        const file = path.join(dir, "package.json");
        if (!fs.existsSync(file)) continue;
        const pkg = JSON.parse(fs.readFileSync(file, "utf8"));
        if (pkg.private && !versionPrivate) continue;
        const prod = { ...pkg.dependencies, ...pkg.peerDependencies, ...pkg.optionalDependencies };
        if (Object.keys(prod).some((name) => deps.has(name))) console.log(`"${pkg.name}": patch`);
      }
    ')"
    if [[ -z "${releases}" ]]; then
      echo "::error::No workspace ships these dependencies (${deps//$'\n'/, }). Add a changeset by hand."
      exit 1
    fi

    changeset_path=".changeset/dependabot-${PR_NUMBER}.md"
    printf -- '---\n%s\n---\n\n%s (#%s)\n' "${releases}" "${PR_TITLE}" "${PR_NUMBER}" > "${changeset_path}"

    encoded_path="${changeset_path//\//%2F}"
    put_args=(
      -f message="chore: add patch changeset for Dependabot PR #${PR_NUMBER}"
      -f content="$(base64 < "${changeset_path}" | tr -d '\n')"
      -f branch="${HEAD_REF}"
    )
    # The file already exists when a run is re-executed.
    if file_sha="$(gh api "repos/${GITHUB_REPOSITORY}/contents/${encoded_path}" --method GET -f ref="${HEAD_REF}" --jq '.sha' 2>/dev/null)"; then
      put_args+=(-f sha="${file_sha}")
    fi
    gh api -X PUT "repos/${GITHUB_REPOSITORY}/contents/${encoded_path}" "${put_args[@]}"
    echo "Created ${changeset_path} on ${HEAD_REF}"
    exit 0
  fi
fi

# .changeset/ itself never needs an entry.
needs_entry=$(git diff --name-only "${base}...HEAD" | grep -vE '^\.changeset/' | grep -vE "${no_changeset_paths}" || true)
entries=$(git diff --name-only --diff-filter=A "${base}...HEAD" -- .changeset | grep -E '^\.changeset/.+\.md$' | grep -v '^\.changeset/README\.md$' || true)

if [[ -z "$needs_entry" ]]; then
  echo "Only allowlisted files changed. No changeset needed."
elif [[ -n "$entries" ]]; then
  echo "Changeset found: $entries"
else
  echo "::error::This PR changes files that need a changeset but adds none. Add one with 'changeset add'. If these files never need an entry, add them to NO_CHANGESET_PATHS; for a one-off, add the skip-changeset label."
  echo "Files that need a changeset:"
  echo "$needs_entry"
  exit 1
fi
