# rtorrent — clean daemon image

A minimal, **distroless** rtorrent daemon: just the `rtorrent` binary and its runtime
libraries — no ncurses, no nginx/PHP/ruTorrent, **no shell, no package manager**. Pair it with
[`rtorrent-webui`](https://github.com/mlamp/rtorrent-webui) (which also carries the `/RPC2` proxy for *arr) to fully replace
the heavy `crazymax/rtorrent-rutorrent` stack.

Image: **`ghcr.io/mlamp/rtorrent`**

## What's inside

- **rtorrent + libtorrent v0.16.13** (upstream `rakshasa`), built on `debian:13-slim` (glibc),
  `--without-ncurses`. v0.16.13 already contains the SCGI EPIPE busy-loop fix (`49625ab5e`), so
  a large `d.multicall` abandoned mid-read can't peg the SCGI thread.
- **Local patches** applied at build time (see `Dockerfile`):
  - `libtorrent-scgi-epollhup-busyloop.patch` — route bare EPOLLHUP through the close path so a
    graceful client FIN during in-flight RPC processing can't spin the SCGI thread at 100% CPU.
    RCA: `docs/RCA-rtorrent-scgi-epollhup-2026-06-09.md`.
  - `libtorrent-tracker-id-selfdeadlock.patch` — fix a **TrackerWorker self-deadlock**:
    `TrackerHttp::update_tracker_id()` is called with the worker lock already held but re-locked
    the non-recursive `m_mutex` via `set_tracker_id_safe()`, deadlocking the tracker thread
    whenever a tracker returned a `"tracker id"` in its announce/scrape response. A mass-start
    announce burst trips it; main then parks on the same mutex and the daemon wedges at 0% CPU.
    Proven by live core capture. RCA: `docs/RCA-rtorrent-scgi-main-wedge-2026-06-09.md`.
  - `rtorrent-d-bitfield-null-deref.patch` — guard `d.bitfield` against an unallocated bitfield
    (closed/cache-evicted torrent) → SEGV. RCA: `docs/RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md`.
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
./release.sh                       # multi-arch -> ghcr.io/mlamp/rtorrent:{0.16.13,latest}
./release.sh 0.16.14               # different rtorrent version (also bump the Dockerfile ARGs)
```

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
