# rtorrent SCGI busy-loop — reproduction / fix-validation image
#
# Builds libtorrent + rtorrent from source on Alpine, then bakes in a self-contained
# validation harness (repro.py + validate.sh). Supports two busy-loops:
#   - EPIPE      (v0.16.10 write-window) : MODE=abort
#   - EPOLLHUP   (v0.16.13 proc-window)  : MODE=hup
#
# For the EPOLLHUP A/B the differ is the LIBTORRENT patch (APPLY_HUP_PATCH). IT ONLY
# REPRODUCES ON <= v0.16.17: v0.16.18 removed the error-event registration the defect needs
# (libtorrent 09b150f + rtorrent ea2d22c), so build the A/B pair pinned to v0.16.15:
#   stock : APPLY_HUP_PATCH=0  (bug present  -> scgi thread pegs a core in MODE=hup)
#   fixed : APPLY_HUP_PATCH=1  (bug repaired -> scgi thread stays idle)
#
#   docker build -t rtorrent-scgi:stock --build-arg APPLY_HUP_PATCH=0 \
#     --build-arg LIBTORRENT_REF=v0.16.15 --build-arg RTORRENT_REF=v0.16.15 -f build/Dockerfile build
#   docker build -t rtorrent-scgi:fixed --build-arg APPLY_HUP_PATCH=1 \
#     --build-arg LIBTORRENT_REF=v0.16.15 --build-arg RTORRENT_REF=v0.16.15 -f build/Dockerfile build
#   docker run --rm -e MODE=hup rtorrent-scgi:stock   # expect FAIL
#   docker run --rm -e MODE=hup rtorrent-scgi:fixed   # expect PASS
#
# At v0.16.18+ MODE=hup PASSes with APPLY_HUP_PATCH=0 — that is the measurement that retired
# the patch from rtorrentd/. Measured (32 workers, 15000-entry multicalls, 30s sustained flood;
# scgi-thread CPU):
#   v0.16.15 stock : 85% flat during, 24% still burning 5s AFTER the flood stopped -> FAIL
#   v0.16.18 stock : 29% flat during, 0.0% the moment the flood stopped            -> PASS
#   v0.16.29 stock : 24% flat during, 0.2% in the 4s after, fds back to baseline   -> PASS
#
# The HashQueue busy-spin (d24d0a25) is validated by the cppunit unit test, NOT this SCGI
# repro; APPLY_HASHQUEUE_PATCH carries the fix. See build/README.md for the red->green recipe.
ARG ALPINE_VERSION=3.24
FROM alpine:${ALPINE_VERSION}

# Build flags mirror upstream (crazymax) minus -flto, for faster iteration.
# Optimisation level is irrelevant to the bug, which lives in control flow.
ARG CXXFLAGS="-O2 -w"

RUN apk add --no-cache \
      build-base automake autoconf libtool pkgconf git \
      zlib-dev openssl-dev curl-dev c-ares-dev ncurses-dev linux-headers \
      python3 bash procps-ng \
 && echo "/usr/local/lib" > /etc/ld-musl-x86_64.path \
 && echo "/lib" >> /etc/ld-musl-x86_64.path \
 && echo "/usr/lib" >> /etc/ld-musl-x86_64.path

ENV PKG_CONFIG_PATH=/usr/local/lib/pkgconfig
ENV LD_LIBRARY_PATH=/usr/local/lib

# ---- libtorrent (the EPOLLHUP fix + HashQueue lost-wakeup fix live here) ----
# APPLY_HUP_PATCH toggles the EPOLLHUP busy-loop fix (only meaningful at <= v0.16.17; it still
# applies at v0.16.18+ but is dead code there); APPLY_HASHQUEUE_PATCH toggles the HashQueue
# busy-spin fix (d24d0a25; v0.16.13..v0.16.29 and master — still no upstream fix). The HashQueue
# defect is exercised by the cppunit unit test rather than this SCGI repro harness — see
# build/test-hashqueue-busyspin.patch and the red->green recipe in build/README.md.
# (The v0.16.13 tracker-id self-deadlock toggle is DROPPED: fixed upstream by 04469ae8 in
#  v0.16.14, no longer applies to v0.16.15. See docs/RCA-rtorrent-scgi-main-wedge-2026-06-09.md.)
ARG LIBTORRENT_REPO=https://github.com/rakshasa/libtorrent.git
ARG LIBTORRENT_REF=v0.16.29
ARG APPLY_HUP_PATCH=0
ARG APPLY_HASHQUEUE_PATCH=0
COPY libtorrent-scgi-epollhup-busyloop.patch /tmp/scgi-hup.patch
COPY libtorrent-hash-queue-lostwakeup.patch /tmp/hash-queue.patch
WORKDIR /usr/local/src/libtorrent
RUN git init -q . \
 && git remote add origin "${LIBTORRENT_REPO}" \
 && git fetch -q --depth 1 origin "${LIBTORRENT_REF}" \
 && git checkout -q FETCH_HEAD \
 && if [ "${APPLY_HUP_PATCH}" = "1" ]; then \
        echo ">> applying EPOLLHUP busy-loop patch"; git apply -p1 --verbose /tmp/scgi-hup.patch; \
      else echo ">> stock libtorrent (no EPOLLHUP patch)"; fi \
 && if [ "${APPLY_HASHQUEUE_PATCH}" = "1" ]; then \
        echo ">> applying HashQueue lost-wakeup patch"; git apply -p1 --verbose /tmp/hash-queue.patch; \
      else echo ">> stock libtorrent (no HashQueue patch)"; fi \
 && autoreconf -vfi \
 && ./configure \
 && make -j"$(nproc)" CXXFLAGS="${CXXFLAGS}" \
 && make install

# ---- rtorrent (keep RTORRENT_REF == LIBTORRENT_REF: rtorrent's configure requires the
#      matching libtorrent version. The EPIPE fix 49625ab5e is in every ref used here) --
# d.bitfield NULL-deref A/B: APPLY_BITFIELD_PATCH=0 stock (SEGV when details view
# requests d.bitfield on a closed/unallocated torrent); =1 applies the empty() guard.
# ONLY REPRODUCES ON <= v0.16.14: libtorrent eef3258f/9ce6e2ca (v0.16.15) made an unallocated
# Bitfield's end() == begin(), so stock d.bitfield returns "" (measured: v0.16.13 stock SEGV,
# v0.16.29 stock ""). Pin both refs to v0.16.13 for this A/B; the patch is retired from
# rtorrentd/. See docs/RCA-rtorrent-d-bitfield-null-deref-2026-06-09.md.
ARG RTORRENT_REPO=https://github.com/rakshasa/rtorrent.git
ARG RTORRENT_REF=v0.16.29
ARG APPLY_BITFIELD_PATCH=0
COPY rtorrent-d-bitfield-null-deref.patch /tmp/d-bitfield.patch
WORKDIR /usr/local/src/rtorrent
RUN git init -q . \
 && git remote add origin "${RTORRENT_REPO}" \
 && git fetch -q --depth 1 origin "${RTORRENT_REF}" \
 && git checkout -q FETCH_HEAD \
 && git rev-parse HEAD > /opt-rtorrent-sha 2>/dev/null || true \
 && if [ "${APPLY_BITFIELD_PATCH}" = "1" ]; then \
        echo ">> applying d.bitfield NULL-deref guard"; git apply -p1 --verbose /tmp/d-bitfield.patch; \
      else echo ">> stock rtorrent (no d.bitfield guard)"; fi \
 && autoreconf -vfi \
 && ./configure --with-xmlrpc-tinyxml2 --with-ncurses \
 && make -j"$(nproc)" CXXFLAGS="${CXXFLAGS}" \
 && make install

# Record what we actually built, for the validation banner.
RUN printf '%s\n' "${RTORRENT_REPO}" "${RTORRENT_REF}" > /opt-build-info

ENV HOME=/root
COPY rtorrent.rc /root/.rtorrent.rc
COPY repro.py validate.sh /opt/
RUN chmod +x /opt/validate.sh /opt/repro.py

# Default: run the A/B validation harness. Override CMD to get a shell.
CMD ["/opt/validate.sh"]
