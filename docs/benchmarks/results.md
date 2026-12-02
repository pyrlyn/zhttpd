| size | metric | zhttpd | nginx | zhttpd / nginx |
|---|---|---:|---:|---:|
| 1 KiB | requests/s (keep-alive) | 331,925 | 197,259 | 1.68x |
| 1 KiB | p50 ms (keep-alive) | 0.18 | 0.32 | 0.58x |
| 1 KiB | p95 ms (keep-alive) | 0.25 | 0.37 | 0.67x |
| 1 KiB | p99 ms (keep-alive) | 0.29 | 0.42 | 0.69x |
| 1 KiB | requests per server CPU-second (keep-alive) | 344,190 | 202,185 | 1.70x |
| 1 KiB | server CPU cores used (keep-alive) | 0.96 | 0.98 | 0.99x |
| 1 KiB | oha CPU cores used (keep-alive) | 2.26 | 1.47 | 1.54x |
| 1 KiB | new connections/s (keep-alive off) | 114,320 | 91,131 | 1.25x |
| 1 KiB | connections per server CPU-second (keep-alive off) | 130,659 | 99,146 | 1.32x |
| 1 KiB | p99 ms (keep-alive off) | 0.85 | 1.03 | 0.82x |
| 1 KiB | peak RSS MiB (keep-alive) | 8.3 | 21.2 | 0.39x |
| 1 KiB | average RSS MiB (keep-alive) | 5.0 | 18.6 | 0.27x |
| 1 KiB | peak RSS MiB (keep-alive off) | 8.3 | 21.2 | 0.39x |
| 1 KiB | average RSS MiB (keep-alive off) | 5.1 | 18.6 | 0.27x |
| 100 KiB | requests/s (keep-alive) | 145,720 | 114,849 | 1.27x |
| 100 KiB | p50 ms (keep-alive) | 0.42 | 0.39 | 1.08x |
| 100 KiB | p95 ms (keep-alive) | 0.59 | 0.52 | 1.15x |
| 100 KiB | p99 ms (keep-alive) | 0.69 | 0.67 | 1.03x |
| 100 KiB | requests per server CPU-second (keep-alive) | 148,237 | 116,596 | 1.27x |
| 100 KiB | server CPU cores used (keep-alive) | 0.98 | 0.99 | 1.00x |
| 100 KiB | oha CPU cores used (keep-alive) | 2.52 | 1.98 | 1.27x |
| 100 KiB | new connections/s (keep-alive off) | 83,992 | 78,187 | 1.07x |
| 100 KiB | connections per server CPU-second (keep-alive off) | 90,848 | 90,936 | 1.00x |
| 100 KiB | p99 ms (keep-alive off) | 0.87 | 0.95 | 0.91x |
| 100 KiB | peak RSS MiB (keep-alive) | 8.3 | 21.2 | 0.39x |
| 100 KiB | average RSS MiB (keep-alive) | 5.1 | 18.6 | 0.27x |
| 100 KiB | peak RSS MiB (keep-alive off) | 8.3 | 21.2 | 0.39x |
| 100 KiB | average RSS MiB (keep-alive off) | 5.1 | 18.6 | 0.27x |
| 1 MiB | requests/s (keep-alive) | 26,999 | 25,774 | 1.05x |
| 1 MiB | p50 ms (keep-alive) | 2.36 | 2.47 | 0.95x |
| 1 MiB | p95 ms (keep-alive) | 3.01 | 3.14 | 0.96x |
| 1 MiB | p99 ms (keep-alive) | 3.30 | 3.43 | 0.96x |
| 1 MiB | requests per server CPU-second (keep-alive) | 27,122 | 25,930 | 1.05x |
| 1 MiB | server CPU cores used (keep-alive) | 1.00 | 0.99 | 1.00x |
| 1 MiB | oha CPU cores used (keep-alive) | 4.49 | 4.35 | 1.03x |
| 1 MiB | new connections/s (keep-alive off) | 28,006 | 27,140 | 1.03x |
| 1 MiB | connections per server CPU-second (keep-alive off) | 31,995 | 29,343 | 1.09x |
| 1 MiB | p99 ms (keep-alive off) | 3.25 | 3.12 | 1.04x |
| 1 MiB | peak RSS MiB (keep-alive) | 8.3 | 21.2 | 0.39x |
| 1 MiB | average RSS MiB (keep-alive) | 5.1 | 18.6 | 0.27x |
| 1 MiB | peak RSS MiB (keep-alive off) | 8.3 | 21.2 | 0.39x |
| 1 MiB | average RSS MiB (keep-alive off) | 5.1 | 18.6 | 0.27x |
| 10 MiB | requests/s (keep-alive) | 3,282 | 3,475 | 0.94x |
| 10 MiB | p50 ms (keep-alive) | 19.00 | 19.71 | 0.96x |
| 10 MiB | p95 ms (keep-alive) | 22.33 | 28.29 | 0.79x |
| 10 MiB | p99 ms (keep-alive) | 23.32 | 30.73 | 0.76x |
| 10 MiB | requests per server CPU-second (keep-alive) | 3,289 | 3,479 | 0.95x |
| 10 MiB | server CPU cores used (keep-alive) | 1.00 | 1.00 | 1.00x |
| 10 MiB | oha CPU cores used (keep-alive) | 3.38 | 2.98 | 1.13x |
| 10 MiB | new connections/s (keep-alive off) | 4,508 | 4,471 | 1.01x |
| 10 MiB | connections per server CPU-second (keep-alive off) | 4,808 | 4,775 | 1.01x |
| 10 MiB | p99 ms (keep-alive off) | 21.76 | 18.14 | 1.20x |
| 10 MiB | peak RSS MiB (keep-alive) | 9.5 | 21.2 | 0.45x |
| 10 MiB | average RSS MiB (keep-alive) | 6.3 | 20.7 | 0.30x |
| 10 MiB | peak RSS MiB (keep-alive off) | 9.5 | 21.2 | 0.45x |
| 10 MiB | average RSS MiB (keep-alive off) | 6.0 | 20.7 | 0.29x |
