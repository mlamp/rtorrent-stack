# RCA — libtorrent HashQueue lost-wakeup / busy-spin (incomplete torrents stuck "hashing")

**Date:** 2026-06-27
**Severity:** medium — `HashQueue::remove()` can burn a full CPU core (100% busy-spin) on the
main/event-loop thread while a torrent's in-flight hash chunk is still being checked; in a
close/shutdown race where the disk thread stops first it can hang permanently at 100% CPU.
**Affected:** upstream libtorrent **v0.16.13 … master** (`src/data/hash_queue.{cc,h}` are
byte-identical across that range). The `rtorrentd/` image previously built v0.16.13; this is
fixed at the v0.16.15 bump by `libtorrent-hash-queue-lostwakeup.patch`.
**Status:** root-caused at source, **fixed**, and proven by a deterministic red→green cppunit
regression test (`test_hash_queue::test_remove_busy_spin`). No upstream fix exists on any branch.

> **Read this first — mechanism correction.** The triggering report (issue #14) described the
> symptom as torrents stuck `d.hashing != 0` / `d.is_hash_checking == 0` / `d.is_open == 0` at
> **low CPU**, "draining only on an unrelated hash event," and root-caused it to a *permanent
> low-CPU park* in `HashQueue::remove()`. Adversarial source analysis (with a Docker repro)
> shows that exact triad is **self-contradictory against this code**: `remove()` and `work()`
> are both main-thread-only, so the real failure is a **100% CPU busy-spin**, not a low-CPU park,
> and an unrelated `chunk_done()` *converts a park into a spin* — it never drains `remove()`.
> This is the same area where two prior audits *converged* on "MAIN parked in HashQueue::remove"
> and a live core **disproved them** (real cause then: an unrelated TrackerWorker self-deadlock;
> see `RCA-rtorrent-scgi-main-wedge-2026-06-09.md` §0 and `MEMORY.md`). **This patch fixes a
> real, source-confirmed busy-spin defect; it makes no claim to explain any observed field
> stall.** Capture before attributing.

## The defect

`src/data/hash_queue.cc`, `HashQueue::remove()`. When a download is closed/stopped while one of
its chunks is mid-hash, `remove()` must wait for the in-flight chunk to finish:

```cpp
bool result = ThreadDisk::thread_disk()->hash_check_queue()->remove(hash_chunk);
if (!result) {                       // chunk already dequeued by the disk thread -> in flight
  while (true) {
    { auto lock = std::scoped_lock(m_done_chunks_lock);
      auto itr = m_done_chunks.find(hash_chunk);
      if (itr != m_done_chunks.end()) { m_done_chunks.erase(itr); break; } }
    m_has_done_chunks.wait(false);   // <-- OUT-OF-LOCK wait on a GLOBAL edge atomic
  }
}
```

`m_has_done_chunks` is a single global `std::atomic<bool>`, **shared** between two unrelated
concerns: (a) de-duplicating the `main_thread::callback([this]{work();})` dispatch in
`chunk_done()`, and (b) this `remove()` wakeup. `chunk_done()` (disk thread) only flips it
`false→true` on the CAS edge and `work()` (main thread) is the *only* code that clears it
(`hash_queue.cc:128`, on draining the map).

### Why it busy-spins (thread topology, proven by asserts)

- `HashQueue::remove()` runs on the **main thread**: it calls `HashCheckQueue::remove()`, which
  `assert`s `main_thread::thread_id()` (`hash_check_queue.cc:64`). Callers: `Download::hash_stop()`
  (`download.cc:186`) and `DownloadWrapper::close()` (`download_wrapper.cc:104`), reached via the
  main-thread RPC callback path (`scgi_task.cc` marshals RPC execution to main).
- `HashQueue::work()` `assert`s `main_thread::thread_id()` (`hash_queue.cc:121`) and is dispatched
  **only** via `main_thread::callback`.
- `HashQueue::chunk_done()` runs on the **disk thread** (`assert` `disk_thread::thread_id()`,
  `hash_queue.cc:166`).

So while `remove()` owns the main thread inside its `while(true)` loop, the queued `work()`
callback **cannot run** — and `work()` is the only thing that clears `m_has_done_chunks`.
Therefore, if any *prior* completed-but-undrained chunk left the flag `true` (its `work()`
callback still pending behind the current main-thread task), `m_has_done_chunks.wait(false)`
returns **immediately on every iteration** (the value is `true`, not the awaited `false`), and the
loop hot-spins at 100% CPU until `remove()`'s own chunk's `chunk_done()` lands. If the disk thread
is stopped first (close/shutdown race), that chunk never arrives → permanent 100%-CPU hang.

`std::atomic<bool>::wait` is value-carried (it re-checks the value before sleeping), and all flag
mutations are lock-serialized with the map, so a classic *lost notification* cannot strand a
main-thread waiter forever at low CPU. The observable defect is the **spin**.

### Regression provenance

Introduced by libtorrent **`d24d0a25`** ("Removed SignalBitfield and replaced it with callbacks",
2026-06-01) — a refactor, not a crash fix. It replaced the prior **predicate-`condition_variable`**
handoff with this global edge atomic *and* replaced the old `m_slot_has_work` SignalBitfield with
`main_thread::callback([]{work();})`. The callback modernization is desirable; conflating the
`remove()` wakeup onto the dispatch edge-flag is the regression. (The same trigger used to *crash*
— `libtorrent#684` — which the rework turned crash → spin.) `d24d0a25` is an ancestor of v0.16.13,
v0.16.14, and v0.16.15; `hash_queue.{cc,h}` are unchanged since, through `master` (`2128158f` /
later) — confirmed by `git diff`.

## The fix

Restore the pre-`d24d0a25` predicate-`condition_variable` handoff for the `remove()`/`chunk_done()`
rendezvous, while **keeping** the modern `main_thread::callback([]{work();})` dispatch:

- `remove()` blocks on a `std::condition_variable m_cv` with a **per-chunk predicate** under
  `m_done_chunks_lock` (`m_cv.wait(lock, [&]{ return m_done_chunks.find(hash_chunk) != end; })`),
  then erases its chunk. No spin (it sleeps); no lost wakeup (predicate re-checked under the lock).
- `chunk_done()` issues `m_cv.notify_all()` **unconditionally and under the lock**, *outside* the
  CAS. This is the single load-bearing invariant: a second `chunk_done()` whose CAS fails (flag
  already `true`) must still release a `remove()` waiting on *that* chunk. (A `.h` comment forbids
  re-adding `.wait()`/`.notify` on `m_has_done_chunks`, to stop a future edit reintroducing the bug.)
- `m_has_done_chunks` is **kept** but demoted to a pure callback-dedup edge flag (its `.wait()`/
  `.notify_all()` removed). `work()` is unchanged; it always fully drains the map, so the
  empty→non-empty edge always re-arms even after `remove()` consumed a chunk.

This is a byte-faithful restoration of long-shipped, known-good code (`d24d0a25~1`).

### Scope (do not over-claim)

The fix eliminates the CPU burn (spin → quiet CV sleep). It does **not** remove the pre-existing
main-thread *block* on a genuinely in-flight chunk (true of the pre-bug CV version too): a
disk-thread-stopped shutdown race becomes a quiet **0%-CPU** hang rather than a 100%-CPU hang.
No `work()`/`remove()` consume race is introduced — they remain main-thread-only and cannot
interleave (a parked `m_cv.wait` does not pump the main callback queue), so there is no new
double-`slot_done`/double-free or ABA. The `HashChunk*` map key is owned by the node and freed only
*after* the wait, so it is stable for the wait's duration.

## Validation — deterministic red → green

`test_hash_queue::test_remove_busy_spin` (carried as `build/test-hashqueue-busyspin.patch`,
upstream layout `test/data/test_hash_queue.{cc,h}`) forces the exact interleaving on the real
disk-thread fixture: it gates chunk **A**'s `chunk_done()` until after chunk **B** has set the
edge flag and `remove(NULL)` has entered its wait, then measures the *waiting thread's* consumed
CPU via `CLOCK_THREAD_CPUTIME_ID` — a spin burns ~the full gate, a CV sleep burns ~0. A watchdog
releases the gate so the case terminates on both builds.

Built in `debian:13-slim` (default `./configure` → `-g -DDEBUG`, thread-identity asserts live):

| Build | `test_remove_busy_spin` | result |
|---|---|---|
| stock v0.16.15 + test | waiting-thread CPU ≈ **2.0 s** (threshold 0.20 s) | **FAIL (RED)** |
| + `libtorrent-hash-queue-lostwakeup.patch` | waiting-thread CPU ≈ 0 | **PASS (GREEN)** — all 12 `data` cases |
| stock **v0.16.18** + test (re-run 2026-07-25) | waiting-thread CPU **1.998387 s** (threshold 0.200000 s) | **FAIL (RED)** |
| + `libtorrent-hash-queue-lostwakeup.patch` | waiting-thread CPU ≈ 0 | **PASS (GREEN)** — all 12 `data` cases |
| stock **v0.16.29** + test (re-run 2026-12-04) | waiting-thread CPU **1.862816 s** (threshold 0.200000 s) | **FAIL (RED)** — `Run: 22 Failure total: 1` |
| + `libtorrent-hash-queue-lostwakeup.patch` | waiting-thread CPU ≈ 0 | **PASS (GREEN)** — all 22 `data` cases |

The existing `test_erase` / `test_erase_stress` stay green on both (no regression). The full
production `rtorrentd` image builds end-to-end at v0.16.15 and at v0.16.18 with this patch. Recipe:
`build/README.md` ("HashQueue busy-spin"). The test patch itself needed a one-line context rebase for
v0.16.18 (upstream moved `chunk_manager.h` under `data/` in `test_hash_queue.cc`); the fix patch
applies unchanged, since `hash_queue.{cc,h}` are byte-identical v0.16.15 ↔ v0.16.18.

## Patch set at the v0.16.15 bump (context)

- **Added:** `libtorrent-hash-queue-lostwakeup.patch` (this RCA). Applies clean v0.16.13..master.
- **Dropped:** `libtorrent-tracker-id-selfdeadlock.patch` — **fixed upstream** by `04469ae8`
  (v0.16.14); the upstream fix is the same shape (`*_unsafe` setter under the held lock). The
  local patch no longer applies to v0.16.15.
- **Kept:** `libtorrent-scgi-epollhup-busyloop.patch` and `rtorrent-d-bitfield-null-deref.patch`
  (both still needed, apply clean; the v0.16.15 `if (!(mask & EPOLLERR)) throw` guard does not trip
  the HUP route, which requires `mask & EPOLLERR`).

### Update at the v0.16.18 bump (2026-07-25)

This patch is **still required** (red→green re-run above). `libtorrent-scgi-epollhup-busyloop.patch`
was **retired**: libtorrent `09b150f` + rtorrent `ea2d22c` removed the `EPOLLERR` registration the
defect needed, so an SCGI fd is `EPOLL_CTL_DEL`'d while its RPC runs on the main thread — see
`docs/RCA-rtorrent-scgi-epollhup-2026-06-09.md`. `rtorrent-d-bitfield-null-deref.patch` is unchanged
and still required.

### Update at the v0.16.29 bump (2026-12-04)

This patch is **still required** (red→green re-run above). The only `hash_queue.{cc,h}` change
v0.16.18 → v0.16.29 is the logging macro (`24aef59f`, `e3c2c044`); `remove()` still waits on
`m_has_done_chunks.wait(false)` out of lock. The fix and the test patch both apply unchanged.
`rtorrent-d-bitfield-null-deref.patch` was **retired**: the note above that it was "still required"
at v0.16.18 was wrong — libtorrent `eef3258f` (v0.16.15) had already made an unallocated
`Bitfield`'s `end()` equal `begin()`. See `docs/RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md`.
Possibly related to the field symptom in issue #5 (closed torrents left with `d.hashing != 0`):
rtorrent `f8c5b428` (v0.16.29) stops `d.close` from dropping a download that waits for its hash
check out of the hash queue, which had left it closed with `d.state=1`. That is a different defect
from this lost-wakeup and does not replace the patch.

## Upstream

No fix exists on any libtorrent branch (`git log --all` over `hash_queue.{cc,h}` shows only
`d24d0a25` and pre-bug cleanups). The patch and its cppunit test are written against the upstream
layout and are **upstream-ready**. Per issue #14 the chosen action was "report upstream"; carrying
the local patch (the daemon ships now) does not replace that — an upstream PR/issue to
`rakshasa/libtorrent` (predicate-CV restore + the regression test) is still pending and recommended.
If upstream lands a fix, prefer it and drop this patch (verify the shape is a predicate-CV restore
first).
