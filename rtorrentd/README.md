# rtorrent — clean daemon image

A minimal, **distroless** rtorrent daemon: just the `rtorrent` binary and its runtime
libraries — no ncurses, no nginx/PHP/ruTorrent, **no shell, no package manager**. Pair it with
[`rtorrent-webui`](https://github.com/mlamp/rtorrent-webui) (which also carries the `/RPC2` proxy for *arr) to fully replace
the heavy `crazymax/rtorrent-rutorrent` stack.

Image: **`ghcr.io/mlamp/rtorrent`**

## What's inside

- **rtorrent + libtorrent v0.16.18** (upstream `rakshasa`), built on `debian:13-slim` (glibc),
  `--without-ncurses`. v0.16.18 already contains the SCGI EPIPE busy-loop fix (`49625ab5e`), the
  TrackerWorker self-deadlock fix (`04469ae8`, landed v0.16.14) and the error-event removal that
  retires our EPOLLHUP patch (see below), so none of those needs a local patch.
- **Local patches** applied at build time (see `Dockerfile`):
  - `libtorrent-hash-queue-lostwakeup.patch` — fix a **HashQueue busy-spin** (lost-wakeup) present
    v0.16.13..v0.16.18 and master (introduced by `d24d0a25`, still no upstream fix — `hash_queue.{cc,h}`
    are byte-identical v0.16.15 ↔ v0.16.18): `HashQueue::remove()` waits out of
    lock on a global edge atomic, so once a prior completed-but-undrained chunk leaves the flag set,
    it busy-spins at 100% CPU until its own in-flight chunk lands. Restores the pre-`d24d0a25`
    predicate-`condition_variable` handoff. RCA: `docs/RCA-rtorrent-hashqueue-lost-wakeup-2026-06-27.md`.
    Re-proven red→green against v0.16.18 (`build/test-hashqueue-busyspin.patch`: unpatched
    waiting-thread CPU 2.00 s vs a 0.20 s threshold → FAIL; patched → all 12 `data` cases OK).
  - `rtorrent-d-bitfield-null-deref.patch` — guard `d.bitfield` against an unallocated bitfield
    (closed/cache-evicted torrent) → SEGV. Still unfixed at v0.16.18. RCA:
    `docs/RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md`.
- **Retired at v0.16.18**: `libtorrent-scgi-epollhup-busyloop.patch`. libtorrent `09b150f` removed
  `Poll::insert_error`/`remove_error` and rtorrent `ea2d22c` stopped calling them, so `SCgiTask`
  registers `EPOLLIN` only; its `remove_read()` before main-thread processing now takes the poll
  mask to 0, which issues `EPOLL_CTL_DEL` — the fd leaves the epoll set for the duration of the RPC,
  so a bare `EPOLLHUP` can no longer be re-reported into the window that spun the SCGI thread.
  Measured with the `build/` harness (32 workers, 15000-entry multicalls, 30 s sustained flood,
  SCGI-thread CPU): v0.16.15 stock 85% flat during the flood and still 24% five seconds *after* it
  stopped (**FAIL**); v0.16.18 stock 29% flat during and 0.0% the moment it stopped (**PASS**). The
  patch file stays in this directory for `Dockerfile.asan`'s v0.16.13 freeze and the harness's
  ≤ v0.16.17 A/B. RCA: `docs/RCA-rtorrent-scgi-epollhup-2026-06-09.md`.
- Runtime **`gcr.io/distroless/cc-debian13:nonroot`** (uid 65532, no shell/apt). rtorrent's
  full shared-lib closure is baked into `/usr/local/lib`; the image relies on the base only for
  the glibc loader + libc.

## Run

SCGI unix socket (the rtorrent-webui sidecar pattern):

```bash
docker run -d --name rtorrent \
  -v rtorrent-socket:/run/rtorrent \
  -v rtorrent-session:/session \
  -v /srv/downloads:/downloads \
  -p 6881:6881 -p 6881:6881/udp \
  ghcr.io/mlamp/rtorrent:latest
```

Then run the webui sidecar sharing `rtorrent-socket` — see
[`docker-compose.example.yml`](https://github.com/mlamp/rtorrent-webui/blob/main/docker-compose.example.yml).

> Both this image and the webui default to distroless **nonroot uid 65532**, so they share the
> SCGI socket with no extra perms. If you run the webui as a different uid, the bundled config
> already `chmod`s the socket group/other-writable; or mount your own `/etc/rtorrent/rtorrent.rc`.

## Configure

The baked default config is at `/etc/rtorrent/rtorrent.rc` (loaded via `rtorrent -n -o
import=…`). Mount your own over it to customize. Defaults:

| Setting | Default |
|---|---|
| SCGI | `network.scgi.open_local = /run/rtorrent/scgi.socket` (commented TCP `:5000` alt) |
| session / downloads | `/session` · `/downloads` (volumes) |
| `network.xmlrpc.size_limit` | 64 MiB — room for `load.raw_start` base64 torrents |
| DHT / PEX | on (one-line toggle in the config to disable for private/*arr trackers) |
| port range | 6881–6889 |

## Build / release

```bash
docker build -t rtorrent:dev .     # local (amd64)
./release.sh                       # multi-arch -> ghcr.io/mlamp/rtorrent:{0.16.18,latest}
./release.sh 0.16.19               # newer rtorrent version (also bump the Dockerfile ARGs)
```

> Do not point `release.sh` at ≤ v0.16.17 from this tree: the baked `rtorrent.rc` uses the
> v0.16.18 command spellings and older binaries abort on an unknown command.

## Upgrading from an image ≤ 0.16.17 — check your `rtorrent.rc`

**If you mount your own `/etc/rtorrent/rtorrent.rc`, edit it before pulling 0.16.18.** rtorrent
aborts at startup on an unknown command, and v0.16.18 renamed several. What the baked config hit:

| ≤ v0.16.17 | v0.16.18 |
|---|---|
| `network.port_range.set = 6881-6881` | `network.listen.port.range.set = 6881-6881` |
| `network.port_random.set = no` | `network.listen.port.random.set = no` |
| `protocol.encryption.set = allow_incoming,try_outgoing,enable_retry` | `protocol.encryption.set = handshake_allow,stream_allow` |

Also gone: `network.port_open`, `network.proxy_address` (→ `network.proxy.global` /
`network.proxy.http`). The legacy encryption keywords still parse — they map to exactly
`handshake_allow,stream_allow` — but log `Obsolete encryption options used`; the port commands do
not, and produce `Command "network.port_range.set" does not exist`.

The clean daemon supersedes the interim drop-in
`ghcr.io/mlamp/rtorrent-rutorrent:0.16.10-scgifix` (patched binary overlaid on the full
crazymax stack) — see [`../build/README.md`](../build/README.md) for that history.

## License

rtorrent and libtorrent are **GPL-2.0-or-later, with an OpenSSL linking exception** (the
daemon links OpenSSL/libcurl; see rtorrent's upstream README "LICENSE" note). The local
patches here are GPL-2.0-or-later derivative works (SPDX headers in each `.patch`). The repo
license is [`../LICENSE`](../LICENSE) (GPLv2 text). The image bakes its corresponding-source
offer and bundled-library copyrights under `/usr/share/licenses/` — see
[`SOURCE_OFFER`](SOURCE_OFFER).
