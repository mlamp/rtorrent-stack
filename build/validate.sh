#!/bin/sh
# Validate whether this rtorrent build spins the SCGI thread on a closed peer.
#
# Two trigger modes (MODE env var):
#   abort  (default) -- EPIPE / write-window path: send full request, close before
#                       reading the reply; measure the scgi thread AFTER the burst.
#                       Catches the v0.16.10 EPIPE busy-loop.
#   hup              -- EPOLLHUP / processing-window path: W workers flood complete
#                       requests + graceful FIN for FLOOD_SECS, keeping fds in the
#                       EPOLLERR-only Window B; measure the scgi thread DURING the
#                       flood. Catches the v0.16.13 EPOLLHUP busy-loop.
#
# PASS = thread stays idle (dead fds were closed, fix present)
# FAIL = thread pegs a core (busy-loop, bug present)
set -u

SOCK=/tmp/rpc.sock
MODE=${MODE:-abort}
CONNS=${CONNS:-16}
WORKERS=${WORKERS:-32}
ENTRIES=${ENTRIES:-15000}
FLOOD_SECS=${FLOOD_SECS:-8}
MEASURE_SECS=${MEASURE_SECS:-4}
FAIL_THRESHOLD=${FAIL_THRESHOLD:-50}   # CPU% above this => FAIL
CLK=$(getconf CLK_TCK 2>/dev/null || echo 100)

echo "=================================================================="
echo " rtorrent SCGI busy-loop validation  (mode=${MODE})"
echo " built from: $(tr '\n' ' ' < /opt-build-info 2>/dev/null)"
echo "=================================================================="

mkdir -p /tmp/rt/session /tmp/rt/dl
rm -f "$SOCK"

# --- start rtorrent -------------------------------------------------------
rtorrent >/tmp/rtorrent.log 2>&1 &
RT_PID=$!

for _ in $(seq 1 50); do
  [ -S "$SOCK" ] && break
  if ! kill -0 "$RT_PID" 2>/dev/null; then
    echo "FAIL: rtorrent exited during startup"; cat /tmp/rtorrent.log; exit 1
  fi
  sleep 0.2
done
if [ ! -S "$SOCK" ]; then
  echo "FAIL: SCGI socket never appeared"; cat /tmp/rtorrent.log; exit 1
fi
echo "rtorrent up (pid $RT_PID)"

# --- locate the rtorrent-scgi thread -------------------------------------
find_scgi_tid() {
  for t in /proc/"$RT_PID"/task/*; do
    [ "$(cat "$t/comm" 2>/dev/null)" = "rtorrent-scgi" ] && { echo "${t##*/}"; return; }
  done
}
SCGI_TID=$(find_scgi_tid)
if [ -z "${SCGI_TID:-}" ]; then
  echo "FAIL: could not find rtorrent-scgi thread"; ls /proc/"$RT_PID"/task/*/comm; exit 1
fi
echo "scgi thread tid=$SCGI_TID"

thread_jiffies() {
  s=$(cat /proc/"$RT_PID"/task/"$SCGI_TID"/stat 2>/dev/null) || { echo 0; return; }
  s=${s#*) }
  echo "$s" | awk '{print $12+$13}'
}
cpu_pct_over() {  # $1 = seconds
  j0=$(thread_jiffies); sleep "$1"; j1=$(thread_jiffies)
  awk -v a="$j0" -v b="$j1" -v clk="$CLK" -v s="$1" 'BEGIN{ printf "%.1f", (b-a)/clk/s*100 }'
}
open_fd_count() { ls /proc/"$RT_PID"/fd 2>/dev/null | wc -l; }

# --- [1] functional RPC still works --------------------------------------
echo
echo "[1] functional RPC check"
if python3 /opt/repro.py functional "$SOCK" | sed 's/^/    /' | grep -q "200 OK"; then
  echo "    -> PASS (normal XML-RPC request answered correctly)"
else
  echo "    -> WARN (functional check did not confirm a 200 OK reply)"
fi

# --- [2] baseline ---------------------------------------------------------
echo
echo "[2] baseline scgi-thread CPU (2s, expect ~0%)"
BASE=$(cpu_pct_over 2)
FD_BEFORE=$(open_fd_count)
echo "    -> ${BASE}%   (open fds: ${FD_BEFORE})"

# --- [3]+[4] fire the trigger and measure --------------------------------
echo
if [ "$MODE" = "hup" ]; then
  echo "[3] firing the trigger: hup flood (${WORKERS} workers, ${ENTRIES} entries, ${FLOOD_SECS}s)"
  python3 /opt/repro.py hup "$SOCK" "$WORKERS" "$ENTRIES" "$FLOOD_SECS" >/tmp/hup.out 2>&1 &
  FLOOD_PID=$!
  sleep 1   # ramp: fill task slots + build the main-thread backlog
  echo
  echo "[4] scgi-thread CPU DURING the flood (${MEASURE_SECS}s)"
  HOT=$(cpu_pct_over "$MEASURE_SECS")
  wait "$FLOOD_PID" 2>/dev/null
  sed 's/^/    /' /tmp/hup.out
else
  echo "[3] firing the trigger: ${CONNS} connections, full request then close-before-read"
  python3 /opt/repro.py abort "$SOCK" "$CONNS" "$ENTRIES" | sed 's/^/    /'
  sleep 0.5
  echo
  echo "[4] scgi-thread CPU after the burst (${MEASURE_SECS}s)"
  HOT=$(cpu_pct_over "$MEASURE_SECS")
fi
sleep 1
FD_AFTER=$(open_fd_count)
echo "    -> ${HOT}%   (open fds: ${FD_AFTER})"

# --- verdict --------------------------------------------------------------
echo
echo "------------------------------------------------------------------"
VERDICT=$(awk -v h="$HOT" -v t="$FAIL_THRESHOLD" 'BEGIN{print (h>t)?"FAIL":"PASS"}')
if [ "$VERDICT" = "FAIL" ]; then
  echo " VERDICT: FAIL  -- scgi thread is spinning (${HOT}%): busy-loop present (mode=${MODE})"
  echo "                 fd delta: $((FD_AFTER - FD_BEFORE)) connection(s) stuck"
else
  echo " VERDICT: PASS  -- scgi thread idle (${HOT}%): bug not present (mode=${MODE})"
  echo "                 fd delta: $((FD_AFTER - FD_BEFORE)) (dead sockets were closed)"
fi
echo "------------------------------------------------------------------"

kill "$RT_PID" 2>/dev/null
[ "$VERDICT" = "PASS" ] && exit 0 || exit 1
