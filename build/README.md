# rtorrent SCGI EPIPE busy-loop — fix + validation

> **Superseded for new deployments:** the clean distroless daemon image in
> [`../rtorrentd`](../rtorrentd) (`ghcr.io/mlamp/rtorrent`, upstream rtorrent **v0.16.29**
> which already contains this fix) replaces the `rtorrent-rutorrent:0.16.10-scgifix` drop-in
> described below. This directory remains the from-scratch A/B harness that proved the
> one-line fix in isolation.

> **Patch set at v0.16.29** (see each patch header for the full RCA): only `libtorrent-hash-queue-lostwakeup`
> is still required; it applies cleanly. `rtorrent-d-bitfield-null-deref` was **retired** at v0.16.29 —
> libtorrent `eef3258f` (tidied by `9ce6e2ca`, both in v0.16.15) made an unallocated `Bitfield`'s
> `end()` equal `begin()`, so stock `d.bitfield` on a closed torrent returns `""` (measured: stock
> v0.16.13 SEGV, stock v0.16.29 `""`). Its file is kept here for the ≤ v0.16.14 A/B (pin both refs to
> `v0.16.13`). `libtorrent-scgi-epollhup-busyloop` was **retired** at v0.16.18 from the product image — libtorrent `09b150f`
> ("Removed unused add/remove error-event code") + rtorrent `ea2d22c` deleted the `EPOLLERR`
> registration the defect needed, so an SCGI fd is now `EPOLL_CTL_DEL`'d (mask 0) while the RPC is
> processed on the main thread and a bare `EPOLLHUP` can no longer be re-reported. Its file is kept
> here for the ≤ v0.16.17 A/B (below) and `../rtorrentd/Dockerfile.asan`'s v0.16.13 freeze. The
> v0.16.13 `libtorrent-tracker-id-selfdeadlock` patch was dropped earlier — fixed upstream by
> `04469ae8` in v0.16.14.

> **Harness defaults are v0.16.29** (on `alpine:3.24`). `MODE=hup` only reproduces on ≤ v0.16.17, so
> pin `LIBTORRENT_REF`/`RTORRENT_REF` to `v0.16.15` for that A/B. Keep the two refs equal: rtorrent's
> `configure` requires the matching libtorrent version. Note also that `rtorrent.rc` here leaves the peer
> port at its default so the same file parses across the v0.16.18 `network.listen.port.*` rename.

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

---

## HashQueue busy-spin (lost-wakeup) — libtorrent, v0.16.13..master

A second, unrelated libtorrent defect carried in the patch set
(`libtorrent-hash-queue-lostwakeup.patch`). Introduced by `d24d0a25` ("Removed
SignalBitfield and replaced it with callbacks"); **no upstream fix on any branch**
(`src/data/hash_queue.{cc,h}` are byte-identical v0.16.15 ↔ v0.16.18; the only change since, through
v0.16.29 and master, is the logging macro, `24aef59f`/`e3c2c044`).

`HashQueue::remove()` (main thread) waits **out of lock** on a **global edge atomic**
(`m_has_done_chunks.wait(false)`) for its in-flight chunk. `work()` — the only code that
clears that flag — is also main-thread-only and is dispatched via `main_thread::callback`,
so it cannot run while `remove()` owns the main thread. Once any prior completed-but-undrained
chunk has left the flag `true`, `wait(false)` returns immediately every iteration and
`remove()` degenerates into a **100% CPU busy-spin** until its own chunk's `chunk_done()`
lands. The fix restores the pre-`d24d0a25` predicate-`condition_variable` handoff (per-chunk
predicate wait under the lock; unconditional `notify_all()` under the lock), keeping the
modern `main_thread::callback([]{work();})` dispatch.

**Scope:** this removes the CPU burn (spin → quiet CV sleep). It does **not** remove the
pre-existing main-thread *block* on an in-flight chunk (true of the pre-bug CV version too),
and makes **no** claim about any observed live stall (a prior live core proved an unrelated
tracker self-deadlock was the real field wedge, with HashQueue in no stack).

### Red → green proof (cppunit unit test)

Validated by a new deterministic regression case, `test_hash_queue::test_remove_busy_spin`
(`test-hashqueue-busyspin.patch`), which forces the exact interleaving and measures the
waiting thread's consumed CPU (`CLOCK_THREAD_CPUTIME_ID`): a spin burns ~the full gate,
a CV sleep burns ~0. Host lacks automake/cppunit, so prove it in a throwaway `debian:13-slim`
container (default `./configure` keeps thread-identity asserts live):

```bash
# from this directory (build/), with both patches present here
docker run --rm -v "$PWD:/patches:ro" debian:13-slim bash -euxc '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update && apt-get install -y --no-install-recommends \
      build-essential autoconf automake libtool pkg-config git ca-certificates \
      libssl-dev libcurl4-openssl-dev libc-ares-dev zlib1g-dev libcppunit-dev
  git clone --depth 1 -b v0.16.29 https://github.com/rakshasa/libtorrent.git /src/lt && cd /src/lt
  autoreconf -vfi && ./configure && make -j"$(nproc)" CXXFLAGS="-O0 -g"
  git apply -p1 --verbose /patches/test-hashqueue-busyspin.patch           # add the regression test
  make -C test -j"$(nproc)" LibTorrent_Test_Data CXXFLAGS="-O0 -g"
  echo "=== RED (unpatched): expect test_remove_busy_spin to FAIL ===";  ./test/LibTorrent_Test_Data || true
  git apply -p1 --verbose /patches/libtorrent-hash-queue-lostwakeup.patch  # apply the fix
  make -j"$(nproc)" CXXFLAGS="-O0 -g" && make -C test -j"$(nproc)" LibTorrent_Test_Data CXXFLAGS="-O0 -g"
  echo "=== GREEN (patched): expect all data tests OK ===";               ./test/LibTorrent_Test_Data
'
```

Observed at v0.16.29 (2026-12-04): RED reports `Waiting-thread CPU consumed: 1.862816s
(threshold 0.200000s)` → `Run: 22 Failure total: 1`; GREEN passes all 22 `data` cases (upstream
added 10 since v0.16.18). The test patch and the fix both apply unchanged.

Observed at v0.16.18 (2026-07-25): RED reports `Waiting-thread CPU consumed: 1.998387s
(threshold 0.200000s)` → `Run: 12 Failure total: 1`; GREEN passes all 12 `data` cases (including
the existing `test_erase`/`test_erase_stress`). Same result as v0.16.15 — the defect is untouched
upstream. (`--enable-aligned` is gone from the recipe: upstream `1869178` deleted the option in
v0.16.14, so it only produced an "unrecognized options" warning.)
