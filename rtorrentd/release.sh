#!/usr/bin/env bash
# Release the clean rtorrent daemon image -> ghcr.io/mlamp/rtorrent
#
# This script only creates and pushes the packaging tag for HEAD. The Release workflow
# (.github/workflows/release.yml) builds amd64 + arm64 natively, pushes :<tag> and
# :latest, and signs build provenance for the pushed index. Images are never pushed from
# a workstation: deployments reject images without that attestation.
#
# Tag = the upstream rtorrent version it builds, optionally with a packaging suffix
# (0.16.29-1 rebuilds v0.16.29). The default is the Dockerfile's RTORRENT_VERSION.
# Do NOT tag an older version from this tree: the baked rtorrent.rc uses the v0.16.18
# network.listen.port.* / handshake_*,stream_* spellings, which abort startup on
# <= v0.16.17 (and older refs also drop upstream fixes whose local patches were removed:
# 04469ae8 in v0.16.14, eef3258f in v0.16.15, 09b150f in v0.16.18).
#
#   ./release.sh            # tag 0.16.29 (the Dockerfile ARG)
#   ./release.sh 0.16.29-1  # rebuild the same upstream version under a new tag
#   ./release.sh 0.16.30    # newer rtorrent version (bump the Dockerfile ARGs first)
set -euo pipefail
cd "$(dirname "$0")"

REMOTE="${RT_REMOTE:-origin}"
DEFAULT="$(sed -nE 's/^ARG RTORRENT_VERSION=v(.+)$/\1/p' Dockerfile)"
VERSION="${1:-${DEFAULT}}"

[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]] || { echo "✗ ${VERSION} is not X.Y.Z or X.Y.Z-N" >&2; exit 1; }
echo "▶ releasing ghcr.io/mlamp/rtorrent:${VERSION}"

git fetch --quiet --tags "${REMOTE}" main
git rev-parse -q --verify "refs/tags/${VERSION}" >/dev/null && { echo "✗ git tag ${VERSION} already exists" >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo "✗ working tree dirty — commit first" >&2; exit 1; }
# The Release workflow refuses a tag on a commit that is not on main.
git merge-base --is-ancestor HEAD "refs/remotes/${REMOTE}/main" \
  || { echo "✗ HEAD is not on ${REMOTE}/main — merge first" >&2; exit 1; }

git tag -a "${VERSION}" -m "rtorrent ${VERSION}"
git push "${REMOTE}" "refs/tags/${VERSION}"
echo "✓ pushed tag ${VERSION}; the Release workflow publishes the image after the"
echo "  'release' environment is approved: https://github.com/mlamp/rtorrent-stack/actions/workflows/release.yml"
