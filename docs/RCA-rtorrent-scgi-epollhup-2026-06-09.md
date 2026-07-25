# RCA — rtorrent v0.16.13 `rtorrent-scgi` thread 100% CPU busy-loop (EPOLLHUP ignored)

**Date:** 2026-06-09
**Severity:** high — RPC stops responding, `/healthz` 503s, seeding stalls until manual recovery.
**Affected:** upstream rtorrent **v0.16.13** + libtorrent **v0.16.13** (the `rtorrentd/` image),
driven by the Go webui over **direct unix-socket SCGI** (~1 s poll, up to 8 in-flight, high churn,
graceful FIN closes). Reproduced on both a 1075-torrent and a 215-torrent instance, so it is **not**
torrent-count dependent.

> **RESOLVED UPSTREAM IN v0.16.18 (2026-07-25) — local patch retired.** libtorrent `09b150f`
> ("Removed unused add/remove error-event code") deleted `Poll::insert_error`/`remove_error`/`in_error`
> and the `EPOLLERR` interest bit, and rtorrent `ea2d22c` stopped calling them, so `SCgiTask::open()`
> now registers `EPOLLIN` only. The `remove_read()` in `SCgiTask::event_read()` therefore takes the
> poll mask to **0**, and `PollInternal::modify()` issues `EPOLL_CTL_DEL` — Window B below no longer
> exists as a *poll* state: the fd is out of the epoll set entirely while the main thread processes the
> RPC, so a bare `EPOLLHUP` cannot be re-reported. (Our guard also keyed on `poll_event->mask & EPOLLERR`,
> which is unreachable by construction now, i.e. it would apply but be dead code.) Measured with the
> `build/` harness — 32 workers, 15000-entry multicalls, 30 s sustained flood, `rtorrent-scgi` thread CPU:
> **v0.16.15 stock** 85% flat during the flood and still 24% five seconds *after* it stopped (FAIL);
> **v0.16.18 stock, unpatched** 29% flat during (tracking offered load) and 0.0% the instant the flood
> stopped, with the fd count back to baseline (PASS). The patch file is kept in `rtorrentd/` and `build/`
> for the ≤ v0.16.17 A/B and the v0.16.13 ASan freeze. Everything below documents the defect as it
> existed in v0.16.13..v0.16.17.

**This is NOT the EPIPE bug.** rtorrent commit `49625ab5e` ("close SCGI task on EPIPE to stop
`event_write()` busy-loop"), shipped in v0.16.13, is present and working. This is a **second, distinct
spin path** that the EPIPE fix structurally cannot reach. See the prior RCA
(`RCA-rtorrent-tv-scgi-cpu-2026-06-08.md`) for the EPIPE story.

---

## Root cause

`torrent::system::Poll::process()` in libtorrent (`src/torrent/system/poll_epoll.cc`) **never handles
`EPOLLHUP`.** `grep -r EPOLLHUP` across all of libtorrent v0.16.13 returns **zero hits**.

The dispatch loop (poll_epoll.cc:241-277) has exactly three branches:

```c
if (itr->events & EPOLLERR) { ... event_error(); continue; }          // line 247
if (itr->events & EPOLLIN  && poll_event->mask & EPOLLIN)  { event_read();  }   // line 268
if (itr->events & EPOLLOUT && poll_event->mask & EPOLLOUT) { event_write(); }   // line 273
```

Two epoll facts make this a defect:

1. **`EPOLLHUP` (0x010) and `EPOLLERR` (0x008) are distinct bits, and a graceful peer close (FIN)
   raises `EPOLLHUP` *without* `EPOLLERR`.** A clean shutdown is not an I/O error.
2. **`EPOLLHUP`/`EPOLLERR` are always reported regardless of the interest mask, and the poller is
   level-triggered** (no `EPOLLET` anywhere in the tree). So an unconsumed HUP is re-reported on
   *every* `epoll_wait()` until the fd is closed/removed.

### The trigger: the async read→process→write window

The multi-threaded SCGI rewrite (new in the 0.16.x line) splits one request across two threads. From
`src/rpc/scgi_task.cc`:

| Step | Code | Task fd epoll interest mask |
|---|---|---|
| accept | `open()` → `insert_read()` + `insert_error()` (scgi_task.cc:40-41) | `EPOLLIN \| EPOLLERR` |
| request fully read | `event_read()` → **`remove_read(this)`** (scgi_task.cc:156), then `receive_call()` (174) dispatches the RPC to the **main thread** | **`EPOLLERR` only** |
| response ready | result callback on the main thread → **`insert_write(this)`** (scgi_task.cc:360) | `EPOLLOUT \| EPOLLERR` |
| response sent | `event_write()` → `send()` → `close()` | (closed) |

The middle row is the **vulnerable window** — it is open for the entire duration of the main-thread
RPC (e.g. a `d.multicall` over thousands of torrents — tens of ms or more). The single-threaded
pre-rewrite flow had no such window, which is why this is a regression.

### Why it spins

If the webui closes the connection gracefully during that window, the kernel level-triggers
`EPOLLHUP` (possibly with `EPOLLIN` for the EOF). In `Poll::process()`:

- `itr->events & EPOLLERR` → **false** (HUP, not ERR).
- `itr->events & EPOLLIN && poll_event->mask & EPOLLIN` → **false** — the mask gate blocks it, because
  `remove_read()` cleared `EPOLLIN` from the mask.
- `itr->events & EPOLLOUT && poll_event->mask & EPOLLOUT` → **false** — write not yet armed.

**No branch fires. The fd is never consumed and never closed.** Level-triggered `epoll_wait()` returns
it again immediately, forever → the `rtorrent-scgi` thread pins one core at ~100% CPU. Confirmed in
production: `comm=rtorrent-scgi`, ~101 jiffies/s, and `strace` shows `epoll_wait(...) = 1` returning
`{EPOLLHUP}` in a tight loop with zero `recvfrom`/`sendto`.

**Why the EPIPE fix can't help:** `event_write()` is never called in this window (the fd isn't armed
for `EPOLLOUT`), so closing-on-EPIPE inside `event_write()` is dead code for this path.

### Why now / why both instances

The old nginx front-end held a single long-lived connection with a long `scgi_read_timeout`, so clients
almost never closed mid-RPC — the latent gap was never hit. The Go webui's `net/http` closes idle
connections aggressively and gracefully, so it lands in the window constantly. It's **close-timing
driven, not response-size driven**, which is why the 215-torrent instance wedges too.

### Sustained vs transient

A single occurrence is bounded — the window closes when the main thread calls `insert_write`
(→ `EPOLLOUT|EPOLLERR` → `event_write` → EPIPE → `close`, which *is* handled). But under the webui
workload windows overlap, and the spinning thread starves the CPU the **main thread** needs to finish
the RPC that would close the window — a positive feedback loop. Net effect: effectively continuous
100% CPU and dead RPC. (Note: a level-triggered always-ready fd makes `epoll_wait` return immediately
regardless of timeout, so the HUP fd alone is sufficient; the `timeout=0` callback path,
poll_epoll.cc:212, only tightens the spin.)

---

## The fix (libtorrent fork)

`src/torrent/system/poll_epoll.cc`, `Poll::process()` — route a hangup through the existing
error/close path, gated so it only affects fds that have **given up read interest** (the SCGI window):

```c
bool is_error = (itr->events & EPOLLERR) ||
                ((itr->events & EPOLLHUP) && (poll_event->mask & EPOLLERR) && !(poll_event->mask & EPOLLIN));

if (is_error) {
  ...
  poll_event->event->event_error();   // SCgiTask::event_error() == close()
  ...
}
```

Patch file: [`build/libtorrent-scgi-epollhup-busyloop.patch`](../build/libtorrent-scgi-epollhup-busyloop.patch)
(staged for the build at `rtorrentd/libtorrent-scgi-epollhup-busyloop.patch`, applied by the Dockerfile).

### Why this formulation, and why it is safe

- **`mask & EPOLLERR` gate** — only fds registered for error reporting can reach `event_error()`. Every
  read-only fd that is *not* error-registered (the internal wake `eventfd`, inotify dir-watch, ncurses
  stdin) keeps `is_error == false` on a bare HUP, so it never routes to `event_error()` and never hits
  the existing `!(mask & EPOLLERR) → throw` invariant (poll_epoll.cc:254).
- **`!(mask & EPOLLIN)` gate** — confines the new routing to fds that removed read interest. Every
  **still-reading** fd (peer connections mid-download, the listener, resolvers) keeps its exact current
  path: a HUP arriving with read interest falls through to `event_read()` and drains the final buffered
  data via `recv()==0` before closing. No peer-protocol behavior changes.
- **Event-type audit (all threads):** the only event whose `event_error()` is reachable by this clause
  *and* exhibits the bug is `SCgiTask`, whose `event_error()` is a plain `close()` →
  `remove_and_close()` clears the mask to 0 and drops the fd from the epoll set, so it stops being
  level-triggered. Throwing `event_error()` impls (`EventFd`, `Listen`, `UdnsResolver`, `UdpRouter`)
  are internal/UDP/listen fds that don't take a stream HUP and/or keep `EPOLLIN`, so the gates exclude
  them. No new throw paths.
- **Hot path unchanged:** idle wake `eventfd` events carry neither `EPOLLERR` nor `EPOLLHUP`, so
  `is_error` is `false` and the loop is byte-for-byte as before, plus one bitmask test per ready event.

### Alternatives rejected

- *rtorrent-only: keep read interest armed during processing* — **unsafe**: `event_read()` would
  recv into `m_buffer` while the main thread reads/overwrites it for the response → data race. (This is
  exactly why `remove_read()` exists.) Also wouldn't catch a bare HUP with no readable data.
- *rtorrent-only: arm `EPOLLOUT` up front* — would fire `event_write()` continuously before a response
  exists. Wrong layer.
- *rtorrent-only timer to sweep stale tasks* — the thread is already pegged; the timer never runs in
  time. Doesn't address the poller-level gap.
- *libtorrent: fold HUP into the IN/OUT branches* — the mask has neither bit in the window, so it still
  skips → doesn't fix it.
- *libtorrent: route any HUP to `event_error()` unconditionally* — crashes on the throwing
  `event_error()` impls and read-only fds. The `mask & EPOLLERR` gate is mandatory.

### kqueue (macOS dev builds): no change needed

`poll_kqueue.cc` registers per-filter (`EVFILT_READ`/`EVFILT_WRITE`). During the window the read filter
is `EV_DELETE`d and write isn't added yet, so the fd has **no active filter** — kqueue reports nothing
for it (no spin). The bug is epoll-specific. The production daemon is Linux/epoll only; the patch is
intentionally kept minimal and does not touch kqueue.

---

## Validation (A/B with the existing harness)

The existing `build/repro.py` "abort" mode closes *after* the reply is queued — that exercises the
**write window** (EPIPE, already fixed). To hit **this** bug we need a "hup" mode that closes *during*
main-thread processing, while the mask is `EPOLLERR`-only:

1. Open the SCGI socket, send a **complete, valid** RPC whose reply needs slow main-thread work (large
   `d.multicall` / many entries), then `shutdown(SHUT_RDWR)`+`close()` **without reading the reply** —
   the FIN lands while the task is dispatched to the main thread. Keep a tight burst going (CONNS=8,
   matching the webui) so at least one fd is inside the window at any instant.
2. Sample the `rtorrent-scgi` thread (`comm == "rtorrent-scgi"`) CPU via
   `/proc/$PID/task/$TID/stat` (utime+stime) for a few seconds **after** the burst ends, plus the
   open-fd delta — reuse `validate.sh`'s sampler unchanged.
3. Expected, A/B on the same `rtorrentd/Dockerfile` build (stock v0.16.13 vs patched libtorrent):
   - **Stock:** thread stays ~100% after the burst, leaked stuck sockets — **FAIL**.
   - **Patched:** each HUP → `event_error()` → `close()`, thread returns to ~0%, no fd leak — **PASS**.
4. Keep the existing "functional" (200 OK) and "abort" (EPIPE/write-window still fixed) checks green on
   both builds. Optional: enable `LOG_CONNECTION_FD` and confirm the patched build logs
   `epoll->N : scgi-task : close event` for the HUP'd fds while stock logs none.

> Note: triggering the repro briefly wedges the instance (the trigger *is* the bug). Recover with the
> stop → clear stale `rtorrent.lock` → start runbook (~1 min; the daemon runs as PID 1, so a SIGKILL
> leaves a lock claiming "PID 1 alive" and the restart crash-loops until the lock is removed).

---

## Provenance

Two independent code traces converged on the identical defect, location, mechanism, and fix site; a
4-lens adversarial verification (epoll semantics / async window / wedge dynamics / regression surface)
confirmed all four at high confidence, and a full per-thread event-type audit cleared the patch. This
is a live, unfixed upstream defect in libtorrent ≤ v0.16.13 — worth an upstream issue/PR to rakshasa in
addition to the fork patch.
