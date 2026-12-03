| scenario | metric | zhttpd | nginx | zhttpd / nginx |
|---|---|---:|---:|---:|
| 1k-ka-c64 | requests/s (median) | 65,365 | 57,247 | 1.14x |
| 1k-ka-c64 | requests/s spread, max-min (%) | 19.3 | 14.0 |  |
| 1k-ka-c64 | p50 ms | 0.910 | 1.130 | 0.81x |
| 1k-ka-c64 | p95 ms | 1.391 | 1.461 | 0.95x |
| 1k-ka-c64 | p99 ms | 2.595 | 1.850 | 1.40x |
| 1k-ka-c64 | server CPU cores | 1.53 | 1.66 | 0.92x |
| 1k-ka-c64 | requests per server CPU-second | 42,684 | 34,420 | 1.24x |
| 1k-ka-c64 | peak RSS MiB | 13.3 | 45.1 | 0.30x |
| 1k-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 100k-ka-c64 | requests/s (median) | 25,922 | 25,617 | 1.01x |
| 100k-ka-c64 | requests/s spread, max-min (%) | 18.7 | 19.5 |  |
| 100k-ka-c64 | p50 ms | 2.438 | 2.498 | 0.98x |
| 100k-ka-c64 | p95 ms | 3.213 | 3.083 | 1.04x |
| 100k-ka-c64 | p99 ms | 4.524 | 3.872 | 1.17x |
| 100k-ka-c64 | server CPU cores | 1.52 | 1.43 | 1.07x |
| 100k-ka-c64 | requests per server CPU-second | 17,042 | 17,951 | 0.95x |
| 100k-ka-c64 | peak RSS MiB | 13.4 | 45.1 | 0.30x |
| 100k-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1m-ka-c64 | requests/s (median) | 4,646 | 4,588 | 1.01x |
| 1m-ka-c64 | requests/s spread, max-min (%) | 25.0 | 20.3 |  |
| 1m-ka-c64 | p50 ms | 14.052 | 13.946 | 1.01x |
| 1m-ka-c64 | p95 ms | 16.790 | 16.516 | 1.02x |
| 1m-ka-c64 | p99 ms | 22.157 | 19.029 | 1.16x |
| 1m-ka-c64 | server CPU cores | 1.56 | 1.41 | 1.11x |
| 1m-ka-c64 | requests per server CPU-second | 2,979 | 3,264 | 0.91x |
| 1m-ka-c64 | peak RSS MiB | 17.1 | 45.9 | 0.37x |
| 1m-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 10m-ka-c64 | requests/s (median) | 387 | 418 | 0.93x |
| 10m-ka-c64 | requests/s spread, max-min (%) | 20.6 | 10.2 |  |
| 10m-ka-c64 | p50 ms | 128.660 | 130.047 | 0.99x |
| 10m-ka-c64 | p95 ms | 272.552 | 233.047 | 1.17x |
| 10m-ka-c64 | p99 ms | 778.552 | 737.975 | 1.05x |
| 10m-ka-c64 | server CPU cores | 0.90 | 0.96 | 0.94x |
| 10m-ka-c64 | requests per server CPU-second | 429 | 436 | 0.98x |
| 10m-ka-c64 | peak RSS MiB | 17.8 | 46.0 | 0.39x |
| 10m-ka-c64 | non-2xx or errors | 0 | 0 |  |
| dyn-ka-c64 | requests/s (median) | 69,843 | 71,245 | 0.98x |
| dyn-ka-c64 | requests/s spread, max-min (%) | 12.8 | 9.0 |  |
| dyn-ka-c64 | p50 ms | 0.896 | 0.862 | 1.04x |
| dyn-ka-c64 | p95 ms | 1.525 | 1.074 | 1.42x |
| dyn-ka-c64 | p99 ms | 2.251 | 1.255 | 1.79x |
| dyn-ka-c64 | server CPU cores | 1.32 | 1.51 | 0.87x |
| dyn-ka-c64 | requests per server CPU-second | 53,004 | 47,128 | 1.12x |
| dyn-ka-c64 | peak RSS MiB | 17.8 | 46.0 | 0.39x |
| dyn-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1k-noka-c64 | requests/s (median) | 11,642 | 12,961 | 0.90x |
| 1k-noka-c64 | requests/s spread, max-min (%) | 19.1 | 14.7 |  |
| 1k-noka-c64 | p50 ms | 5.294 | 4.814 | 1.10x |
| 1k-noka-c64 | p95 ms | 5.856 | 5.625 | 1.04x |
| 1k-noka-c64 | p99 ms | 10.800 | 10.497 | 1.03x |
| 1k-noka-c64 | server CPU cores | 0.42 | 0.41 | 1.02x |
| 1k-noka-c64 | requests per server CPU-second | 28,031 | 31,960 | 0.88x |
| 1k-noka-c64 | peak RSS MiB | 17.8 | 46.0 | 0.39x |
| 1k-noka-c64 | non-2xx or errors | 0 | 0 |  |
| process | startup to first 200, ms (median) | 13.7 | 21.3 | 0.64x |
| process | idle RSS MiB, all processes | 11.4 | 42.8 | 0.27x |
| process | binary size MiB | 6.36 | 6.68 | 0.95x |
