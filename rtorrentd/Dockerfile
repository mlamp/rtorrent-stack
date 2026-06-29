# Clean, lean rtorrent daemon — just the binary + its runtime libs on distroless.
#
#   Build: debian:13-slim (trixie / glibc), compile libtorrent + rtorrent v0.16.15.
#   Run:   gcr.io/distroless/cc-debian13:nonroot  (glibc, no shell, no pkg manager, nonroot).
#
# The runtime is self-contained: we copy rtorrent's FULL ldd closure into the image and rely
# on the base only for the glibc loader + libc, so it can't break on what the base ships.
# v0.16.15 already contains the SCGI EPIPE busy-loop fix (rakshasa 49625ab5e) and the tracker-id
# self-deadlock fix (04469ae8), but it does NOT fix the EPOLLHUP busy-loop (the scgi thread pins
# 100% CPU when a client closes mid-RPC: the fd is EPOLLERR-only during main-thread processing
# and libtorrent's epoll poller ignores EPOLLHUP) nor the HashQueue busy-spin (d24d0a25). We
# apply libtorrent-scgi-epollhup-busyloop.patch and libtorrent-hash-queue-lostwakeup.patch to
# close those paths. See docs/RCA-rtorrent-scgi-epollhup-2026-06-09.md and the patch headers.
#
#   docker build -t rtorrent:dev .
#   ./release.sh            # multi-arch -> ghcr.io/mlamp/rtorrent:{0.16.15,latest}

ARG DEBIAN_VERSION=13
ARG LIBTORRENT_VERSION=v0.16.15
ARG RTORRENT_VERSION=v0.16.15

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
# Local fix 1: close the SCGI EPOLLHUP busy-loop in torrent::system::Poll::process().
# Local fix 2: HashQueue busy-spin (lost-wakeup), introduced by d24d0a25 and present
#   v0.16.13..master. HashQueue::remove() (main thread) waits OUT OF LOCK on a global edge
#   atomic, m_has_done_chunks.wait(false); work() — the only code that clears it — is also
#   main-thread-only and cannot run while remove() owns the main thread, so once a prior
#   completed-but-undrained chunk left the flag true, wait(false) returns immediately every
#   iteration and remove() busy-spins at 100% CPU until its own chunk lands. Restore the
#   pre-d24d0a25 predicate-condition_variable handoff. See the patch header for full scope.
# (The v0.16.13 TrackerWorker self-deadlock patch is DROPPED here: fixed upstream by 04469ae8
#  in v0.16.14, and it no longer applies to v0.16.15. See docs/RCA-rtorrent-scgi-main-wedge.)
COPY libtorrent-scgi-epollhup-busyloop.patch /tmp/libtorrent-scgi-epollhup-busyloop.patch
COPY libtorrent-hash-queue-lostwakeup.patch  /tmp/libtorrent-hash-queue-lostwakeup.patch
WORKDIR /src/libtorrent
RUN git init -q . \
 && git remote add origin https://github.com/rakshasa/libtorrent.git \
 && git fetch -q --depth 1 origin "${LIBTORRENT_VERSION}" \
 && git checkout -q FETCH_HEAD \
 && git apply -p1 --verbose /tmp/libtorrent-scgi-epollhup-busyloop.patch \
 && git apply -p1 --verbose /tmp/libtorrent-hash-queue-lostwakeup.patch \
 && autoreconf -vfi \
 && ./configure --enable-aligned \
 && make -j"$(nproc)" CXXFLAGS="${CXXFLAGS}" \
 && make install \
 && ldconfig

# ---- rtorrent (no ncurses; bundled tinyxml2 xmlrpc) -------------------------------------
# Local fix: guard d.bitfield against an unallocated (closed/cache-evicted) bitfield;
# upstream 0.16.13 dropped the empty() guard 0.16.10 had -> NULL deref / SEGV when the
# details view requests d.bitfield on a closed torrent. See
# docs/RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md.
COPY rtorrent-d-bitfield-null-deref.patch /tmp/rtorrent-d-bitfield-null-deref.patch
WORKDIR /src/rtorrent
RUN git init -q . \
 && git remote add origin https://github.com/rakshasa/rtorrent.git \
 && git fetch -q --depth 1 origin "${RTORRENT_VERSION}" \
 && git checkout -q FETCH_HEAD \
 && git apply -p1 --verbose /tmp/rtorrent-d-bitfield-null-deref.patch \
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
