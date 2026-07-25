# rtorrent — lean distroless daemon + web UI stack

[![CI](https://github.com/mlamp/rtorrent-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/mlamp/rtorrent-stack/actions/workflows/ci.yml)
[![License: GPL-2.0-or-later](https://img.shields.io/badge/license-GPL--2.0--or--later%20(OpenSSL%20exc.)-blue.svg)](LICENSE)
[![ghcr.io](https://img.shields.io/badge/ghcr.io-rtorrent-1f6feb?logo=docker&logoColor=white)](https://github.com/mlamp/rtorrent-stack/pkgs/container/rtorrent)

Tooling to replace the heavy nginx + PHP + ruTorrent stack with a **clean, lean,
distroless rtorrent daemon** plus a **modern web UI** — and the SCGI fix that made it
viable.

| Path | What |
|---|---|
| [`rtorrentd/`](rtorrentd) | **Clean rtorrent daemon image** — `ghcr.io/mlamp/rtorrent` (upstream v0.16.18, distroless `cc-debian13:nonroot`, `--without-ncurses`, hash-queue/bitfield fixes baked in). |
| [`build/`](build) | The SCGI EPIPE busy-loop **fix + A/B validation harness**. Also the source of the interim `rtorrent-rutorrent:0.16.10-scgifix` drop-in (patched binary on the crazymax stack). |
| [`docs/`](docs) | Root-cause analyses for the SCGI/tracker/bitfield daemon bugs. |
| [**mlamp/rtorrent-webui** ↗](https://github.com/mlamp/rtorrent-webui) | **TorUI** — the Go + Svelte web UI / SCGI bridge with the `/RPC2` proxy (`ghcr.io/mlamp/rtorrent-webui`). Its own repository. |

## The lean stack

`ghcr.io/mlamp/rtorrent` (daemon) + `ghcr.io/mlamp/rtorrent-webui` (UI, with the `/RPC2`
proxy so *arr clients need no nginx `scgi_pass` shim) — see
[`docker-compose.example.yml`](https://github.com/mlamp/rtorrent-webui/blob/main/docker-compose.example.yml). Both images are
distroless, run as nonroot **uid 65532**, and share the SCGI socket.

## Background

rtorrent ≤ v0.16.12's SCGI thread could spin a CPU core to 100% when a large
`d.multicall` reply was abandoned mid-write (e.g. nginx/Sonarr giving up on a slow
>1000-torrent poll). The one-line fix landed upstream in **v0.16.13** — see
[`docs/`](docs) and [`build/`](build). The clean daemon image builds **v0.16.18**, so that fix
is included by construction; it adds local patches for the two defects still unfixed upstream —
the HashQueue lost-wakeup busy-spin and the `d.bitfield` NULL-deref. (The third patch, the SCGI
EPOLLHUP busy-loop, was retired at v0.16.18: upstream removed the error-event registration the
defect needed. See [`rtorrentd/README.md`](rtorrentd/README.md).)

## License

[GPL-2.0-or-later, with an OpenSSL linking exception](LICENSE) — inherited from rtorrent /
libtorrent, of which this repo packages and patches (the patches are GPL derivative works).
The `rtorrent-webui` UI is a separate project under Apache-2.0.
