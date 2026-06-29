#!/usr/bin/env bash
# Release the clean rtorrent daemon image -> ghcr.io/mlamp/rtorrent
#
# Tag = the upstream rtorrent version it builds (default 0.16.15) + :latest. Multi-arch
# (amd64 + arm64). Reuses the buildx builder + ghcr.io auth set up for the webui release.
# NOTE: the default must match the Dockerfile ARGs — building an older version drops the
# upstream tracker-id deadlock fix (04469ae8, v0.16.14) whose local patch we removed.
#
#   ./release.sh            # ghcr.io/mlamp/rtorrent:{0.16.15,latest}
#   ./release.sh 0.16.16    # pin a different rtorrent version (also bump the Dockerfile ARGs)
set -euo pipefail
cd "$(dirname "$0")"

IMAGE="ghcr.io/mlamp/rtorrent"
BUILDER="${RT_BUILDER:-rtwebui-release}"
PLATFORMS="${RT_PLATFORMS:-linux/amd64,linux/arm64}"
VERSION="${1:-0.16.15}"

echo "▶ releasing ${IMAGE}:${VERSION} (${PLATFORMS})"

docker buildx inspect "${BUILDER}" >/dev/null 2>&1 \
  || docker buildx create --name "${BUILDER}" --driver docker-container --bootstrap

docker buildx build --builder "${BUILDER}" --platform "${PLATFORMS}" \
  --build-arg "RTORRENT_VERSION=v${VERSION}" \
  --build-arg "LIBTORRENT_VERSION=v${VERSION}" \
  -t "${IMAGE}:${VERSION}" -t "${IMAGE}:latest" \
  --push .

echo "✓ pushed ${IMAGE}:{${VERSION},latest}"
