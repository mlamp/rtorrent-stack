# Contributing

This repo packages the upstream rtorrent/libtorrent daemon into a distroless image, plus a
few local crash/CPU-spin patches (with RCAs in `docs/`).

## Building

```bash
cd rtorrentd
docker build -t rtorrent:dev .     # local amd64 build (git-fetches upstream v0.16.13, applies patches)
./release.sh                       # multi-arch -> ghcr.io/mlamp/rtorrent (maintainers)
```

The from-scratch A/B validation harness lives in `build/` (`build/validate.sh`,
`build/repro.py`).

## Patches

- Patch files are GPL-2.0-or-later derivative works — keep the `SPDX-License-Identifier`
  and provenance header at the top of each `.patch`.
- The three shared patches are duplicated in `build/` and `rtorrentd/`; keep them
  byte-identical (CI enforces this with `cmp`).
- Add an RCA in `docs/` for any new daemon-behavior patch.

## Upstreaming

Bugs in rtorrent/libtorrent themselves should also go to
https://github.com/rakshasa — this image rebases onto fixed upstream releases.

By contributing you agree your changes are licensed under [GPL-2.0-or-later](LICENSE). No
co-author trailers, please.
