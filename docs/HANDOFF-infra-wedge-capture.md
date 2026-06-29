# Infra-agent task list — rtorrent wedge investigation (2026-06-09)

> **SUPERSEDED (2026-06-09T23:17Z):** the live core capture proved the wedge was a **TrackerWorker
> self-deadlock**, with HashQueue in *no* stack — see `RCA-rtorrent-scgi-main-wedge-2026-06-09.md` §0.
> The "leading mechanism … MAIN parked in HashQueue::remove" hypothesis below (§B') was **wrong** —
> the cautionary convergence case. That tracker bug is now fixed upstream (`04469ae8`, v0.16.14), so
> the local tracker-id patch was dropped at the v0.16.15 bump. NOTE: the HashQueue code *does* carry a
> separate, real defect — a **busy-spin** (not a low-CPU park), fixed by `libtorrent-hash-queue-lostwakeup.patch`;
> see `RCA-rtorrent-hashqueue-lost-wakeup-2026-06-27.md`. Do not conflate it with this (resolved) wedge.

Companion to `RCA-rtorrent-scgi-main-wedge-2026-06-09.md`. Engineering analysis is complete;
everything below is empirical work only the infra side can do. Priority order.

## A. Required changes to `wedge-capture.sh` (before the next wedge)

1. **TID→role mapping — do not trust comm.** Three of six threads report `rtorrent-main`
   (16-char names `rtorrent-tracker`/`rtorrent-session` fail the 15-char comm limit and inherit
   main's name). Identify roles by **TID creation order**: lowest = main, then disk, net,
   tracker, session, scgi. Also record each thread's epoll fd (arg 1 of the captured
   `syscall` line while in epoll_wait) — baseline mapping: main=3, disk=4, net=5, tracker=7,
   session=0xf, scgi=0xe. Print the resolved role next to every TID in `threads.txt`.
2. **FUSE liveness probe.** At capture time, from the host:
   `timeout 2 stat <session-dir-via-/mnt/user>` and
   `timeout 2 dd if=<existing small session file> of=/dev/null bs=4k count=1` —
   record exit codes and wall time. Discriminates environmental FUSE stall from
   process-internal wedge in one line.
3. **shfs capture.** Alongside the rtorrent threads, dump the shfs PID's threads:
   state/wchan/kstack, same format.
4. **Always capture BOTH daemons + shfs**, regardless of which one looks wedged
   (cross-daemon simultaneity is itself evidence). Include webui logs ±5 min for both.

## B. One-time forensics (answerable now, no wedge needed)

5. **SSH session 15:51:40–15:52:48Z (root, Tailscale):** shell history / session logs. Two
   questions: (a) did it issue RPCs to one or both `/RPC2` proxies (mass-abort suspect — an
   HTTP-client abort provably propagates to an SCGI mid-flight close via the proxy)?
   (b) did it run heavy I/O through `/mnt/user` (FUSE-stall suspect — `find`, `du`, backup)?
6. **16:37Z failed-restart forensics:** docker events + container exit codes for both daemons.
   Key discriminator: did `docker stop` hit its grace timeout (exit 137 ≈10 s after stop) —
   that is direct evidence of the shutdown-flush hang (`session_manager.cc:453/:461` waiting on
   fdatasync workers stuck in FUSE). Also: did the post-16:37 daemons serve **any** successful
   RPC before re-wedging (webui logs), or never come healthy?
7. **syslog/dmesg 15:45–16:50Z:** any shfs, FUSE, btrfs, NVMe errors or stalls.
8. **Webui logs around 15:51:56Z:** first RPC-timeout timestamp per daemon, and which call
   (poller multicall vs Sonarr queue vs proxy request).

## B'. NEW — the repro is now the instrument (highest-value item)

The trigger is confirmed and trivially armable (bulk `d.start` ~1000 torrents + `session.save`
under the 1 s poller → wedge in seconds, 2-for-2). The leading mechanism (two independent audits
agree) is **MAIN parked in libtorrent `HashQueue::remove` at `hash_queue.cc:98`**, not the save
pipeline. One controlled repro on the **debug/ASAN image** with capture closes it. Capture, in order:

11. **gcore + `thread apply all bt` at wedge time**, both daemons. The decisive reads:
    - **MAIN** (lowest TID) innermost frame: is it `std::atomic<bool>::wait` at
      `hash_queue.cc:98` (inside `HashQueue::remove` ← `DownloadWrapper::close`)? Dump the futex
      word `&HashQueue::m_has_done_chunks` — expect `false`. **This confirms/refutes C1.**
      (Alternatives to distinguish: `msync`/FUSE = C4; `session_manager.cc:558/461` condvar =
      save-pipeline; `m_mutex` = contention.)
    - **2nd futex thread**: expect **scgi** in `cancel_callback_and_wait` on its **per-task**
      `m_callback_id` (`scgi_task.cc:76`); read that atomic's `&0x7` counter (expect 1) and `0x8`.
    - Confirm **zero D-state** threads and **no** async fdatasync worker alive.
12. **Per-thread CPU sample** (`top -H`/`/proc/<tid>/stat` utime+stime delta) at wedge time —
    settles the **0%-park (lost-wakeup) vs 100%-spin** branch on the same `hash_queue.cc:98` flag.
13. **Error log grep** (now live) for the tell: a `hash_queue` DEBUG `"Removing index:<N> from
    queue."` (`hash_queue.cc:79`) with **no** matching later `"Passing index:<N> to owner"`
    (`:153`), and a `download_list` `"Closing download…"` line (`download_list.cc:261/276/290`)
    timestamped ~0.5 s after the `session.save` `i8:0` — **that close line is the smoking gun for
    the unproven trigger** (item (a) below).
14. **Open question to instrument:** *what* issues the close ~0.5 s after `session.save`? If the
    error log doesn't show a `Closing download…` near the wedge, the C1-via-close trigger is
    weaker than believed — capture full main-thread log lines for the 2 s around the freeze.

## C. Standing orders

9. **On any wedge: capture FIRST, restart SECOND.** Tier 0 + `--core` (gcore) on both daemons
   + shfs, then recover. Ship the tarball in the baseline layout.
10. **rtorrent error/critical logs are now live** (attached 2026-06-09; were dead before).
    Check them on every wedge — and periodically — for caught-exception lines; that is the
    direct evidence for the stranded-counter (N3) mechanism. Any hit: preserve the log and note
    the timestamp even if no wedge followed.

## D. Explicitly deferred — do NOT change yet

- `system.files.session.fdatasync.set = false` doesn't parse (live value 1). The fix is `= 0`,
  but it **changes the experiment** — apply only after the next capture or with explicit
  sign-off. Same for bypassing shfs with direct `/mnt/cache` binds (TECHNICAL_DEBT #5/#6).
- No ptrace/gdb against healthy production daemons (gcore at wedge time only).

## E. Deliverable format

Same layout as `rtorrent-wedge-baseline-20260609T211952Z.tar.gz`: per-daemon dirs
(`threads.txt` with resolved roles, `futex.txt` decodes, `SUMMARY.txt`), `image-bits/` only if
the image digest changed, plus (new) `shfs/` and `fuse-probe.txt`, and `webui-logs/`.
A wedge capture + the B-section answers close the investigation.
