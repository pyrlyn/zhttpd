# oha 1.17.0 results (AC power)

Cross-check of the native macOS zhttpd vs nginx run, using oha instead of the
Go load generator. Same machine, same `nginx.conf`, 4 workers, logs off, 64
connections, 3 s warm-up + 10 s window (keep-alive), 5 ABBA repetitions.

The published numbers and the comparison are in
[../oha-cross-check.md](../oha-cross-check.md). Charts in this directory are
SVG only and were drawn from this oha data; they are not the headline charts.

    python3 bench/macos/run_macos.py run --client oha
