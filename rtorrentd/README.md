# rtorrent — clean daemon image

A minimal, **distroless** rtorrent daemon: just the `rtorrent` binary and its runtime
libraries — no ncurses, no nginx/PHP/ruTorrent, **no shell, no package manager**. Pair it with
[`rtorrent-webui`](https://github.com/mlamp/rtorrent-webui) (which also carries the `/RPC2` proxy for *arr) to fully replace
the heavy `crazymax/rtorrent-rutorrent` stack.

Image: **`ghcr.io/mlamp/rtorrent`**

## What's inside

- **rtorrent + libtorrent v0.16.29** (upstream `rakshasa`), built on `debian:13-slim` (glibc),
  `--without-ncurses`. v0.16.29 already contains the SCGI EPIPE busy-loop fix (`49625ab5e`), the
  TrackerWorker self-deadlock fix (`04469ae8`, landed v0.16.14), the empty-`Bitfield` fix that
  retires our `d.bitfield` patch (`eef3258f`, landed v0.16.15) and the error-event removal that
  retires our EPOLLHUP patch (landed v0.16.18), so none of those needs a local patch.
- **Local patch** applied at build time (see `Dockerfile`):
  - `libtorrent-hash-queue-lostwakeup.patch` — fix a **HashQueue busy-spin** (lost-wakeup) present
    v0.16.13..v0.16.29 and master (introduced by `d24d0a25`, still no upstream fix — the only
    `hash_queue.{cc,h}` change since v0.16.15 is the logging macro): `HashQueue::remove()` waits out of
    lock on a global edge atomic, so once a prior completed-but-undrained chunk leaves the flag set,
    it busy-spins at 100% CPU until its own in-flight chunk lands. Restores the pre-`d24d0a25`
    predicate-`condition_variable` handoff. RCA: `docs/RCA-rtorrent-hashqueue-lost-wakeup-2026-06-27.md`.
    Re-proven red→green against v0.16.29 (`build/test-hashqueue-busyspin.patch`: unpatched
    waiting-thread CPU 1.86 s vs a 0.20 s threshold → FAIL; patched → all 22 `data` cases OK).
- **Retired at v0.16.29**: `rtorrent-d-bitfield-null-deref.patch`. libtorrent `eef3258f` ("empty
  Bitfield must have begin() == end()", tidied by `9ce6e2ca`, both in v0.16.15) made an unallocated
  bitfield's `end()` equal `begin()`, so `d.bitfield` on a closed torrent iterates an empty range and
  returns `""`, the same value our guard returned. Measured with the `build/` harness (open → close
  a torrent, then `d.bitfield`): stock v0.16.13 SEGVs; stock v0.16.29 answers `""` and stays up. The
  patch file stays in `build/` for the ≤ v0.16.14 A/B. RCA:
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
./release.sh                       # tag 0.16.29 and push it; Actions builds + publishes
./release.sh 0.16.29-1             # rebuild the same upstream version under a new tag
./release.sh 0.16.30               # newer rtorrent version (bump the Dockerfile ARGs first)
```

`release.sh` only pushes the tag. The [Release workflow](../.github/workflows/release.yml)
builds amd64 and arm64 natively, pushes `ghcr.io/mlamp/rtorrent:<tag>` and `:latest`
after the `release` environment is approved, and signs a build provenance attestation
for the pushed index. Images are published only by that workflow; deployments reject an
image without its attestation. Check one as a single block: it stops at the first failed
step, so `gh` only runs for a commit on `main`.

```bash
( set -euo pipefail
  t=<tag>
  git fetch --tags origin main
  commit=$(git rev-parse --verify "refs/tags/${t}^{commit}")
  git merge-base --is-ancestor "$commit" refs/remotes/origin/main
  digest=$(docker buildx imagetools inspect "ghcr.io/mlamp/rtorrent:${t}" --format '{{json .Manifest}}' | jq -er .digest)
  gh attestation verify "oci://ghcr.io/mlamp/rtorrent@${digest}" \
    --repo mlamp/rtorrent-stack \
    --cert-identity "https://github.com/mlamp/rtorrent-stack/.github/workflows/release.yml@refs/tags/${t}" \
    --source-ref "refs/tags/${t}" --source-digest "$commit" --signer-digest "$commit" \
    --deny-self-hosted-runners
  echo "verified: ${t} ${digest} from ${commit} on main" )
```

> Do not tag ≤ v0.16.17 from this tree: the baked `rtorrent.rc` uses the
> v0.16.18 command spellings and older binaries abort on an unknown command.

## Upgrading from an image ≤ 0.16.18 — check your `log.add_output` lines

**If you mount your own `/etc/rtorrent/rtorrent.rc`, edit it before pulling 0.16.29.** Upstream
v0.16.26 replaced the cascading severity log groups with non-cascading ones (libtorrent
`e14e0783`, `e3c2c044`, `8f042ad6`; rtorrent `7ee4b147`). An unknown group name aborts startup:
`Error in option file: …: invalid option name : enum:11 name:'info'`.

| Removed (≤ v0.16.25) | Closest at v0.16.26+ |
|---|---|
| `critical`, `error`, `warn` | `errors` |
| `notice`, `info` | `errors` + `events` + `torrent_events` + `storage_errors` (see below) |
| `debug` | the `info` set above + `debug_trace` |
| `storage`, `storage_{critical,error,warn,notice,info}` | `storage_errors`, `storage_events` (or `storage_debug`) |
| `torrent_{critical,error,warn,notice,info}` | `torrent_events` (or `torrent_debug`) |

The old `info` group inherited the torrent and storage severity messages. The new groups do not
cascade, and some of those messages now go only to the subgroups. For example, failed torrent
opens and low-disk closures go only to `torrent_events`. To keep roughly what `info` used to log:

```
log.add_output = "errors",         "main"
log.add_output = "events",         "main"
log.add_output = "torrent_events", "main"
log.add_output = "storage_errors", "main"
```

Upstream re-sorted the messages into the new groups, so these are the closest equivalents rather
than one-to-one renames. The tracker subgroups (`tracker_events`, `tracker_requests`,
`tracker_dump`) are unchanged. The full list is in libtorrent's
`src/torrent/utils/option_strings.cc`. The baked config does not log, so it needs no change.

Other changes between v0.16.18 and v0.16.29 worth knowing:

- An SCGI request has a 60 s deadline (rtorrent `af6d8a10`). The timer starts when the connection
  opens and restarts once the full body is read. A slow upload can time out before processing
  starts. After the body is read, the timer covers main-thread processing and the reply write.
- `network.xmlrpc.size_limit.set` may not exceed the SCGI content limit, now 64 MiB (rtorrent
  `16bfaf26`, `3caa3111`); the 67108864 used here is exactly at the limit.
- Session files are written with `O_NOFOLLOW`, mode `0666 & ~session.umask`, and `0600` by default
  (rtorrent `a5c39566`, `d316b21c`). Set `session.umask.set` if another uid must read the session
  directory.
- `load.*` of a non-session `.torrent` now discards embedded `libtorrent_resume` progress unless
  loaded with the new `load.*_edited` commands (rtorrent `28f31eab`). Session restore is unaffected.
- Unchanged since ≤ v0.16.18, but easy to miss: `network.max_open_files.set` and
  `network.http.max_total_connections.set` only log a deprecation message. Use
  `system.sockets.files.min_alloc.set` and `system.sockets.http.min_alloc.set` instead.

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
