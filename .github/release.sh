#!/usr/bin/env bash
# Publishes the version in project.yml, unless it is already released.
set -euo pipefail

version=$(sed -nE 's/^ *CFBundleShortVersionString: "([0-9.]+)"$/\1/p' project.yml)
[[ -n $version ]] || { echo "No version found in project.yml" >&2; exit 1; }
tag=v$version
tar -czf PhoneCam-linux.tar.gz --transform 's,^linux,phonecam-linux,' linux

# GitHub sometimes answers with a server error, so try more than once.
for attempt in 1 2 3; do
  if released=$(gh release list --limit 100 --exclude-drafts --json tagName --jq '.[].tagName'); then
    if grep -qxF "$tag" <<<"$released"; then
      echo "$tag is released."
      exit 0
    fi
    # The files are uploaded before the release becomes visible.
    gh release create "$tag" PhoneCam.ipa PhoneCam-linux.tar.gz --target "$GITHUB_SHA" \
      --title "PhoneCam $version (build $BUILD)" --notes-file RELEASE.md --latest && exit 0
  fi
  echo "Attempt $attempt failed" >&2
  sleep "${RETRY_DELAY:-15}"
done
exit 1
