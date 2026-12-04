# RCA — rtorrent v0.16.13 `d.bitfield` NULL-pointer dereference (SEGV) on closed torrents

**Date:** 2026-06-09
**Severity:** high — a single RPC crashes the whole rtorrent process; on tv it crashed within
seconds of opening any torrent's **details** view, taking down RPC, `/healthz`, and seeding until
restart.
**Affected:** upstream rtorrent **v0.16.13** (the `rtorrentd/` image and the production
`0.16.13-scgihup` build). libtorrent v0.16.13 supplies the toxic data state but the missing guard
is in **rtorrent**. **Not** present in v0.16.10 — this is a **regression** introduced between
0.16.10 and 0.16.13.
**Status:** root-caused at source, fully reproduced + ASAN-symbolized, **fixed** —
`rtorrent-d-bitfield-null-deref.patch` (applied in `rtorrentd/Dockerfile`; A/B toggle
`APPLY_BITFIELD_PATCH` in `build/Dockerfile`).

> **RESOLVED UPSTREAM IN libtorrent v0.16.15 (2026-06-18) — local patch retired at the v0.16.29
> bump (2026-12-04).** libtorrent `eef3258f` ("Support bitfield: empty Bitfield must have begin() ==
> end()", tidied by `9ce6e2ca`) changed `Bitfield::end()` to return `m_data.get()` when `m_data` is
> null, so the `[nullptr, nullptr + size_bytes())` range in §2 below no longer exists: an unallocated
> bitfield iterates as empty and stock `d.bitfield` returns `""`, the same value our rtorrent-side
> guard returned. The rtorrent lambda itself is still unguarded, so the fix lives entirely in
> libtorrent. Measured with the `build/` harness (load a torrent, `d.open`, `d.close`, then
> `d.bitfield` over SCGI): **stock v0.16.13** SEGVs (`Caught Segmentation fault`, exit 134);
> **stock v0.16.29** answers `""` for every torrent and stays up, identical to the patched build.
> The v0.16.15 and v0.16.18 bumps missed this because they only checked the rtorrent lambda. The patch
> file is kept in `build/` for the ≤ v0.16.14 A/B. Everything below documents the defect as it existed
> in v0.16.13..v0.16.14.

**This is NOT the EPIPE spin, the EPOLLHUP spin, or the XML-RPC multicall GPF.** Those are 100%-CPU
busy-loops / heap corruption on *write/poll* paths. This is a clean **read of address `0x0`** on the
*command-evaluation* path. It is also **deterministic and single-threaded** — there is no race and no
use-after-free here, despite earlier working theories (UAF / data-race / EPOLLHUP). The ASAN report
that named `command_download.cc:650` was correct; this RCA pins *why* the obvious one-line "just add a
null check" instinct is right in spirit but wrong in detail (the check it would add already existed and
was deleted).

---

## Symptom & reproduction

- **Observed:** torrent *list* view loads fine; clicking a torrent's *details* crashes rtorrent.
  Confirmed operational rule on tv: "torui-tv details tab closed = stable; opening details = crash."
- **Why only details:** the details view requests `d.bitfield` (the per-piece progress map, rendered
  as a hex string); the list view does not. Matches "list normal, details error" exactly.
- **Why tv hard, movies rarely:** the crash only fires on torrents whose bitfield is **unallocated**,
  which is the steady state of a **closed / stopped / cache-evicted** torrent. tv had ~1043 closed
  torrents (NVMe cache eviction), so almost every details click hit one; movies (~103 closed) hit it
  far less.
- **Why synthetic floods ran clean:** the load generators never issued `d.bitfield`.

ASAN (release build with crash handlers disabled):

```
ERROR: AddressSanitizer: SEGV on unknown address 0x000000000000 (READ)
  #0 transform_to_hex_str<unsigned char const*>(SrcItr, SrcItr)  string_manip.h:321
  #1 transform_to_hex_str<torrent::Bitfield>(Bitfield const&)     string_manip.h:311
  #2 <lambda>                                                     command_download.cc:650
  ...
  #10 rpc::jsonrpc_call_command(...)                              jsonrpc.cc:164
  #14 SCgiTask::receive_call → ... → Thread::process_callbacks    scgi_task.cc / thread.cc
SUMMARY: SEGV string_manip.h:321 in transform_to_hex_str<unsigned char const*>
```

The `<lambda>` frame (not a named function) is the first concrete fingerprint of the regression — see
below.

---

## Root cause

### 1. A closed torrent's bitfield is `{ data = nullptr, size > 0 }`

When a download is closed, libtorrent frees the piece-completion bitmap but **keeps the bit count**:

- `FileList::close()` → `m_data.mutable_completed_bitfield()->unallocate();`
  (libtorrent `src/torrent/data/file_list.cc:487`).
- `Bitfield::unallocate()` sets `m_data = nullptr` and **does not touch `m_size`**
  (`src/torrent/bitfield.cc`).

So a closed torrent's `completed_bitfield` sits in the state `m_data == nullptr && m_size > 0`
(e.g. thousands of chunks).

### 2. `empty()` guards the *data* pointer, but `end()` is computed from *size*

From libtorrent `src/torrent/bitfield.h` (identical in 0.16.10 and 0.16.13):

```cpp
bool           empty()       const { return m_data == nullptr; }          // line 22
const_iterator begin()       const { return m_data.get(); }               // line 65
const_iterator end()         const { return m_data.get() + size_bytes(); }// line 66
size_type      size_bytes()  const { return (m_size + 7) / 8; }           // line 30
```

In the closed state:

```
begin() == nullptr
end()   == nullptr + size_bytes()   →  a NON-null pointer (m_size > 0)
begin() != end()
```

### 3. `transform_to_hex_str` iterates `begin()..end()` and dereferences `begin()`

libtorrent `src/torrent/utils/string_manip.h`:

```cpp
template <typename Container>
std::string transform_to_hex_str(const Container& src) {       // line 304/311
  return transform_to_hex_str(src.begin(), src.end());
}
template <typename SrcItr>
std::string transform_to_hex_str(SrcItr first, SrcItr last) {
  std::string dest;
  dest.reserve(std::distance(first, last) * 2);
  while (first != last) {                                       // begin()!=end() → enters loop
    dest += value_to_hex1(*first);                             // *nullptr → READ 0x0 → SEGV  (line 321)
    dest += value_to_hex0(*first);
    ++first;
  }
  return dest;
}
```

Because `begin() != end()`, the loop body runs and dereferences the **null** `begin()` on the first
iteration → `SEGV on 0x0`. (Note: the production agent's shorthand "begin==end==NULL → read of 0x0" is
*not* the mechanism — if `begin()==end()` the loop would not run at all. The crash requires `begin()`
null **and** `end()` non-null, which is exactly what `{null data, nonzero size}` produces.)

### 4. The regression: the `empty()` guard was removed between 0.16.10 and 0.16.13

**v0.16.10** (`src/command_download.cc`, our `src/rtorrent` mlamp checkout) — `d.bitfield` is a named
function **with a guard**:

```cpp
torrent::Object
retrieve_d_bitfield(core::Download* download) {
  const torrent::Bitfield* bitField = download->download()->file_list()->bitfield();
  if (bitField->empty())                       // <-- guard: closed torrent → ""
    return torrent::Object("");
  return torrent::Object(torrent::utils::transform_to_hex_str(*bitField));
}
...
CMD2_DL("d.bitfield", std::bind(&retrieve_d_bitfield, std::placeholders::_1));
```

**v0.16.13** (`src/command_download.cc:650`, fetched from `rakshasa/rtorrent@v0.16.13`) — inlined to a
lambda **with the guard dropped**:

```cpp
CMD2_DL("d.bitfield", [](auto* download, auto) {
    return torrent::utils::transform_to_hex_str(*download->download()->file_list()->bitfield()); });
```

That deletion is the entire bug. The `<lambda>` ASAN frame at `command_download.cc:650` is this exact
line.

---

## Why it is deterministic, not a race / UAF

The RPC command is marshalled to and executed on the **main thread**
(`scgi_task.cc:351` `main_thread::thread()->callback_interrupt_polling(... rpc.process ...)`), the same
thread that opens/closes downloads. There is no second thread mutating the bitfield during the read, so
the original UAF / data-race theories do not apply here. A closed torrent is *steadily* in the
`{null, size>0}` state, and the unguarded command dereferences it every single time → reliable crash on
every details click for a closed torrent. (The earlier "GPF in libc string op" on the non-ASAN build is
the same null read manifesting inside `std::string`/libc.)

---

## The fix

Restore the v0.16.10 guard, inline into the 0.16.13 lambda. `rtorrent-d-bitfield-null-deref.patch`:

```cpp
CMD2_DL("d.bitfield", [](auto* download, auto) -> std::string {
    const torrent::Bitfield* bitField = download->download()->file_list()->bitfield();
    if (bitField->empty())          // closed/cache-evicted → unallocated bitfield
      return std::string();
    return torrent::utils::transform_to_hex_str(*bitField);
  });
```

A closed torrent now returns an empty `d.bitfield` (its honest value — there is no allocated progress
map), exactly as 0.16.10 did. Minimal, behaviour-preserving for open torrents, no libtorrent change
required.

**Build wiring**
- `rtorrentd/Dockerfile` — `COPY` + `git apply -p1` the patch right after the rtorrent checkout
  (mirrors the libtorrent EPOLLHUP patch step). Ships in the production daemon image.
- `build/Dockerfile` — A/B toggle `APPLY_BITFIELD_PATCH` (0 = stock/crashes, 1 = fixed), parallel to
  the existing `APPLY_HUP_PATCH`.
- Source-of-truth checkouts live at `src/rtorrent-0.16.13` (mlamp fork remote set) and
  `src/libtorrent-0.16.13`. Patch verified to `git apply --check` cleanly against pristine v0.16.13.

### Optional defence-in-depth (not shipped)

The underlying landmine is that `Bitfield` exposes an iterator range `begin()..end()` that is non-empty
while `begin()` is null. A one-liner in libtorrent would neutralise it for **all** present and future
consumers:

```cpp
const_iterator end() const { return m_data == nullptr ? m_data.get() : m_data.get() + size_bytes(); }
```

Then `{null, size>0}` yields `begin()==end()` (empty range) and `empty()` stays consistent with
iteration. Deferred because it touches a hot primitive; vet `*(end()-1)` users first
(`clear_tail` bitfield.h:48, `is_tail_cleared` bitfield.h:27 — both only run on allocated bitfields).

---

## Sibling audit (other bitfield consumers in 0.16.13)

- **`core::Download::distributed_copies()`** (`src/core/download.cc:69`) calls `bitfield->get(i)`
  (which derefs `m_data`) in a loop, but is **guarded** by `if (avail == NULL) return 0;` — a closed
  torrent has a null `chunks_seen()` availability map, so it returns early before touching the null
  bitfield. Fragile (relies on the two pointers being null together) but **not currently a crash**.
- **`display/window_download_chunks_seen.cc:56`** iterates the bitfield, but it is **ncurses UI** code,
  not compiled into the headless `rtorrentd` build (`--without-ncurses`) and never reached over SCGI.
- **`command_peer.cc` `p.completed_percent`** guards `if (size_bits()==0) return` and only reads
  `size_set()/size_bits()` (no `m_data` deref) — safe.
- `d.hash`, `d.local_id`, `p.id` hex `HashString`/fixed buffers, never a `Bitfield` — safe.

`d.bitfield` is the only SCGI-reachable bitfield→hex path that dereferences `m_data` without a guard.

---

## Validation

1. **A/B repro:**
   `docker build --build-arg APPLY_BITFIELD_PATCH=0 -f build/Dockerfile build` → stock; issue
   `d.bitfield` against a closed torrent → SEGV.
   `--build-arg APPLY_BITFIELD_PATCH=1` → fixed → returns `""`, no crash.
2. **Production:** rebuild `rtorrentd/` image (patch is in the Dockerfile), redeploy
   `0.16.13-scgihup` → opening details on tv's closed torrents no longer crashes.
3. **Regression check:** open + actively-downloading torrents still return a populated hex bitfield
   (allocated `m_data`), unchanged from upstream.

---

## Timeline of the diagnosis (for the record)

1. Production agent symbolized the ASAN SEGV to `command_download.cc:650 → transform_to_hex_str(NULL)`
   and tied it to closed torrents + the details view. Correct location and trigger.
2. Static read of the **0.16.10** checkout initially suggested the guard already existed and the crash
   must therefore be a concurrent free (race/UAF) — because 0.16.10's `retrieve_d_bitfield` *does*
   guard, and the command runs on the main thread.
3. Fetching the **actual deployed 0.16.13** source resolved the contradiction: 0.16.13 inlined the
   command into a lambda and **dropped the guard**. Deterministic null deref, no race. Fix = restore
   the guard.
