# Investigation dossier — rtorrent v0.16.13 full-RPC wedge ("fifth bug" family)

**Date:** 2026-06-09 (living document — update on next capture)
**Severity:** high — all RPC stops (reads time out, socket still accepts), seeding state unknown,
~0% CPU, recovery only by restart; on 2026-06-09 two daemons wedged simultaneously.
**Affected:** production image `ghcr.io/mlamp/rtorrent:0.16.13` @ `1b74b491`
(BuildID `b1029acf…`, unstripped, EPOLLHUP patch + d.bitfield guard verified present in the
shipped binaries by disassembly).
**Status:** **RESOLVED 2026-06-09T23:17Z by live core capture (3-for-3 controlled repro).** Root
cause is a **TrackerWorker self-deadlock on a non-recursive `std::mutex`** — NONE of the prior
source-only hypotheses (C1 HashQueue, C3/C4 session, N3 stranded counter, the two-id cycle). See
§0. The cores overturned the entire prior analysis; this is the cautionary case for "capture
before fixing." Fix is fork-side libtorrent (§0). Original investigation (§1-§7) retained below
for provenance, now superseded.

## 0. RESOLVED — TrackerWorker self-deadlock (proven by core + source)

**Evidence (identical on both daemons, offline-symbolized cores + live-attach agree):**
- `futex.txt`: MAIN (TID 252204) and TRACKER (TID 252268) both park on the **same** address
  `0x564b7f8da740`; scgi/session/disk/net all healthy in `epoll_wait`. CPU sample: all 0% (park,
  not spin). The historical "main+scgi" signature was the **comm-truncation trap (D3)** — the
  second `rtorrent-main` comm is the TRACKER thread, not scgi.
- Mutex word: `__lock=2, __owner=9, __kind=0` (non-recursive, locked-with-waiters). **LWP 9 is
  the tracker thread — it owns the mutex and is blocked re-acquiring it.**
- TRACKER backtrace: `TrackerHttp::update_tracker_id` ← `process_success` ← `receive_done` ←
  `process_callbacks` (processing the post-mass-start announce burst).
- MAIN backtrace: `tracker::Tracker::is_enabled()` ← `resume_save_tracker_settings` ←
  `DownloadStorer::build_streams` ← `SessionManager::process_pending_builds` (the session.save
  build path) — the **second victim**, blocked on the tracker's held mutex.

**Source proof (libtorrent v0.16.13):**
- `TrackerWorker::m_mutex` is a plain `std::mutex` (non-recursive), `tracker_worker.h:101`;
  `lock_guard()` = `std::scoped_lock(m_mutex)` (`:64`).
- `TrackerHttp::process_success` takes `lock_guard()` at `tracker_http.cc:527`, then at `:531`
  (only when the response has a `"tracker id"` key) calls `update_tracker_id` (`:378`) →
  `set_tracker_id_safe` (`tracker_worker.h:142`), which takes `lock_guard()` **again on the same
  non-recursive mutex** → **self-deadlock**. `process_failure` has the identical bug (`:514`
  lock → `:517` call).
- **Intermittency explained:** triggers only when a tracker's announce/scrape response includes
  a `"tracker id"` field. A 1294-torrent mass-start announce burst makes that near-certain;
  steady-state polling almost never does. The disk/hash thread is a **red herring** — HashQueue
  appears in **no** stack.
- **Why session.save "looked like" the trigger:** it is merely the most common main-thread path
  that touches a tracker mutex (`resume_save_tracker_settings` → `Tracker::is_enabled`); once the
  tracker thread self-locks, the next main-thread tracker access parks the daemon. **Likely
  unifies wedge A too** (no save needed — any main-thread tracker access suffices).

**Fix (fork-side libtorrent, minimal & intent-preserving):** `update_tracker_id` is called ONLY
under the worker lock (both call sites verified: `tracker_http.cc:507,531`), so it must not call
the locking `_safe` setter. Add a non-locking `TrackerWorker::set_tracker_id(const std::string&)`
(assumes lock held: `m_tracker_id = id;`) and have `update_tracker_id` call that instead of
`set_tracker_id_safe`. (Alternative: make `m_mutex` recursive — works but masks the design flaw;
not preferred.) Ship alongside the EPOLLHUP + d.bitfield patches.

**Secondary (fork-side, confirmed by the run):** `system.files.session.fdatasync` is **un-settable
after startup** in this build (not the earlier-suspected rc parse bug) — the RPC setter faults
"cannot be changed after startup", and `= 0` is ineffective across a verified restart. It stays
hard-on, aggravating the **separate** shutdown-flush slow-fdatasync SIGKILL (not the deadlock).
TECHNICAL_DEBT #5 rewritten.

**Validation staged:** swap to the fixed image tag and re-run `repro-wedge.sh --go`; surviving
bulk-start + session.save (and the restore path) means the all-started state finally sticks.

Cores retained on r2d2 (3.8 G tv / 1.5 G movies) for follow-up gdb reads on request.

**This is NOT** the EPIPE spin (`RCA-rtorrent-tv-scgi-cpu-2026-06-08.md`), the EPOLLHUP spin
(`RCA-rtorrent-scgi-epollhup-2026-06-09.md`), the multicall GPF, or the d.bitfield SEGV
(`RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md`). Those are 100%-CPU spins or crashes.
This family is **0%-CPU parks**: threads blocked forever in futex waits.

Source trees referenced below: `src/libtorrent-0.16.13/` (LT), `src/rtorrent-0.16.13/` (RT),
v0.16.10 comparison trees in `src/libtorrent/`, `src/rtorrent/`. Webui client: `webui/`.

---

## 1. The callback primitive — verified semantics (the theorem everything rests on)

Each callback id is a shared `std::atomic<uint32_t>` (`make_callback_id()`,
LT `src/torrent/system/callbacks.h:13`). Bit layout:

| bits | meaning |
|---|---|
| `0x7` | **in-flight counter** — held ONLY while a thread is mid-`fn()` in `process_callbacks` (fetch_add LT `thread.cc:402` → fetch_sub `:417`) or transiently mid-enqueue (`:122`→`:154`) |
| `0x8` | two-thread mutual-cancel handshake flag (`thread.cc:215-243`) |
| `≥0x10` | cancellation epoch — queued callbacks whose recorded epoch mismatches are skipped unexecuted (`thread.cc:407-410`) |

`Thread::cancel_callback_and_wait(id)` (single-arg, `thread.cc:170-194`) **parks only while the
counter is ≥1** (waits at `:178`/`:186`); with counter 0 it CASes the epoch (`:191`) and returns
immediately. The two-arg form (`:204-244`) delegates to the single-arg wait whenever the caller is
not itself processing that id (`:209-211`); the `0x8` handshake engages only for self-cancel.
Dispatch helper: `system.cc:16-28`. Every counter decrement and the `0x8` clear are paired with
`notify_all` (`:154-155`, `:408-409`, `:417-418`, `:242-243`) — **the primitive has no lost
wakeup** (adversarially audited; `std::atomic::wait` re-checks the value, closing the
notify-before-park window).

**Corollaries used throughout this document:**

- **(T1)** Queued-but-unstarted callbacks hold **no** counter. Cancelling them never blocks.
- **(T2)** A thread parked in `cancel_callback_and_wait` holds **no** counter itself.
- **(T3)** One thread can hold at most **one** id's counter via execution
  (`m_callback_processing_id` is a single field, `thread.cc:413-415`; no nested
  `process_callbacks` — the interrupt drain at `poll_epoll.cc:243` runs between event
  dispatches, never inside a running `fn()`).
- **(T4)** Therefore: a persistent park on id Z requires some thread to be persistently
  mid-`fn()` on Z. Two threads parked on two distinct ids cannot both be waiting on the same
  single wedged thread.

## 2. The fifth bug — verified core (the part that survives review)

`d.erase` (RT `command_download.cc:729`) executes **on the main thread** inside the SCGI task's
callback id: scgi thread reads the request, posts it via
`main_thread::callback_interrupt(m_callback_id, …)` (RT `scgi_task.cc:376`), main runs
`rpc.process` synchronously. Two untimed synchronous cross-thread waits sit on that path:

- **C1 (hash):** `DownloadList::erase` → `close(*itr)` (RT `core/download_list.cc:203`) →
  `DownloadWrapper::close()` → `hash_queue()->remove(data())` (LT `download_wrapper.cc:104`) →
  if the disk thread already popped the chunk for hashing (`hash_check_queue.cc:80` returns
  false), main parks at `m_has_done_chunks.wait(false)` (LT `hash_queue.cc:98`), woken **only**
  by the disk thread's `chunk_done` (`:178`, asserts disk thread at `:166`). No timeout. The
  disk thread blocks in **mmap page-fault reads during SHA1** (`hash_check_queue.cc:115` is
  `hash_chunk->perform()` — *not* fdatasync).
- **C3 (session):** `download_list.cc:204` → `SessionManager::remove_download`
  (RT `session_manager.cc:138`, asserts main, locks `m_mutex`) → `remove_completely_unsafe`
  (`:509`) → `m_finished_condition.wait(lock)` (`:558`, comment at `:549`). Sole signaler: the
  per-request `std::async` save worker (`:369-376`, notifies even on its exception path). Waits
  only for **that download's** in-flight saves.

Both are **one-sided stalls**: no cycle exists. Exhaustive call-site enumeration found exactly
five blocking cancel-wait sites (scgi→main `scgi_task.cc:76`; tracker→main
`tracker_worker.cc:34`; resolver owner→net `resolver.cc:147/:151`; session→main shutdown-only
`session_manager.cc:226`; internal delegation `thread.cc:211`); the net/disk/save threads never
block on main, and main releases `m_mutex` inside the condvar wait. While main is wedged
mid-`fn()`, the scgi thread's `SCgiTask::close()` (`scgi_task.cc:76`) parks legitimately on the
task id — the faithful, observed scgi-side frame.

**Both waits exist functionally unchanged in v0.16.10** (condvar instead of atomic wait;
C3 wait at 0.16.10 `session_manager.cc:551`). This is a longstanding architectural defect, not a
0.16.13 regression.

## 3. Refuted theories ledger (do not re-chase)

| Theory | Verdict | Why |
|---|---|---|
| scgi↔main two-id mutual cancel-wait cycle (infra RCA 2026-06-09) | **REFUTED** | Needs a main→scgi blocking call site (none exists) AND violates (T2)/(T4): the scgi thread parked in `close()` holds no counter, so main's hypothetical wait would see counter 0 and return. Mass-close K connections drains serially and boundedly on a healthy main. |
| Tracker thread parks "whenever a concurrent teardown is in flight" while main is wedged under the SCGI id | **REFUTED as stated** | Violates (T3)/(T4): worker-id callbacks run only on main (`torrent/tracker/manager.cc:121/:143`) or the tracker thread itself; main mid-`fn()` on the SCGI id holds every worker id at 0 → `remove_events` cancels and returns. (Reopened in different form by N3 — see §5.) |
| `m_result_mutex` lock-order inversion | REFUTED | Every site is a lock/unlock fence (`scgi_task.cc:353-354,364-365,373-374,379-380`) or a guard over a trivial buffer op; never held across a wait. |
| Lost wakeup in the primitive / S1 as cause | REFUTED | §1. `cancel_callback`'s un-notified epoch bump (`thread.cc:165`) is benign: no wait predicate reads epoch bits. Adding `notify_all` there is a placebo, not a fix. |
| net-thread reverse edge (resolver) closes a cycle | REFUTED | Net thread never executes a blocking cancel-wait; resolver waits run owner→net only. |
| "New in 0.16.13" regression theory | REFUTED | §2 — both waits present in 0.16.10. |
| Graceful client FIN triggers `close()` mid-RPC on clean upstream | REFUTED | Read interest is dropped (`scgi_task.cc:156`); upstream `Poll::process` dispatches only EPOLLERR (`poll_epoll.cc:247`). Only RST/`SCgi::stop` reach it upstream. **Our EPOLLHUP patch deliberately widens this**: FIN during the in-flight window now also routes to `event_error()` → `close()` (verified in shipped `libtorrent.so.43` disassembly). |

## 4. Defect ledger (all real, found during this investigation)

| id | severity | defect | location |
|---|---|---|---|
| **F5** | high (architectural) | Untimed synchronous cross-thread waits (C1/C3) on the RPC-executing main thread | §2 |
| **N3** | high (latent) | `process_callbacks` is not exception-safe: a throw from `fn()` skips `fetch_sub`/`notify_all` (`thread.cc:417-418`) **and** leaves `m_callback_processing_id` stale (`:415` never runs) → id counter stranded ≥1 forever → any later `cancel_callback_and_wait` on it parks permanently. `event_loop` catches only `shutdown_exception`/`internal_error` (`thread.cc:291-300`); other exceptions unwind into rtorrent's cleanup, which itself then parks (`SCgi::stop` → `close()`). Converts a would-be crash into a silent 0%-CPU hang. |
| **N1** | medium | Busy-spin variant of C1, **new in 0.16.13**: if `m_has_done_chunks` is stale-`true` (another chunk's `work()` callback pending on main — which is the blocked thread), `wait(false)` returns instantly and the loop (`hash_queue.cc:86-99`) hot-spins at 100% CPU until the disk thread delivers. The 0.16.10 condvar version had no such mode. |
| **N2** | low | Main holds `m_mutex` across synchronous `DownloadStorer::unlink_files` (`session_manager.cc:152`) → other downloads' save completions queue behind a wedged main. Widens stalls; not a cycle. |
| **S2** | low | No-id delete path always takes the unprotected single-arg wait (`thread.cc:209`); blast-radius amplifier only (and only when its (T4) precondition holds). |
| **S3** | low (dead code) | `CurlGet::close_self` inverted predicate `wait && m_handle == nullptr` (`curl_get.cc:189`, compare `wait_for_close` `:81`); sole `wait=true` wrapper `close_and_wait` (`curl_get.h:153-156`) has zero callers. Fails open if ever wired. Inherited from 0.16.10. |
| **S1** | cosmetic | `cancel_callback` epoch bump without notify (`thread.cc:165`); benign (no waiter reads epoch). |
| **D1** | config | rc literal `system.files.session.fdatasync.set = false` does not parse → live value 1; every session save fdatasyncs through shfs FUSE. Fix is `= 0` (deferred — changes the experiment). |
| **D2** | observability (fixed 2026-06-09) | error/critical/warn log groups were never attached → rtorrent error log was 0 bytes; N3-class exception evidence was unobservable. Now attached live + persisted in rc. |
| **D3** | observability | Thread names `rtorrent-tracker`/`rtorrent-session` are 16 chars > 15-char comm limit → `pthread_setname_np` fails (LT `thread_tracker.h:25`, RT `thread_session.h:18`) → **3 of 6 threads report comm `rtorrent-main`** (real main + tracker + session). Upstream fix: shorten to ≤15 chars. |

## 4a. CONVERGENCE (2026-06-10, after the session.save forensics + two independent audits)

Two independent analyses — a competing investigation and a fresh 6-agent audit scoped
*at the save pipeline* — both land on the **same operational mechanism**, and the save-pipeline
audit scoped *itself* out (proved `session_manager.cc` `m_mutex` ordering is clean; no permanent
park there). **Leading operational mechanism = C1, reached via the hash-check close path:**

MAIN, executing a download **close** on the event loop, enters `HashQueue::remove` →
`m_has_done_chunks.wait(false)` (LT `hash_queue.cc:98`) and parks at **0% CPU** on a
futex. The wakeup is fragile: `m_has_done_chunks`/`m_done_chunks` are **global** (not per-download,
`hash_queue.h:59-62`); `chunk_done` notifies only on the false→true **edge** (`:175-178`); the sole
consumer/!resetter `work()` is **main-thread-only** (`:120-128`) and is locked out because main is
trapped inside `remove()`. So if the awaited chunk's done-event was already consumed by a prior
`work()`, or arrived while the flag was already true, **no notify ever reaches the waiter** → permanent
park. SCGI dies within ~0.5 s because RPC runs **on main** (`scgi_task.cc:376`); the fixed
100-slot `SCgiTask` pool (`scgi.h:14`) fills and new connections are accepted-then-dropped. The
scgi thread itself parks in `SCgiTask::close` → `cancel_callback_and_wait` on its **per-task** id
(`scgi_task.cc:76`) = the second futex thread. No exception → no crash (restarts=0). ✓ fits every
hard fact (futex not D-state, FUSE responsive, no kernel hung-task, ~2 futex threads, 45-min
permanence, no crash).

**CORRECTION to §2/§5:** I previously wrote "no erase ⇒ C1 unreachable in operation." **Wrong.**
The **hash-check lifecycle closes downloads without any `d.erase`:** `DownloadList::hash_queue`
calls `download->close()` (RT `download_list.cc:572`); `close_throw` (`:310`) and `close_directly`
(`:271`) likewise. Mass-starting ~1294 torrents drives exactly this close activity while the disk
thread is saturated hashing — wide-open C1 race. C1 is the **same wait** as the fifth-bug C1; only
its **trigger** was mis-scoped. (So this is not a separate "sixth bug" — it is fifth-bug C1 with a
corrected, broader trigger.)

**CORRECTION to C4 (msync):** the futex-terminal / no-D-state / FUSE-responsive facts **refute**
the "main blocks in FUSE msync (D-state)" reading. C4's msync is real on the session.save path but
is **not** the terminal wedge state (msync would be D-state, 100% of one core, or a kernel
hung-task — none observed). Demoted.

**Two distinct faults, one victim:** (1) operational wedge = C1 HashQueue lost-wakeup (libtorrent);
(2) shutdown SIGKILL = separate **slow** fdatasync drain of ~1294 saves through shfs-FUSE with
`fdatasync` LIVE=1 (D1) in `flush_all_and_wait_unsafe` (`:446-461`) — a genuine slow drain, **not**
a deadlock; the condvar predicate-loop is correct. (Note: an already-wedged main may never even
reach `Control::cleanup`, so the SIGKILL can be the hash-queue park, not the flush, that eats the
grace.)

**Two honest unknowns the capture must settle** (both analyses flag them): (a) **the close
trigger** — *what* fires a close on main ~0.5 s after `session.save` specifically (auto-management?
view churn? a sync_force interaction?) is **unproven**; the tight 2-for-2 correlation with the
*save* (not the start) is not yet mechanistically explained. (b) **0%-park vs 100%-spin branch** —
the same flag yields a busy-spin when stuck-true; the observed 0% CPU selects the rarer
lost-wakeup branch, but only the gcore PC + a per-thread CPU sample confirms it.

**Durable fix (if confirmed):** make the `HashQueue::remove` done-wait level-triggered — let
`remove()` consume its own chunk under `m_done_chunks_lock` and re-check unconditionally, or use a
per-wait predicate condvar instead of the global edge flag (LT `hash_queue.cc:86-99,120-128,175-178`).

## 5. The 2026-06-09 incidents and the current hypothesis ranking

**Wedge A** (~14:01–14:10Z): followed webui recreates at 14:01:05Z / 14:06:00Z. Mass-close class.
Evidence destroyed by recovery restarts.

**Wedge B** (15:51:56Z tv / 15:51:57Z movies): **both daemons within 1 s**, 16 s into a root SSH
session (15:51:40–15:52:48Z); no recreate; in flight: webui 1 s read-only pollers + Sonarr queue
polls via the webui `/RPC2` proxy. **No `d.erase`/`d.close` anywhere in this stack's workload,
ever.** Restarts at 16:37Z did **not** durably clear it; 16:44/45Z restarts did. ~53 min to first
restart attempt, ~93 min to full recovery.

**Deployment facts that disarm mechanisms** (infra agent, verified): no erase ⇒ **C1/C3
unreachable in operation** (only the shutdown flush `session_manager.cc:453/:461` remains, at
restart); no `execute=` event handlers ⇒ waitpid disarmed. All I/O traverses Unraid shfs FUSE
(single-NVMe btrfs cache); fdatasync live-on (D1). **CORRECTION to an earlier note:**
`pieces.sync.always_safe=0` + 632 GB free disarms only the **MS_SYNC** upgrade
(`chunk_list.cc:272-274`) — it does **not** disarm msync. See C4 below.

**C4 (session.save / msync on main) — the workload-native trigger, no erase required.**
Confirmed by the infra agent as a cheap deterministic repro: ~1000 started torrents +
`session.save` under a 1 s poller wedged production within seconds, twice. Verified chain:
`session.save` (RT `command_local.cc:298`) → `DownloadList::session_save`
(`core/download_list.cc:71`) iterates **all** downloads → `save_resume_download`
(`session_manager.cc:69`, asserts main) queues `m_pending_builds` → `process_pending_builds`
callback runs **on main** under the SessionManager `m_callback_id`
(`session_manager.cc:235`, `:269` asserts main) → for each torrent (batched 16,
`max_concurrent_requests`) `DownloadStorer::build_resume_streams` (`download_storer.cc:38`) →
`torrent::resume_save_progress` (LT `resume.cc:165`) → `download.sync_chunks()`
(`torrent/download.cc` → `chunk_list()->sync_chunks(sync_all | sync_force)`) → since
`safe_sync()` is false and free disk is high, flags stay **MS_ASYNC** (`chunk_list.cc:329-336`)
→ `MemoryChunk::sync` → **`msync(MS_ASYNC)` on main** (LT `memory_chunk.cc:119`), across the
dirty chunks of all started torrents, **through shfs FUSE → btrfs**. MS_ASYNC is not free on
FUSE: the kernel hands writeback to the userspace fuse daemon and can block there under load.
So `session.save` puts **main itself** into a FUSE-backed msync — the missing in-operation
main-block path for Wedge B, needing no `d.erase`. Separately, 1000 torrents through the
16-worker `std::async` fdatasync pool saturates FUSE (the C3-class write side), and touching
every torrent maximizes the chance one serialization throws (arms N3). **The repro arms all
three leading hypotheses at once — which is exactly why it reproduces so easily.**

**Critical observational caveat (D3):** the original report "rtorrent-main and rtorrent-scgi both
parked on futex_wait_queue" is **ambiguous** — the "rtorrent-main" thread could be real main,
tracker, or session. Real main may have been healthy.

**Mechanism link verified in our own webui code:** the `/RPC2` proxy derives the SCGI context from
`r.Context()` (`webui/internal/api/rpc_proxy.go` `handleRPCProxy` → `reqCtx`,
`actions.go:31`), so an HTTP client abort propagates → ctx cancel → `defer conn.Close()`
(`webui/internal/scgi/client.go:134`) closes the SCGI connection **mid-flight**. One sweep
aborting requests against both proxies mid-flight = simultaneous `close()` walks on both daemons.

**Ranking for Wedge B** (a mass-close alone CANNOT wedge a healthy main — §3 — so a second
ingredient is required):

1. **N3 stranded counter(s)** — front-runner. One exception escaping a callback on main per
   stranded id; the same pathological event (diag sweep / oversized multicall, cf. the multicall
   GPF bug; `receive_write` throws >100 MB, `scgi_task.cc:393-394`) plausibly hits both daemons
   within 1 s. Explains: scgi thread parked forever (alone sufficient to kill all RPC — it does
   both request reads and response writes; kernel backlog still accepts), tracker thread parked
   on a second stranded worker id, real main healthy in epoll, ~0% CPU, per-process state.
   **Tension:** a *completed* restart resets all counters — the 16:37Z anomaly needs an
   additional explanation under N3 (e.g., the restart itself hung in shutdown flush).
2. **Environmental shfs/FUSE stall + shutdown-flush** — explains cross-daemon simultaneity
   (shared FUSE) and the restart anomaly natively (old process hangs in
   `flush_all_and_wait_unsafe` waits `:453/:461` on fdatasync workers stuck in FUSE → docker
   SIGKILL after grace; new process re-enters the same sick FUSE). **Tension:** with no erase,
   no in-operation path puts *main* into a FUSE wait; and a FUSE stall parks threads in D-state
   (FUSE wchan), not futex — discriminable in capture.
3. **Main wedged inside a worker-id tracker-event callback** (`manager.cc:121/:143` →
   TrackerController → rtorrent slots) — would make a genuine tracker-thread park consistent
   per (T4); the slot chain has not been audited for blocking ops. Doesn't explain simultaneity
   by itself.

## 6. Decision table for the next capture

Healthy fingerprint (baseline 2026-06-09T21:19Z, both daemons): 6 threads, **all** in
`do_epoll_wait`, zero futex waiters, zero D-state. TID creation order identifies roles:
main < disk < net < tracker < session < scgi (do **not** trust comm — D3).

| Capture shows | Verdict → action |
|---|---|
| scgi thread in `cancel_callback_and_wait`; a parked id with counter ≥1 while **no** thread is mid-`fn()` on it (no `process_callbacks`+`fn` frame owning it) | **N3** → exception-safety fix in `thread.cc` (+ find & fix the thrower; error logs now live) |
| real main innermost at `hash_queue.cc:98` + disk thread inside `HashCheckQueue::perform`/page-fault | **C1** (requires an erase-class command — would contradict workload facts; re-check what issued it) |
| real main at `pthread_cond_wait` in `remove_completely_unsafe` (`session_manager.cc:558`) + save worker in fdatasync | **C3** (same caveat) |
| real main D-state in `msync`/FUSE (`memory_chunk.cc:119`) inside `process_pending_builds`/`sync_chunks`; save workers in fdatasync; FUSE probe slow | **C4** → repro-confirmed; fix = move build/sync off the RPC main thread + FUSE/fdatasync remediation |
| session thread (3rd-from-last TID) at `:453/:461` flush waits + workers in fdatasync + FUSE probe slow/hung | **shutdown-flush / environmental** → fdatasync config fix + FUSE decision (TECHNICAL_DEBT #5/#6) |
| any thread D-state with FUSE/btrfs wchan; FUSE liveness probe times out | **environmental** → shfs investigation; rtorrent is victim |
| real main mid-`fn()` on a **worker** id + tracker thread parked on that same id | hypothesis 3 → audit the tracker-event slot chain |
| both scgi and another thread in `cancel_callback_and_wait`, each id's counter held by the other mid-`fn()` | the refuted cycle — would require reopening §3 (predicted: will not appear) |

## 7. Fix plan (held until the capture names the mechanism)

**rtorrent/libtorrent (the cure):**
1. **Deferred SCGI close** — `SCgiTask::close()` must not block the scgi thread on main. The
   blocking wait currently guarantees "callbacks finished/canceled" before `m_buffer` teardown
   (`scgi_task.cc:85-88`; `receive_write` writes the buffer **on main**, `:390-394`) — so the
   teardown must be sequenced after the in-flight callback retires (completion handoff /
   refcounted task lifetime), not merely posted later.
2. **Exception-safety in `process_callbacks`** (N3): RAII/try-catch around `fn()`
   (`thread.cc:413-418`) so counter decrement + notify + `m_callback_processing_id` reset run on
   the throw path.
3. **C1/C3 async-close** only if the capture implicates them: full async-close state machine
   (hazards verified: `slot_done` captures `this` `download_wrapper.cc:221`; NULL-hash delivery
   needed per `download_wrapper.cc:169-170` vs `hash_queue.cc:102`; `hash_queue.cc:150-151`
   throws on early-erased nodes). The narrow C3 form: defer `unlink_files` via session-path-keyed
   tombstone. **Known-wrong fixes:** notify-in-`cancel_callback` (placebo); deferring only the
   `download_list.cc:211-212` tail (block is upstream at `:203`); drain-callbacks-while-waiting
   (re-entrant `process_callbacks` clobbers `m_callback_processing_id` → real self-deadlock).
4. **Thread names ≤15 chars** (D3); **fdatasync rc parse** behavior (D1) at minimum documented.

**webui (containment, valuable regardless):**
1. **SIGTERM drain**: stop scheduling polls; in-flight requests keep their contexts (do **not**
   cancel a root ctx — that *is* the mass-close); grace ≲ docker `stop_grace_period`; then exit.
2. **Linger-reaper on timeout**: return the error immediately, keep draining the socket in the
   background (capped pool), close only after the response lands — removes mid-flight closes for
   slow-but-alive daemons. Applies to `/RPC2` proxy aborts too (decouple SCGI conn lifetime from
   the HTTP request ctx).
3. **Backoff/circuit-breaker** after timeout bursts; optional two-lane small `max_inflight`
   (polls vs actions) as perf hygiene — explicitly *not* a safety fix (§3: one mid-flight close
   suffices).

## 8. Artifacts

- Baseline captures + unstripped binary/libs: `~/tmp/rtorrent-wedge-baseline-20260609T211952Z.tar.gz`
  (server: `/mnt/cache/appdata/wedge-captures/20260609T211952Z-*`).
- Capture tooling: `/mnt/cache/scripts/diag/wedge-capture.sh` (+ `wedge-gdb` sidecar image); runbook in
  the IaC repo's `docs/OPERATIONS.md`.
- Infra task list: `docs/HANDOFF-infra-wedge-capture.md` (this repo).
- Futex word decode: `counter=val&0x7`, `deadlock=val&0x8`, `epoch=val>>4`; healthy = no thread in
  futex syscall 202 at all.
