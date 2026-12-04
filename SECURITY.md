# Security Policy

## Reporting a vulnerability

Please report security issues privately via GitHub **Private Vulnerability Reporting**
(the **Security** tab → **Report a vulnerability**), not as a public issue.

## Scope

This repository packages the upstream **rtorrent**/**libtorrent** daemon into a distroless
image, plus a few local crash/CPU-spin patches. Vulnerabilities in rtorrent/libtorrent
themselves should also be reported upstream (https://github.com/rakshasa/rtorrent); this repo
will rebase onto fixed upstream releases.

## Threat model

- The daemon exposes **SCGI**, which is **unauthenticated by design**. Keep it on a unix
  socket (default) or a trusted/internal network — never expose `network.scgi.open_port` to
  an untrusted network. SCGI access is full control of rtorrent.
- Defaults enable **DHT / PEX / UDP trackers** for public swarms. For a private or *arr-only
  setup, disable them (see the one-liners in `rtorrentd/rtorrent.rc`).
- The image runs as distroless **nonroot uid 65532** with no shell or package manager.

## Patches

The local patches are GPL-2.0-or-later derivative works with SPDX headers and RCA write-ups
in `docs/`. They fix daemon CPU-spin / crash bugs (currently: the HashQueue lost-wakeup
busy-spin. Retired once upstream fixed them: the SCGI EPOLLHUP busy-loop at v0.16.18, and the
`d.bitfield` NULL-deref at v0.16.29, fixed in libtorrent v0.16.15); they do not alter
rtorrent's security posture.
