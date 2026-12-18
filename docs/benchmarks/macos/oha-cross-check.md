---
title: oha cross-check (macOS, AC power)
tags:
  - zhttpd
  - research
---

# oha cross-check (macOS, AC power)

The published native macOS numbers in [README.md](README.md) were measured with
the Go load generator in `bench/macos/loadgen`, on battery power. After
`mise use -g aqua:hatoo/oha`, the same six scenarios were re-run with oha 1.17.0
and, because the machine was then on AC, also re-run with the Go generator on AC
so the two clients can be compared on the same power source.

- Machine: Apple M3 Max, 16 CPUs, 64 GiB, macOS 27.0.1, 4 workers, same
  `nginx.conf`, logs off, 64 connections, 3 s warm-up + 10 s window, 5 ABBA
  repetitions, medians.
- Power: both of these runs stayed on **AC Power** (charging) from start to end.
  The published run was on **battery**.
- oha 1.17.0 from `aqua:hatoo/oha`. The binary mise installed is
  **x86_64** (`Mach-O 64-bit executable x86_64`) and runs under Rosetta on this
  arm64 Mac. A native arm64 oha was not installed.
- Keep-alive-off with oha cannot use a 10 s window: new connections fill the
  macOS ephemeral port range (TIME_WAIT, `EADDRNOTAVAIL`). Those oha runs drain
  TIME_WAIT and send 10,000 requests. The Go generator closes with `SO_LINGER 0`
  and still uses the 10 s window, so that one scenario is not the same method.

Raw data: [oha/](oha/) (oha on AC), [loadgen-ac/](loadgen-ac/) (Go on AC).
Reproduce: `python3 bench/macos/run_macos.py run --client oha --scenarios 1k-ka-c64,100k-ka-c64,1m-ka-c64,10m-ka-c64,dyn-ka-c64,1k-noka-c64`.

## Requests/s and p99

| scenario | server | Go (battery, published) req/s | p99 ms | Go (AC) req/s | p99 ms | oha (AC) req/s | p99 ms | oha / Go AC | zhttpd/nginx Go battery | Go AC | oha AC |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 KiB keep-alive | zhttpd | 102,158 | 1.00 | 89,832 | 1.12 | 65,365 | 2.60 | 0.73x | **1.36x** | **1.39x** | **1.14x** |
| 1 KiB keep-alive | nginx | 75,356 | 1.35 | 64,495 | 1.42 | 57,247 | 1.85 | 0.89x | | | |
| 100 KiB keep-alive | zhttpd | 38,226 | 2.67 | 32,598 | 3.13 | 25,922 | 4.52 | 0.80x | 1.05x | 1.05x | 1.01x |
| 100 KiB keep-alive | nginx | 36,498 | 2.62 | 31,120 | 2.75 | 25,617 | 3.87 | 0.82x | | | |
| 1 MiB keep-alive | zhttpd | 7,261 | 13.4 | 6,100 | 14.1 | 4,646 | 22.2 | 0.76x | 1.21x | 1.06x | 1.01x |
| 1 MiB keep-alive | nginx | 6,015 | 15.5 | 5,748 | 15.4 | 4,588 | 19.0 | 0.80x | | | |
| 10 MiB keep-alive | zhttpd | 518 | 622 | 525 | 356 | 387 | 779 | 0.74x | 0.96x | 1.02x | 0.93x |
| 10 MiB keep-alive | nginx | 542 | 600 | 512 | 514 | 418 | 738 | 0.82x | | | |
| tiny dynamic | zhttpd | 102,165 | 0.94 | 95,432 | 1.03 | 69,843 | 2.25 | 0.73x | 1.00x | 1.07x | 0.98x |
| tiny dynamic | nginx | 102,320 | 0.91 | 89,375 | 1.10 | 71,245 | 1.26 | 0.80x | | | |
| 1 KiB, new connection | zhttpd | 15,211 | 4.89 | 15,156 | 4.98 | 11,642 | 10.80 | 0.77x | 1.01x | 1.02x | 0.90x |
| 1 KiB, new connection | nginx | 15,103 | 4.99 | 14,918 | 5.46 | 12,961 | 10.50 | 0.87x | | | |

Go AC vs oha AC is the like-for-like client comparison (same power). oha
throughput is lower on **both** servers (about 0.73–0.80x for zhttpd, 0.80–0.89x
for nginx). p99 is also higher with oha. This oha binary therefore did not show
a higher ceiling than the Go generator; the published Go numbers are not an
underestimate caused by a slow client. A native arm64 oha might be faster than
this Rosetta binary, and was not tried.

The Go AC run was itself a bit slower and noisier than the published battery run
(1 KiB keep-alive 89,832 vs 102,158 req/s, spread 24% vs 7%). The machine may
have been under a different load; the published battery figures stay the
headline numbers.

## Did the conclusions change?

No change to the headline reading, and the Go generator stays primary.

- Small-file keep-alive still favours zhttpd: 1.36x (Go, battery), 1.39x (Go, AC),
  1.14x (oha, AC). The oha margin is narrower because oha itself is slower and
  limits zhttpd more than nginx.
- Mid-size, large-file, dynamic and new-connection runs stay close to 1x on all
  three data sets (oha new-connection is 0.90x, but that oha method is
  request-count bound, not a 10 s window).
- Memory and binary size are unchanged (idle RSS still 0.27x, peak RSS still
  about a third of nginx).
