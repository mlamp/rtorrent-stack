# rtorrent SCGI EPIPE busy-loop — fix + validation

> **Superseded for new deployments:** the clean distroless daemon image in
> [`../rtorrentd`](../rtorrentd) (`ghcr.io/mlamp/rtorrent`, upstream rtorrent **v0.16.13**
> which already contains this fix) replaces the `rtorrent-rutorrent:0.16.10-scgifix` drop-in
> described below. This directory remains the from-scratch A/B harness that proved the
> one-line fix in isolation.

Fixes the `rtorrent-tv` defect in
[`../docs/RCA-rtorrent-tv-scgi-cpu-2026-06-08.md`](../docs/RCA-rtorrent-tv-scgi-cpu-2026-06-08.md):
the `rtorrent-scgi` thread pegs a CPU core forever after a large XML-RPC
response is abandoned mid-write by the client.

## The bug (one line)

`rtorrent/src/rpc/scgi_task.cc`, `SCgiTask::event_write()`. When `send()` to a
closed SCGI peer returns `EPIPE`, the buggy code treats it as retryable:

```cpp
if (!(errno == EAGAIN || errno == EINTR || errno == EPIPE))   // BUG: EPIPE here
  close();
```

so the task is never closed and its fd stays registered for `EPOLLOUT`. A dead
socket is reported writable on every `epoll_wait`, so `event_write()` re-fires
~15k times/sec → 100% CPU on one core, and the fd leaks (stays ESTAB).

`event_error()` never rescues it: libtorrent's `poll_epoll.cc` only routes
`EPOLLERR` there, but a unix-socket peer-close raises `EPOLLHUP|EPOLLOUT`.

## The fix (one line)

```cpp
if (!(errno == EAGAIN || errno == EINTR))   // EPIPE now closes, like event_read()
  close();
```

`close()` → `remove_and_close()` → `epoll_ctl(EPOLL_CTL_DEL)`. rtorrent-only;
libtorrent is unchanged. This is identical to upstream commit `49625ab5e`
(2026-06-04), shipped in **v0.16.13** but not in the v0.16.10 that
crazymax/rtorrent-rutorrent builds.

- Fork + patch branch: `mlamp/rtorrent @ fix/scgi-epipe-busyloop` (off `v0.16.10`)
- libtorrent fork (unchanged): `mlamp/libtorrent @ v0.16.10`

## Images

| Tag | What | Validation |
|---|---|---|
| `rtorrent-scgi:stock`        | v0.16.10 from source, **unpatched** | `FAIL` — 100% CPU, 16 fds leak |
| `rtorrent-scgi:fixed`        | v0.16.10 from source, **patched**   | `PASS` — 0% CPU, 0 leak |
| `rtorrent-rutorrent:fixed`   | **production drop-in**: `crazymax/rtorrent-rutorrent:5.3.1-0.16.10` with only the patched `rtorrent` binary swapped in | `PASS` in the real nginx/ruTorrent/libtorrent image |

## Build

```bash
# from-scratch A/B (proves the one-line change in isolation)
docker build -t rtorrent-scgi:stock \
  --build-arg RTORRENT_REPO=https://github.com/rakshasa/rtorrent.git \
  --build-arg RTORRENT_REF=v0.16.10 -f Dockerfile .
docker build -t rtorrent-scgi:fixed \
  --build-arg RTORRENT_REPO=https://github.com/mlamp/rtorrent.git \
  --build-arg RTORRENT_REF=fix/scgi-epipe-busyloop -f Dockerfile .

# production drop-in (depends on rtorrent-scgi:fixed for the patched binary)
docker build -t rtorrent-rutorrent:fixed -f Dockerfile.prod .
```

## Validate (self-contained, no real torrents needed)

```bash
docker run --rm rtorrent-scgi:stock   # -> VERDICT: FAIL (100% CPU)
docker run --rm rtorrent-scgi:fixed   # -> VERDICT: PASS (0% CPU)
```

The harness (`validate.sh` + `repro.py`) starts rtorrent headless on a unix
SCGI socket, fires 16 connections that each send a full `system.multicall`
(~15k entries → multi-MB reply) then close before reading — exactly what
nginx/Sonarr do when they give up on a slow >1000-torrent `d.multicall` — then
samples the `rtorrent-scgi` thread CPU. To run the harness against an arbitrary
image (e.g. the stock production image) bind-mount the three files and override
the entrypoint; see the `docker run -v ... --entrypoint /bin/sh ... /opt/validate.sh`
form used during testing.

## Deploy

The drop-in is a zero-config swap — change the image tag for the `rtorrent-tv`
service and redeploy. To run it on r2d2 either (a) `docker save` it and
`docker load` on the host, or (b) push it to a registry first. Confirm which
binary is live:

```bash
docker exec rtorrent-tv cat /etc/rtorrent-scgi-epipe-fix
```

Alternative without a custom image: bump the crazymax image to one built from
rtorrent `v0.16.13` once it is published upstream.
