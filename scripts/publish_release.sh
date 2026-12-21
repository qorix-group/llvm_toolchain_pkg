#!/usr/bin/env bash
# Copyright (c) 2026 Qorix GmbH.
# SPDX-License-Identifier: Apache-2.0
#
# Publishes the archive of one recipe as the release llvm-<version>-trim.<revision>, or checks the published one.
#
# A release that exists must have the rebuilt archive's uncompressed contents; otherwise the recipe needs a new revision.
# A tag without a release, or a failed lookup, stops the script: it never publishes over a state it cannot see.
# A draft left by an earlier run that failed before publishing is deleted and created again.
# After publishing, the release must be immutable and its asset must have the sha256 of the uploaded archive.
#
# Usage: publish_release.sh RECIPE NAME SHA256 CONTENT_SHA256 OUT_DIR
# Needs GH_TOKEN with contents: write, and GITHUB_REPOSITORY and GITHUB_SHA as GitHub Actions sets them.

set -euo pipefail

recipe="$1"
name="$2"
sha256="$3"
content_sha256="$4"
out="$5"
repo="${GITHUB_REPOSITORY}"
archive="${name}.tar.zst"

# Prints "found" or "missing" for an API path; any other answer, such as a server error, fails.
# Call it in an assignment, so that set -e stops the script on that failure.
lookup() {
  local response
  if response="$(gh api "$1" --jq .url 2>&1)"; then
    echo found
  elif grep -q 'HTTP 404' <<< "${response}"; then
    echo missing
  else
    echo "::error::GET $1 failed: ${response}" >&2
    return 1
  fi
}

recipe_value() {
  python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["upstream"][sys.argv[2]])' "${recipe}" "$1"
}

# The releases/tags endpoint returns published releases only; a draft has no tag yet.
release_state="$(lookup "repos/${repo}/releases/tags/${name}")"
if [[ "${release_state}" == found ]]; then
  gh release download "${name}" --repo "${repo}" --pattern "${archive}" --output published.tar.zst --clobber
  published="$(zstd -dc published.tar.zst | sha256sum | cut -d' ' -f1)"
  if [[ "${published}" != "${content_sha256}" ]]; then
    echo "::error::${recipe} rebuilds to contents ${content_sha256}, but ${name} is published with ${published}; bump its revision."
    exit 1
  fi
  echo "${name} is already published with this content."
  exit 0
fi

# Tags cannot be deleted or moved, so a tag without a release can only be fixed by a new revision.
tag_state="$(lookup "repos/${repo}/git/ref/tags/${name}")"
if [[ "${tag_state}" == found ]]; then
  echo "::error::Tag ${name} exists without a published release; bump the revision of ${recipe}."
  exit 1
fi

# The list is read before the loop so that a failed request stops the script.
drafts="$(gh api --paginate "repos/${repo}/releases" --jq ".[] | select(.draft and .tag_name == \"${name}\") | .id")"
for draft in ${drafts}; do
  echo "Deleting draft release ${draft} left by an earlier run"
  gh api --method DELETE "repos/${repo}/releases/${draft}"
done

{
  echo "Trimmed from $(recipe_value url)"
  echo "(sha256 $(recipe_value sha256))."
  echo
  echo "Archive sha256: \`${sha256}\`"
  echo "Strip prefix: \`${name}\`"
  echo
  echo "Recipe: \`${recipe}\` at ${GITHUB_SHA}"
} > notes.md

# Releases are immutable once published, so the assets go onto a draft that is published afterwards.
gh release create "${name}" "${out}/${archive}" "${out}/${archive}.sha256" --repo "${repo}" \
  --draft --title "${name}" --notes-file notes.md --target "${GITHUB_SHA}"
gh release edit "${name}" --repo "${repo}" --draft=false

release="$(gh api "repos/${repo}/releases/tags/${name}")"
digest="$(jq -r --arg asset "${archive}" '.assets[] | select(.name == $asset) | .digest' <<< "${release}")"
if [[ "$(jq -r .immutable <<< "${release}")" != true ]]; then
  echo "::error::${name} was published but is not immutable; check the repository's release settings."
  exit 1
fi
if [[ "${digest}" != "sha256:${sha256}" ]]; then
  echo "::error::${name} was published with asset digest ${digest}, not sha256:${sha256}."
  exit 1
fi
echo "Published ${name}: immutable, asset ${digest}."
