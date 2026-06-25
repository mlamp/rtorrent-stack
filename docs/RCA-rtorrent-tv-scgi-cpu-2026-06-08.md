# RCA — rtorrent-tv SCGI thread pegs a CPU core (EPIPE `sendto`/epoll busy-loop)

- **Date:** 2026-06-08 (Tallinn)
- **Host:** r2d2 (Unraid), container `rtorrent-tv`
- **Status:** Root cause identified. Upstream defect (rakshasa rtorrent/libtorrent). Mitigations available; no clean local fix.
- **Severity:** Low impact (cosmetic to function) / Medium annoyance — ~1–1.7 wasted CPU cores, continuous.

---

## TL;DR

`rtorrent-tv`'s dedicated **`rtorrent-scgi` thread** spins at ~100–168% CPU
continuously. It is **not** hashing, downloading, tracker-bound, fd-bound, or
client-driven. It is a tight loop retrying `sendto()` on **dead SCGI client
sockets** whose peer closed the connection mid-response: every `sendto` returns
**`EPIPE`**, but rtorrent **never removes the broken fd from its epoll
write-set**, so `epoll_pwait` reports it writable forever and rtorrent retries
~15,000×/sec. The trigger is **large XML-RPC responses** (a 607 KB
`d.multicall` over all 1071 torrents from Sonarr/ruTorrent) that don't get
delivered before the client/nginx closes. The 212-torrent `rtorrent-movies`
instance never trips it because its responses are small and delivered instantly.
This is the `>1000 torrents` failure described in crazy-max/docker-rtorrent-rutorrent #477.

---

## Impact

- One CPU core (sometimes ~1.7) burned 24/7 → wasted power/heat. Verified ~4
  days continuous before investigation (TIME+ ≈ uptime).
- **No effect on downloads or seeding.** TV serves fine; XML-RPC still answers
  (~3 s) so Radarr/Sonarr/ruTorrent keep working.
- **Latent risk:** if the spin ever starves the XML-RPC healthcheck, the
  container goes `unhealthy` — and `restart: always` does **not** restart on
  `unhealthy` (no `autoheal` sidecar deployed). TV would not self-recover.

## Environment

| Component | Value |
|---|---|
| rtorrent | Rakshasa 0.16.10 (`system.client_version`) |
| libtorrent | 0.16.10 (`libtorrent.so.40.0.0`) |
| XML-RPC API | version 20 |
| Image | `crazymax/rtorrent-rutorrent:latest` (pinned digest `377bc208…`) |
| Binary | stripped musl PIE (`/usr/local/bin/rtorrent`, BuildID `54e781023f975c1b`) |
| Threads | `rtorrent main` ×3, `rtorrent-scgi`, `rtorrent-net`, `rtorrent disk` |
| Torrents | TV: **1071** (all complete/seeding) vs movies: 212 |
| SCGI path | nginx `unix:/var/run/rtorrent/scgi.socket` → rtorrent (`compose/media-stack/rtorrent-rpc.conf`) |

## Symptom

`docker stats`: `rtorrent-tv` 108–168% CPU while idle-seeding; `rtorrent-movies`
0.5%. `rtd health all` shows 0 downloading / 0 verifying / 0 stalled / 0 messages.

---

## Investigation (method + evidence)

All read-only. Tooling in `scripts/diag/` (see "Tooling" below). Process
inspection used a privileged/namespace-sharing alpine container with
`gdb`/`strace`, since the Unraid host lacks them and the rtorrent container is
minimal.

### 1. Which thread — `rtorrent-scgi`, pure on-CPU

Per-thread CPU (`/proc/<pid>/task/*/stat` deltas):

```
103%  rtorrent-scgi   (wchan=0, state=R)
  2%  rtorrent main
```

`/proc/<tid>/syscall` sampled 60× → all `running`; kernel stack empty. The
thread is overwhelmingly in userspace.

### 2. What it's calling — `strace -c` (6 s window)

```
% time     calls    errors  syscall
 86.33     23599            epoll_pwait
 13.29     94124    93872   sendto       ← 99.7% failures
  ...
```

~94k `sendto` in 6 s, 99.7% erroring, paired with epoll_pwait. Classic
EPOLLOUT busy-loop.

### 3. The actual failing calls — `strace -e sendto`

```
sendto(12270, "Status: 200 OK\r\nContent-Type: text/xml\r\nContent-"..., 607355, 0, NULL, 0) = -1 EPIPE (Broken pipe)
sendto(28,    "Status: 200 OK\r\nContent-Type: text/xml..."        , 188,    0, NULL, 0) = -1 EPIPE (Broken pipe)
sendto(6336,  "Status: 200 OK..."                                  , 188,    0, NULL, 0) = -1 EPIPE (Broken pipe)
sendto(12371, "Status: 200 OK..."                                  , 188,    0, NULL, 0) = -1 EPIPE (Broken pipe)
   …repeating, in a tight loop
```

- The payloads are finished **SCGI/XML-RPC responses** (`Status: 200 OK … text/xml`).
- **fd 12270 carries a 607,355-byte response** — the full-torrent-list
  `d.multicall` (Sonarr's download-client refresh / ruTorrent over all 1071 torrents).
- The peer (nginx in front of the SCGI unix socket, and/or the downstream
  Radarr/Sonarr/ruTorrent client) closed the connection before the write
  finished → `EPIPE`.
- The four stuck fds (28, 6336, 12270, 12371) are sockets and stay stuck.

### 4. The defect — fd never removed from epoll

`strace -e epoll_ctl` over the same window: **empty.** rtorrent issues *no*
`epoll_ctl(DEL/MOD)` on the broken fds. So they remain armed for `EPOLLOUT`,
`epoll_pwait` returns them writable every iteration, and rtorrent re-tries
`sendto` → `EPIPE` → forever.

### 5. Restart confirms self-sustaining

`docker restart -t 60 rtorrent-tv`: clean session reload (RPC up ~24 s,
`verifying: 0`), but CPU returned to **167%** within ~24 s — a fresh client poll
closed mid-response and re-stuck a socket immediately. **Restart is not a fix.**

---

## Root cause

> On the SCGI/XML-RPC **response-write path**, when `sendto()`/`write()` on the
> client socket returns `EPIPE` (peer closed mid-response), rtorrent/libtorrent
> fails to close the connection and **remove the fd from the epoll write-set**.
> The fd stays `EPOLLOUT`-armed, so the event loop busy-loops retrying the write.

It is triggered, not caused, by **large responses**: at 1071 torrents the
`d.multicall` reply is ~607 KB; the bigger/slower the response, the wider the
window for the client (or nginx's `scgi_read_timeout`, currently **15 s** in
`rtorrent-rpc.conf`) to give up and close before the write completes. Once one
socket sticks, the spinning thread is too busy to deliver subsequent responses
in time, so more sockets get closed mid-write → cascade (which is why CPU climbs
past 100% and recurs instantly after a restart). Movies (212 torrents, tiny
responses delivered instantly) never opens the window.

This matches **crazy-max/docker-rtorrent-rutorrent #477** ("scgi goes up to 100%
cpu … with more than 1000 torrents") and the **rakshasa/rtorrent #457** family
(CPU spikes from event-loop mishandling at scale).

### Ruled out (with evidence)

| Hypothesis | Verdict | Evidence |
|---|---|---|
| File-descriptor cap | ❌ | raised `network.max_open_files` 8192→16384; fds stable below cap; still 100% |
| ruTorrent polling | ❌ | 0 `httprpc` POSTs in 2 min |
| Failing/slow tracker (#457 HTTPS-timeout variant) | ❌ | all 1071 trackers healthy, 0 in retry |
| Heavy scheduled task | ❌ | schedules light & identical to movies; would syscall (this thread mostly doesn't) |
| Poll/epoll *I/O* wait | ❌ | thread is on-CPU; the syscalls it does make are instant-failing `sendto` |

---

## Where to look upstream (for a fix)

Repos (fully open source):

- rtorrent: <https://github.com/rakshasa/rtorrent>
- libtorrent: <https://github.com/rakshasa/libtorrent>

The SCGI server lives in rtorrent's RPC layer. In the modern (0.16.x) tree the
relevant pieces are roughly:

- `src/rpc/scgi.{h,cc}` and the per-connection task (historically
  `SCgiTask` / `rpc::scgi`), specifically the **write/error event handlers**
  (e.g. an `event_write()` that loops `write()`/`send()` until the buffer drains,
  and an `event_error()`).
- The poll abstraction in libtorrent: `src/torrent/poll_epoll.cc` /
  `src/net/` — the `remove_write()` / `EPOLL_CTL_DEL` path that an errored
  connection must invoke.

**Hypothesis to verify in source:** the SCGI write handler treats `EPIPE`
(and likely `ECONNRESET`) as a retryable/again condition, or its error path
doesn't reach the poll-removal/close. The fix is to treat `EPIPE`/`ECONNRESET`
on the SCGI response write as fatal for that connection: stop writing, remove
the fd from the (read **and** write) poll sets, and close it — same as any other
socket error. Reproduce by making a large `d.multicall` and closing the client
socket mid-read; observe whether the fd gets `EPOLL_CTL_DEL`'d.

### Reproduce

1. rtorrent with enough torrents that a `d.multicall2 "" main d.hash= d.name= …`
   reply is large (hundreds of KB).
2. Issue that call over SCGI and **close the client socket before reading the
   full response** (or set a short read timeout in the nginx/HTTP front).
3. Watch the rtorrent SCGI/event thread: it should spin at 100% with
   `strace -c` showing `sendto` … `EPIPE` and no `epoll_ctl` cleanup.

---

## Remediation

Local options (the loop itself can't be patched without rebuilding rtorrent):

1. **Restart** `rtorrent-tv` — clears stuck fds but recurs within seconds. Not a fix.
2. **Shrink the response** — get TV **under ~1000 torrents** (prune dead/0-peer
   seeds, or split into `tv` + `tv2`). Smaller/faster responses close the trigger window.
3. **Raise nginx SCGI timeouts** in `compose/media-stack/rtorrent-rpc.conf`
   (`scgi_read_timeout`/`scgi_send_timeout`, currently 15 s) so the front end
   doesn't close mid-response. (Trade-off: 15 s was deliberately short to surface
   rtorrent stalls quickly — see file comments.) May help less if the close is
   downstream-client-driven and fast.
4. **Reduce poll heaviness** — ensure no ruTorrent tab is left polling the TV
   instance; consider Sonarr's download-client refresh interval.
5. **`autoheal` sidecar** — safety net so an `unhealthy` TV self-restarts.
6. **Patch + rebuild rtorrent** with the fix above (the real cure).

### Already applied this session

- `network.max_open_files` 8192 → **16384** in `compose/media-stack/rtorrent-tv.rc`
  (right-sizing only — working set ~14.4k handles; **not** the CPU fix; see the
  in-file comment). Deployed to `/mnt/user/appdata/rtorrent-tv/data/rtorrent/.rtorrent.rc`.

---

## Tooling (read-only diagnostics, in `scripts/diag/`)

- `rtd` + `rtorrent-doctor.py` — XML-RPC via `python:3.13-alpine` (`ls/dl/info/peers/health/trackers`).
- `rt-cpu.sh` — per-thread CPU + kernel state for the hot rtorrent thread.
- `rt-rca.sh` — non-intrusive `/proc/<tid>/syscall` histogram.
- `rca-resolve.sh` — maps + gdb backtrace/disassembly of the hot path.
- `rca-strace.sh` — `strace -c` syscall histogram of the scgi thread.
- `rca-sendto.sh` — captures the failing `sendto()` calls (fd/dest/errno).

Process inspection pattern (no host strace/gdb needed):

```bash
docker run --rm --pid=container:rtorrent-tv --cap-add=SYS_PTRACE \
  -v /tmp:/host alpine sh /host/rca-strace.sh
```

## References

- crazy-max/docker-rtorrent-rutorrent #477 — scgi 100% cpu with >1000 torrents
  <https://github.com/crazy-max/docker-rtorrent-rutorrent/issues/477>
- rakshasa/rtorrent #457 — CPU usage 100% (event-loop at scale)
  <https://github.com/rakshasa/rtorrent/issues/457>
- rakshasa/rtorrent #501, #535, #580 — related 100% CPU reports
- Memory: `rtorrent-tv-scgi-100pct-cpu`; downloads-not-a-bug: `rtorrent-oncompletion-hash-looks-like-reset`
