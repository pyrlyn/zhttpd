| scenario | metric | zhttpd | nginx | zhttpd / nginx |
|---|---|---:|---:|---:|
| 1k-ka-c64 | requests/s (median) | 102,158 | 75,356 | 1.36x |
| 1k-ka-c64 | requests/s spread, max-min (%) | 6.8 | 5.9 |  |
| 1k-ka-c64 | p50 ms | 0.668 | 0.868 | 0.77x |
| 1k-ka-c64 | p95 ms | 0.955 | 1.292 | 0.74x |
| 1k-ka-c64 | p99 ms | 1.002 | 1.351 | 0.74x |
| 1k-ka-c64 | server CPU cores | 1.82 | 1.91 | 0.95x |
| 1k-ka-c64 | requests per server CPU-second | 56,196 | 39,446 | 1.42x |
| 1k-ka-c64 | peak RSS MiB | 13.2 | 44.9 | 0.29x |
| 1k-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 100k-ka-c64 | requests/s (median) | 38,226 | 36,498 | 1.05x |
| 100k-ka-c64 | requests/s spread, max-min (%) | 18.8 | 16.8 |  |
| 100k-ka-c64 | p50 ms | 1.626 | 1.666 | 0.98x |
| 100k-ka-c64 | p95 ms | 1.996 | 2.224 | 0.90x |
| 100k-ka-c64 | p99 ms | 2.667 | 2.619 | 1.02x |
| 100k-ka-c64 | server CPU cores | 1.42 | 1.40 | 1.01x |
| 100k-ka-c64 | requests per server CPU-second | 26,884 | 26,044 | 1.03x |
| 100k-ka-c64 | peak RSS MiB | 13.3 | 44.9 | 0.30x |
| 100k-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1m-ka-c64 | requests/s (median) | 7,261 | 6,015 | 1.21x |
| 1m-ka-c64 | requests/s spread, max-min (%) | 23.6 | 9.0 |  |
| 1m-ka-c64 | p50 ms | 8.487 | 10.426 | 0.81x |
| 1m-ka-c64 | p95 ms | 11.206 | 12.520 | 0.90x |
| 1m-ka-c64 | p99 ms | 13.376 | 15.490 | 0.86x |
| 1m-ka-c64 | server CPU cores | 1.26 | 1.26 | 1.00x |
| 1m-ka-c64 | requests per server CPU-second | 5,771 | 4,792 | 1.20x |
| 1m-ka-c64 | peak RSS MiB | 16.1 | 45.5 | 0.35x |
| 1m-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 10m-ka-c64 | requests/s (median) | 518 | 542 | 0.96x |
| 10m-ka-c64 | requests/s spread, max-min (%) | 15.5 | 20.9 |  |
| 10m-ka-c64 | p50 ms | 97.884 | 90.898 | 1.08x |
| 10m-ka-c64 | p95 ms | 221.219 | 212.946 | 1.04x |
| 10m-ka-c64 | p99 ms | 621.880 | 600.195 | 1.04x |
| 10m-ka-c64 | server CPU cores | 0.75 | 0.83 | 0.90x |
| 10m-ka-c64 | requests per server CPU-second | 690 | 649 | 1.06x |
| 10m-ka-c64 | peak RSS MiB | 16.6 | 45.6 | 0.36x |
| 10m-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1k-noka-c64 | requests/s (median) | 15,211 | 15,103 | 1.01x |
| 1k-noka-c64 | requests/s spread, max-min (%) | 2.3 | 1.2 |  |
| 1k-noka-c64 | p50 ms | 4.048 | 4.081 | 0.99x |
| 1k-noka-c64 | p95 ms | 4.487 | 4.520 | 0.99x |
| 1k-noka-c64 | p99 ms | 4.893 | 4.992 | 0.98x |
| 1k-noka-c64 | server CPU cores | 0.61 | 0.62 | 0.99x |
| 1k-noka-c64 | requests per server CPU-second | 24,817 | 24,396 | 1.02x |
| 1k-noka-c64 | peak RSS MiB | 16.6 | 45.7 | 0.36x |
| 1k-noka-c64 | non-2xx or errors | 15 | 8 |  |
| 100k-noka-c64 | requests/s (median) | 11,267 | 11,277 | 1.00x |
| 100k-noka-c64 | requests/s spread, max-min (%) | 2.4 | 1.1 |  |
| 100k-noka-c64 | p50 ms | 5.495 | 5.495 | 1.00x |
| 100k-noka-c64 | p95 ms | 6.246 | 6.202 | 1.01x |
| 100k-noka-c64 | p99 ms | 7.854 | 7.848 | 1.00x |
| 100k-noka-c64 | server CPU cores | 0.62 | 0.62 | 1.00x |
| 100k-noka-c64 | requests per server CPU-second | 18,049 | 18,153 | 0.99x |
| 100k-noka-c64 | peak RSS MiB | 16.6 | 45.7 | 0.36x |
| 100k-noka-c64 | non-2xx or errors | 0 | 3 |  |
| 1m-noka-c64 | requests/s (median) | 3,817 | 3,839 | 0.99x |
| 1m-noka-c64 | requests/s spread, max-min (%) | 0.8 | 1.0 |  |
| 1m-noka-c64 | p50 ms | 16.029 | 15.923 | 1.01x |
| 1m-noka-c64 | p95 ms | 20.353 | 20.251 | 1.01x |
| 1m-noka-c64 | p99 ms | 21.956 | 21.840 | 1.01x |
| 1m-noka-c64 | server CPU cores | 0.67 | 0.64 | 1.05x |
| 1m-noka-c64 | requests per server CPU-second | 5,703 | 6,002 | 0.95x |
| 1m-noka-c64 | peak RSS MiB | 16.9 | 45.8 | 0.37x |
| 1m-noka-c64 | non-2xx or errors | 0 | 0 |  |
| 10m-noka-c64 | requests/s (median) | 602 | 602 | 1.00x |
| 10m-noka-c64 | requests/s spread, max-min (%) | 1.8 | 1.2 |  |
| 10m-noka-c64 | p50 ms | 103.800 | 104.023 | 1.00x |
| 10m-noka-c64 | p95 ms | 115.095 | 115.568 | 1.00x |
| 10m-noka-c64 | p99 ms | 122.094 | 121.411 | 1.01x |
| 10m-noka-c64 | server CPU cores | 0.66 | 0.65 | 1.02x |
| 10m-noka-c64 | requests per server CPU-second | 914 | 929 | 0.98x |
| 10m-noka-c64 | peak RSS MiB | 17.6 | 46.2 | 0.38x |
| 10m-noka-c64 | non-2xx or errors | 0 | 0 |  |
| dyn-ka-c64 | requests/s (median) | 102,165 | 102,320 | 1.00x |
| dyn-ka-c64 | requests/s spread, max-min (%) | 1.4 | 6.6 |  |
| dyn-ka-c64 | p50 ms | 0.612 | 0.611 | 1.00x |
| dyn-ka-c64 | p95 ms | 0.885 | 0.804 | 1.10x |
| dyn-ka-c64 | p99 ms | 0.938 | 0.914 | 1.03x |
| dyn-ka-c64 | server CPU cores | 1.73 | 1.82 | 0.95x |
| dyn-ka-c64 | requests per server CPU-second | 58,949 | 56,118 | 1.05x |
| dyn-ka-c64 | peak RSS MiB | 17.2 | 46.2 | 0.37x |
| dyn-ka-c64 | non-2xx or errors | 0 | 0 |  |
| 1k-ka-c1 | requests/s (median) | 21,948 | 20,733 | 1.06x |
| 1k-ka-c1 | requests/s spread, max-min (%) | 0.4 | 1.5 |  |
| 1k-ka-c1 | p50 ms | 0.045 | 0.048 | 0.95x |
| 1k-ka-c1 | p95 ms | 0.052 | 0.055 | 0.96x |
| 1k-ka-c1 | p99 ms | 0.059 | 0.062 | 0.95x |
| 1k-ka-c1 | server CPU cores | 0.40 | 0.39 | 1.01x |
| 1k-ka-c1 | requests per server CPU-second | 55,077 | 52,523 | 1.05x |
| 1k-ka-c1 | peak RSS MiB | 17.2 | 46.2 | 0.37x |
| 1k-ka-c1 | non-2xx or errors | 0 | 0 |  |
| 1k-ka-c16 | requests/s (median) | 93,334 | 76,392 | 1.22x |
| 1k-ka-c16 | requests/s spread, max-min (%) | 4.8 | 17.6 |  |
| 1k-ka-c16 | p50 ms | 0.165 | 0.205 | 0.81x |
| 1k-ka-c16 | p95 ms | 0.235 | 0.281 | 0.84x |
| 1k-ka-c16 | p99 ms | 0.267 | 0.318 | 0.84x |
| 1k-ka-c16 | server CPU cores | 1.92 | 1.96 | 0.98x |
| 1k-ka-c16 | requests per server CPU-second | 48,608 | 39,031 | 1.25x |
| 1k-ka-c16 | peak RSS MiB | 17.2 | 46.2 | 0.37x |
| 1k-ka-c16 | non-2xx or errors | 0 | 0 |  |
| 1k-ka-c256 | requests/s (median) | 100,888 | 75,966 | 1.33x |
| 1k-ka-c256 | requests/s spread, max-min (%) | 3.0 | 5.6 |  |
| 1k-ka-c256 | p50 ms | 3.194 | 3.614 | 0.88x |
| 1k-ka-c256 | p95 ms | 4.435 | 5.176 | 0.86x |
| 1k-ka-c256 | p99 ms | 4.566 | 5.362 | 0.85x |
| 1k-ka-c256 | server CPU cores | 1.83 | 1.91 | 0.96x |
| 1k-ka-c256 | requests per server CPU-second | 55,233 | 39,768 | 1.39x |
| 1k-ka-c256 | peak RSS MiB | 17.3 | 46.3 | 0.37x |
| 1k-ka-c256 | non-2xx or errors | 0 | 0 |  |
| process | startup to first 200, ms (median) | 5.9 | 7.3 | 0.80x |
| process | idle RSS MiB, all processes | 11.3 | 42.6 | 0.27x |
| process | binary size MiB | 6.36 | 6.68 | 0.95x |
