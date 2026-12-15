#!/usr/bin/env bash
# Copy every artifact of one build from a source repo to a target repo.
#
# Usage: BUILD_NAME=... BUILD_NUMBER=... promote-build.sh <source-repo> <target-repo>
#
# Artifacts published by jf carry build.name / build.number properties, so an AQL
# query on those properties selects exactly one build's files in one repository.
# Used instead of "jf rt build-promote" because that command sends all of a build's
# artifacts to a single target repo, and this build holds both npm and Docker files.
# --fail-no-op makes an empty match fail the step instead of silently promoting nothing.
set -euo pipefail

SRC="${1:?source repo}"
DST="${2:?target repo}"
: "${BUILD_NAME:?}" "${BUILD_NUMBER:?}"

SPEC="$(mktemp)"
jq -n --arg src "$SRC" --arg dst "$DST" --arg n "$BUILD_NAME" --arg b "$BUILD_NUMBER" \
  '{files: [{
      aql: {"items.find": {repo: $src, "@build.name": $n, "@build.number": $b}},
      target: ($dst + "/"),
      flat: "false"
    }]}' > "$SPEC"

jf rt copy --spec="$SPEC" --fail-no-op=true ${DRY_RUN:+--dry-run}
