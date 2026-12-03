#!/usr/bin/env bash
set -euo pipefail

# Runs changesetCheck.sh against a temporary git repo and checks when it requires a changeset.

check_script="$(cd "$(dirname "$0")" && pwd)/changesetCheck.sh"
repo=$(mktemp -d)
bindir=$(mktemp -d)
trap 'rm -r "$repo" "$bindir"' EXIT
cd "$repo"
git init -q -b master
git config user.email test@example.com
git config user.name test
# The developer's global config can require signed commits; the test needs none.
git config commit.gpgsign false
export NO_CHANGESET_PATHS='^(docs/|\.github/)|(^|/)__tests__/|\.test\.ts$'

mkdir -p src/__tests__ .changeset docs packages/app
echo "# Changesets" > .changeset/README.md
# A minimal monorepo so the Dependabot production-bump path can map bumped
# dependencies to the workspaces that ship them.
printf '{\n  "name": "monorepo-root",\n  "private": true,\n  "workspaces": ["packages/*"]\n}\n' > package.json
# JSON literal; its $schema must not expand.
# shellcheck disable=SC2016
printf '{\n  "$schema": "https://unpkg.com/@changesets/config@4.0.1/schema.json",\n  "baseBranch": "master",\n  "privatePackages": { "version": true, "tag": false }\n}\n' > .changeset/config.json
printf '{\n  "name": "@test/app",\n  "version": "1.0.0",\n  "dependencies": { "express": "^5.3.0" }\n}\n' > packages/app/package.json
echo "a" > src/app.ts
echo "t" > src/__tests__/app.test.ts
git add . && git commit -qm base

# A fake gh so the auto-changeset path can run without the API; it logs its arguments.
cat > "$bindir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS_LOG"
exit 0
STUB
chmod +x "$bindir/gh"
export PATH="$bindir:$PATH"
export GH_TOKEN=test-token
export GITHUB_REPOSITORY="acme/monorepo-root"
export GH_CALLS_LOG="$bindir/gh-calls.log"
: > "$GH_CALLS_LOG"

failures=0
# expect <name> <pass|fail>; runs on the current branch against master
expect() {
  local status=0
  "$check_script" master >/dev/null 2>&1 || status=$?
  if [[ ("$2" == pass && $status -eq 0) || ("$2" == fail && $status -ne 0) ]]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected $2, exit $status"
    failures=$((failures + 1))
  fi
}
assert_log() { # assert_log <name> <regex the gh log must contain>
  if grep -Eq "$2" "$GH_CALLS_LOG"; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    failures=$((failures + 1))
  fi
}
assert_no_log() { # assert_no_log <name> <regex the gh log must not contain>
  if grep -Eq "$2" "$GH_CALLS_LOG"; then
    echo "FAIL $1"
    failures=$((failures + 1))
  else
    echo "ok   $1"
  fi
}
assert_file() { # assert_file <name> <regex> <file>
  if [[ -f "$3" ]] && grep -Eq "$2" "$3"; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    failures=$((failures + 1))
  fi
}
branch() { git switch -q master && git switch -q -c "$1"; }
# dbot_commit <subject> [<dependency-name>] commits as dependabot[bot]
dbot_commit() {
  if [[ $# -gt 1 ]]; then
    git commit -qm "$1" -m "- dependency-name: $2" --author='dependabot[bot] <support@dependabot.github.com>'
  else
    git commit -qm "$1" --author='dependabot[bot] <support@dependabot.github.com>'
  fi
}
# as_dependabot <head-ref> <pr-number> <pr-title> switches the script to a Dependabot PR.
as_dependabot() {
  export PR_AUTHOR='dependabot[bot]' HEAD_REF="$1" PR_NUMBER="$2" PR_TITLE="$3"
}
as_human() {
  unset PR_AUTHOR HEAD_REF PR_NUMBER PR_TITLE
}

branch docs-only
echo "x" > docs/guide.md && git add . && git commit -qm docs
expect "allowlisted docs need no changeset" pass

branch test-only
echo "t2" > src/__tests__/app.test.ts && git add . && git commit -qm test
expect "allowlisted tests under src/ need no changeset" pass

branch source-no-entry
echo "b" > src/app.ts && git add . && git commit -qm code
expect "source change without a changeset" fail

branch source-with-entry
echo "b" > src/app.ts && printf -- '---\n"app": patch\n---\n\nFix.\n' > .changeset/fix.md && git add . && git commit -qm code
expect "source change with a changeset" pass

branch unlisted-file
echo '{}' > tsconfig.json && git add . && git commit -qm config
expect "a file not on the allowlist needs a changeset" fail

branch source-readme-only
echo "b" > src/app.ts && echo "more" >> .changeset/README.md && git add . && git commit -qm code
expect "a README edit is not a changeset" fail

branch changeset-readme-only
echo "more" >> .changeset/README.md && git add . && git commit -qm docs
expect "a .changeset/ edit alone needs no changeset" pass

as_dependabot dependabot/npm_and_yarn/dev-group-1.0.0 41 "chore(deps-dev): bump the dev-dependencies group"

branch dbot-dev-bump
echo "b" > src/app.ts && git add . && dbot_commit "chore(deps-dev): bump the dev-dependencies group with 2 updates"
expect "dependabot devDependency bump is waived without a changeset" pass
assert_no_log "waived devDependency bump creates no changeset" 'dependabot-41'

as_dependabot dependabot/npm_and_yarn/express-5.4.0 42 "chore(deps): bump express from 5.3.0 to 5.4.0"

branch dbot-prod-bump
printf '{\n  "name": "@test/app",\n  "version": "1.0.0",\n  "dependencies": { "express": "^5.4.0" }\n}\n' > packages/app/package.json
git add . && dbot_commit "chore(deps): bump express from 5.3.0 to 5.4.0" express
expect "dependabot production bump gets an auto-created changeset" pass
assert_file "auto changeset patches the workspace shipping the dep" '"@test/app": patch' .changeset/dependabot-42.md
assert_log "auto changeset is committed via the Contents API" 'PUT repos/acme/monorepo-root/contents/\.changeset%2Fdependabot-42\.md'
assert_log "auto changeset commit message names the PR" 'f message=chore: add patch changeset for Dependabot PR #42'
rm -f .changeset/dependabot-42.md

as_dependabot dependabot/npm_and_yarn/not-a-dep-1.1.0 45 "chore(deps): bump not-a-dep from 1.0.0 to 1.1.0"

branch dbot-prod-bump-unknown-dep
echo "b" > src/app.ts && git add . && dbot_commit "chore(deps): bump not-a-dep from 1.0.0 to 1.1.0" not-a-dep
expect "production bump no workspace ships fails for a human" fail
assert_no_log "no Contents-API commit for an unmapped dependency" 'dependabot-45'

as_dependabot dependabot/npm_and_yarn/express-5.4.0 46 "chore(deps): bump express from 5.3.0 to 5.4.0"

branch dbot-mixed-subjects
echo "b" > src/app.ts && git add . && dbot_commit "chore(deps-dev): bump foo from 1.0.0 to 1.1.0"
echo "c" > src/app.ts && git add . && dbot_commit "chore(deps): bump express from 5.3.0 to 5.4.0" express
expect "dependabot PR mixing deps and deps-dev subjects fails for a human" fail
assert_no_log "no Contents-API commit for mixed subjects" 'dependabot-46'

as_dependabot dependabot/npm_and_yarn/express-5.4.0 47 "chore(deps): bump express from 5.3.0 to 5.4.0"

branch dbot-old-prefix
echo "b" > src/app.ts && git add . && dbot_commit "build(deps): bump express from 5.3.0 to 5.4.0" express
expect "dependabot PR without the pinned chore(deps) prefix fails for a human" fail
assert_no_log "no Contents-API commit without the pinned prefix" 'dependabot-47'

as_dependabot dependabot/github_actions/master/actions-1.0.0 43 "chore(deps): bump the github-actions group with 1 update"

branch dbot-github-actions
mkdir -p .github/workflows && echo "run: echo hi" > .github/workflows/x.yml && git add . && dbot_commit "chore(deps): bump the github-actions group with 1 update"
expect "github-actions dependabot PR touching only .github/ passes the allowlist" pass
assert_no_log "github-actions dependabot PR gets no auto changeset" 'dependabot-43'

as_dependabot dependabot/docker/node-26.13.1-alpine 44 "chore(deps): bump node from 24.22.1-alpine to 26.13.1-alpine"

branch dbot-docker
echo "FROM node:26.13.1-alpine" > Dockerfile && git add . && dbot_commit "chore(deps): bump node from 24.22.1-alpine to 26.13.1-alpine"
expect "docker dependabot PR touching package files fails for a human" fail
assert_no_log "docker dependabot PR gets no auto changeset" 'dependabot-44'

as_human
branch human-after-dependabot
echo "b" > src/app.ts && git add . && git commit -qm code
expect "human PR still needs a changeset after the dependabot paths" fail

exit $((failures > 0))
