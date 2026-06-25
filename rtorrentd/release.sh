#!/usr/bin/env bash
# Release the clean rtorrent daemon image -> ghcr.io/mlamp/rtorrent
#
# Tag = the upstream rtorrent version it builds (default 0.16.13) + :latest. Multi-arch
# (amd64 + arm64). Reuses the buildx builder + ghcr.io auth set up for the webui release.
#
#   ./release.sh            # ghcr.io/mlamp/rtorrent:{0.16.13,latest}
#   ./release.sh 0.16.14    # pin a different rtorrent version (also bump the Dockerfile ARGs)
set -euo pipefail
cd "$(dirname "$0")"

IMAGE="ghcr.io/mlamp/rtorrent"
BUILDER="${RT_BUILDER:-rtwebui-release}"
PLATFORMS="${RT_PLATFORMS:-linux/amd64,linux/arm64}"
VERSION="${1:-0.16.13}"

echo "▶ releasing ${IMAGE}:${VERSION} (${PLATFORMS})"

docker buildx inspect "${BUILDER}" >/dev/null 2>&1 \
  || docker buildx create --name "${BUILDER}" --driver docker-container --bootstrap

docker buildx build --builder "${BUILDER}" --platform "${PLATFORMS}" \
  --build-arg "RTORRENT_VERSION=v${VERSION}" \
  --build-arg "LIBTORRENT_VERSION=v${VERSION}" \
  -t "${IMAGE}:${VERSION}" -t "${IMAGE}:latest" \
  --push .

echo "✓ pushed ${IMAGE}:{${VERSION},latest}"
