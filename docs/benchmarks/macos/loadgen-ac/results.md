| scenario | metric | zhttpd | nginx | zhttpd / nginx |
|---|---|---:|---:|---:|
| 1k-ka-c64 | requests/s (median) | 89,832 | 64,495 | 1.39x |
| 1k-ka-c64 | requests/s spread, max-min (%) | 23.6 | 21.6 |  |
| 1k-ka-c64 | p50 ms | 0.728 | 0.992 | 0.73x |
| 1k-ka-c64 | p95 ms | 0.992 | 1.298 | 0.76x |
| 1k-ka-c64 | p99 ms | 1.116 | 1.415 | 0.79x |
| 1k-ka-c64 | server CPU cores | 1.80 | 1.87 | 0.97x |
| 1k-ka-c64 | requests per server CPU-second | 49,871 | 34,564 | 1.44x |
| 1k-ka-c64 | peak RSS MiB | 13.3 | 44.9 | 0.30x |
| 1k-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 100k-ka-c64 | requests/s (median) | 32,598 | 31,120 | 1.05x |
| 100k-ka-c64 | requests/s spread, max-min (%) | 21.4 | 28.9 |  |
| 100k-ka-c64 | p50 ms | 1.881 | 2.097 | 0.90x |
| 100k-ka-c64 | p95 ms | 2.658 | 2.546 | 1.04x |
| 100k-ka-c64 | p99 ms | 3.131 | 2.745 | 1.14x |
| 100k-ka-c64 | server CPU cores | 1.38 | 1.44 | 0.96x |
| 100k-ka-c64 | requests per server CPU-second | 23,598 | 21,662 | 1.09x |
| 100k-ka-c64 | peak RSS MiB | 13.5 | 45.0 | 0.30x |
| 100k-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1m-ka-c64 | requests/s (median) | 6,100 | 5,748 | 1.06x |
| 1m-ka-c64 | requests/s spread, max-min (%) | 31.1 | 31.9 |  |
| 1m-ka-c64 | p50 ms | 10.215 | 10.726 | 0.95x |
| 1m-ka-c64 | p95 ms | 13.037 | 14.378 | 0.91x |
| 1m-ka-c64 | p99 ms | 14.112 | 15.426 | 0.91x |
| 1m-ka-c64 | server CPU cores | 1.47 | 1.59 | 0.93x |
| 1m-ka-c64 | requests per server CPU-second | 4,144 | 3,623 | 1.14x |
| 1m-ka-c64 | peak RSS MiB | 16.2 | 45.6 | 0.36x |
| 1m-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 10m-ka-c64 | requests/s (median) | 525 | 512 | 1.02x |
| 10m-ka-c64 | requests/s spread, max-min (%) | 21.7 | 23.1 |  |
| 10m-ka-c64 | p50 ms | 106.416 | 105.303 | 1.01x |
| 10m-ka-c64 | p95 ms | 175.310 | 173.242 | 1.01x |
| 10m-ka-c64 | p99 ms | 356.235 | 513.624 | 0.69x |
| 10m-ka-c64 | server CPU cores | 1.03 | 0.99 | 1.04x |
| 10m-ka-c64 | requests per server CPU-second | 509 | 518 | 0.98x |
| 10m-ka-c64 | peak RSS MiB | 17.0 | 45.9 | 0.37x |
| 10m-ka-c64 | non-2xx or errors | 0 | 0 |  |
| dyn-ka-c64 | requests/s (median) | 95,432 | 89,375 | 1.07x |
| dyn-ka-c64 | requests/s spread, max-min (%) | 26.4 | 16.9 |  |
| dyn-ka-c64 | p50 ms | 0.691 | 0.704 | 0.98x |
| dyn-ka-c64 | p95 ms | 0.974 | 0.939 | 1.04x |
| dyn-ka-c64 | p99 ms | 1.033 | 1.103 | 0.94x |
| dyn-ka-c64 | server CPU cores | 1.66 | 1.67 | 1.00x |
| dyn-ka-c64 | requests per server CPU-second | 57,356 | 53,524 | 1.07x |
| dyn-ka-c64 | peak RSS MiB | 17.0 | 45.9 | 0.37x |
| dyn-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1k-noka-c64 | requests/s (median) | 15,156 | 14,918 | 1.02x |
| 1k-noka-c64 | requests/s spread, max-min (%) | 10.5 | 7.8 |  |
| 1k-noka-c64 | p50 ms | 4.066 | 4.105 | 0.99x |
| 1k-noka-c64 | p95 ms | 4.555 | 4.677 | 0.97x |
| 1k-noka-c64 | p99 ms | 4.977 | 5.460 | 0.91x |
| 1k-noka-c64 | server CPU cores | 0.63 | 0.62 | 1.01x |
| 1k-noka-c64 | requests per server CPU-second | 24,182 | 23,989 | 1.01x |
| 1k-noka-c64 | peak RSS MiB | 17.2 | 45.9 | 0.37x |
| 1k-noka-c64 | non-2xx or errors | 3 | 1 |  |
| process | startup to first 200, ms (median) | 7.5 | 8.7 | 0.86x |
| process | idle RSS MiB, all processes | 11.3 | 42.6 | 0.27x |
| process | binary size MiB | 6.36 | 6.68 | 0.95x |
