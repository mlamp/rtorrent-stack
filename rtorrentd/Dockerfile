# Clean, lean rtorrent daemon — just the binary + its runtime libs on distroless.
#
#   Build: debian:13-slim (trixie / glibc), compile libtorrent + rtorrent v0.16.29.
#   Run:   gcr.io/distroless/cc-debian13:nonroot  (glibc, no shell, no pkg manager, nonroot).
#
# The runtime is self-contained: we copy rtorrent's FULL ldd closure into the image and rely
# on the base only for the glibc loader + libc, so it can't break on what the base ships.
# v0.16.29 already contains the SCGI EPIPE busy-loop fix (rakshasa 49625ab5e), the tracker-id
# self-deadlock fix (04469ae8) and — since v0.16.18 — the removal of the error-event
# registration that made the EPOLLHUP busy-loop reachable at all, and — since v0.16.15 — the
# libtorrent Bitfield::end() fix that retires our d.bitfield NULL-deref patch (see below). It
# still does NOT fix the HashQueue busy-spin (d24d0a25), so one local patch remains:
# libtorrent-hash-queue-lostwakeup.patch.
#
#   docker build -t rtorrent:dev .
#   ./release.sh            # multi-arch -> ghcr.io/mlamp/rtorrent:{0.16.29,latest}

ARG DEBIAN_VERSION=13
ARG LIBTORRENT_VERSION=v0.16.29
ARG RTORRENT_VERSION=v0.16.29

# ───────────────────────── build (glibc, matched to cc-debian13) ─────────────────────────
FROM debian:${DEBIAN_VERSION}-slim AS build
ARG LIBTORRENT_VERSION
ARG RTORRENT_VERSION
# -O2 (not -O3 -flto): the validated, reliably-building flags; opt level is irrelevant here.
ARG CXXFLAGS="-O2 -pipe -w"
# PKG_CONFIG must be set explicitly: rtorrent's vendored aclocal macros (ACLOCAL_AMFLAGS
# = -I scripts) provide a PKG_CHECK_MODULES that never runs PKG_PROG_PKG_CONFIG, so without
# this $PKG_CONFIG stays empty and every dependency check ("zlib", "libtorrent") is skipped
# as "untried" → "pkg-config could not be found or is too old".
ENV DEBIAN_FRONTEND=noninteractive \
    PKG_CONFIG=/usr/bin/pkg-config \
    PKG_CONFIG_PATH=/usr/local/lib/pkgconfig \
    LD_LIBRARY_PATH=/usr/local/lib

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential autoconf automake libtool pkg-config git ca-certificates \
      libssl-dev libcurl4-openssl-dev libc-ares-dev zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

# ---- libtorrent (rakshasa) --------------------------------------------------------------
# Local fix: HashQueue busy-spin (lost-wakeup), introduced by d24d0a25 and present
#   v0.16.13..master (still unfixed in v0.16.29 — the only hash_queue.{cc,h} change since
#   v0.16.15 is the logging macro, 24aef59f/e3c2c044). HashQueue::remove() (main thread)
#   waits OUT OF LOCK on a global edge atomic, m_has_done_chunks.wait(false); work() — the
#   only code that clears it — is also main-thread-only and cannot run while remove() owns the main thread, so once a prior
#   completed-but-undrained chunk left the flag true, wait(false) returns immediately every
#   iteration and remove() busy-spins at 100% CPU until its own chunk lands. Restore the
#   pre-d24d0a25 predicate-condition_variable handoff. See the patch header for full scope.
#
# (1) The v0.16.13 TrackerWorker self-deadlock patch was DROPPED at v0.16.15: fixed upstream by
#     04469ae8 in v0.16.14. See docs/RCA-rtorrent-scgi-main-wedge-2026-06-09.md.
# (2) libtorrent-scgi-epollhup-busyloop.patch is DROPPED at v0.16.18: upstream 09b150f
#     ("Removed unused add/remove error-event code") deleted Poll::insert_error/remove_error and
#     rtorrent ea2d22c stopped calling them, so SCgiTask::open() now registers EPOLLIN only. Its
#     remove_read() before main-thread processing therefore takes the mask to 0, which makes
#     PollInternal::modify() issue EPOLL_CTL_DEL — the fd leaves the epoll set entirely for the
#     duration of the RPC, so a bare EPOLLHUP can no longer be re-reported into the
#     matches-no-branch window (Window B) that spun the scgi thread. Our guard also keyed on
#     `poll_event->mask & EPOLLERR`, which is now unreachable by construction, i.e. the patch
#     would apply but be dead code. Verified: build/ harness, stock v0.16.18, MODE=hup -> PASS.
#     See docs/RCA-rtorrent-scgi-epollhup-2026-06-09.md.
# (3) ./configure takes no flags: --enable-aligned was deleted upstream by 1869178 (v0.16.14),
#     so since v0.16.15 it only produced an "unrecognized options" warning.
# (4) rtorrent-d-bitfield-null-deref.patch is DROPPED at v0.16.29: libtorrent eef3258f
#     ("empty Bitfield must have begin() == end()", tidied by 9ce6e2ca, both in v0.16.15) made
#     Bitfield::end() return begin() when the data is unallocated, so d.bitfield on a closed
#     torrent iterates an empty range and returns "" — exactly what our rtorrent-side guard
#     returned. Verified with the build/ harness: stock v0.16.13 SEGVs on d.bitfield of an
#     unallocated bitfield; stock v0.16.29 answers "" and stays up. The patch file stays in
#     build/ for the <= v0.16.14 A/B. See docs/RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md.
COPY libtorrent-hash-queue-lostwakeup.patch  /tmp/libtorrent-hash-queue-lostwakeup.patch
WORKDIR /src/libtorrent
RUN git init -q . \
 && git remote add origin https://github.com/rakshasa/libtorrent.git \
 && git fetch -q --depth 1 origin "${LIBTORRENT_VERSION}" \
 && git checkout -q FETCH_HEAD \
 && git apply -p1 --verbose /tmp/libtorrent-hash-queue-lostwakeup.patch \
 && autoreconf -vfi \
 && ./configure \
 && make -j"$(nproc)" CXXFLAGS="${CXXFLAGS}" \
 && make install \
 && ldconfig

# ---- rtorrent (no ncurses; bundled tinyxml2 xmlrpc) -------------------------------------
# Stock upstream: no local rtorrent patch since v0.16.29 (d.bitfield guard retired, see (4)).
WORKDIR /src/rtorrent
RUN git init -q . \
 && git remote add origin https://github.com/rakshasa/rtorrent.git \
 && git fetch -q --depth 1 origin "${RTORRENT_VERSION}" \
 && git checkout -q FETCH_HEAD \
 && autoreconf -vfi \
 && ./configure --with-xmlrpc-tinyxml2 --without-ncurses \
 && make -j"$(nproc)" CXXFLAGS="${CXXFLAGS}" \
 && make install \
 && ldconfig

# Fail the build if ncurses leaked in despite --without-ncurses.
RUN if ldd /usr/local/bin/rtorrent | grep -Eqi 'libncurses|libtinfo'; then \
      echo 'ERROR: rtorrent linked ncurses/tinfo despite --without-ncurses' >&2; exit 1; \
    else echo 'ok: no ncurses linkage'; fi

# ---- stage a self-contained rootfs: binary + full ldd closure (minus glibc core) --------
RUN set -eu; \
    mkdir -p /rootfs/usr/local/bin /rootfs/usr/local/lib /rootfs/etc/rtorrent \
             /rootfs/usr/share/licenses/rtorrent /rootfs/usr/share/licenses/third-party; \
    install -m755 /usr/local/bin/rtorrent /rootfs/usr/local/bin/rtorrent; \
    ldd /usr/local/bin/rtorrent | awk '/=> \//{print $3}' | sort -u | while read -r lib; do \
      case "$lib" in \
        */ld-linux*|*/libc.so.*|*/libm.so.*|*/libpthread.so.*|*/libdl.so.*|*/librt.so.*|*/libresolv.so.*) continue;; \
      esac; \
      install -m644 "$lib" /rootfs/usr/local/lib/ ; \
      # third-party license compliance: copy the dpkg copyright of every bundled system lib
      pkg="$(dpkg -S "$(readlink -f "$lib")" 2>/dev/null | cut -d: -f1 | head -1 || true)"; \
      if [ -n "$pkg" ] && [ -f "/usr/share/doc/$pkg/copyright" ]; then \
        cp "/usr/share/doc/$pkg/copyright" "/rootfs/usr/share/licenses/third-party/$pkg.copyright"; \
      fi; \
    done; \
    # GPL corresponding-source compliance baked into the image (GPLv2 §1 license + §3 source):
    cp /src/rtorrent/COPYING /rootfs/usr/share/licenses/rtorrent/COPYING; \
    cp /tmp/*.patch /rootfs/usr/share/licenses/rtorrent/; \
    # Writable dirs owned by the distroless nonroot uid; named volumes inherit this ownership.
    install -d -o 65532 -g 65532 /rootfs/run/rtorrent /rootfs/session /rootfs/downloads

# ───────────────────────────────── runtime (distroless) ─────────────────────────────────
FROM gcr.io/distroless/cc-debian13:nonroot
LABEL org.opencontainers.image.source="https://github.com/mlamp/rtorrent-stack" \
      org.opencontainers.image.licenses="GPL-2.0-or-later"
COPY --from=build /rootfs /
COPY rtorrent.rc /etc/rtorrent/rtorrent.rc
# GPLv2 §3(b) written offer for corresponding source (the patches + COPYING are staged in /rootfs).
COPY SOURCE_OFFER /usr/share/licenses/rtorrent/SOURCE_OFFER
ENV LD_LIBRARY_PATH=/usr/local/lib HOME=/session
VOLUME ["/session", "/downloads", "/run/rtorrent"]
EXPOSE 6881 6881/udp
# -n: skip the default ~/.rtorrent.rc; load our config explicitly (it lives in /etc, not a volume).
ENTRYPOINT ["/usr/local/bin/rtorrent", "-n", "-o", "import=/etc/rtorrent/rtorrent.rc"]
