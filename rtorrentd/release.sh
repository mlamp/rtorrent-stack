#!/usr/bin/env bash
# Release the clean rtorrent daemon image -> ghcr.io/mlamp/rtorrent
#
# Tag = the upstream rtorrent version it builds (default 0.16.29) + :latest. Multi-arch
# (amd64 + arm64). Reuses the buildx builder + ghcr.io auth set up for the webui release.
# NOTE: the default must match the Dockerfile ARGs. Do NOT build an older version from this
# tree: the baked rtorrent.rc uses the v0.16.18 network.listen.port.* / handshake_*,stream_*
# spellings, which abort startup on <= v0.16.17 (and older refs also drop upstream fixes
# whose local patches were removed: 04469ae8 in v0.16.14, eef3258f in v0.16.15, 09b150f in
# v0.16.18).
#
#   ./release.sh            # ghcr.io/mlamp/rtorrent:{0.16.29,latest}
#   ./release.sh 0.16.30    # pin a newer rtorrent version (also bump the Dockerfile ARGs)
set -euo pipefail
cd "$(dirname "$0")"

IMAGE="ghcr.io/mlamp/rtorrent"
BUILDER="${RT_BUILDER:-rtwebui-release}"
PLATFORMS="${RT_PLATFORMS:-linux/amd64,linux/arm64}"
VERSION="${1:-0.16.29}"

echo "▶ releasing ${IMAGE}:${VERSION} (${PLATFORMS})"

docker buildx inspect "${BUILDER}" >/dev/null 2>&1 \
  || docker buildx create --name "${BUILDER}" --driver docker-container --bootstrap

docker buildx build --builder "${BUILDER}" --platform "${PLATFORMS}" \
  --build-arg "RTORRENT_VERSION=v${VERSION}" \
  --build-arg "LIBTORRENT_VERSION=v${VERSION}" \
  -t "${IMAGE}:${VERSION}" -t "${IMAGE}:latest" \
  --push .

echo "✓ pushed ${IMAGE}:{${VERSION},latest}"
