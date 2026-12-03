# Linux bench VM (`zhttpd-bench`)

A dedicated Lima VM. It is the only VM this project may create or start.

Do **not** start, stop, delete, or edit:

- `default`
- `infra-test`
- Colima
- `tc-prod-1` / `tc-prod-2` (other work)

The supported shape is 8 vCPU, 8 GiB RAM, 40 GiB disk, Ubuntu 26.04 (`vmType:
vz`), with **no host mounts** and timezone `Europe/Kyiv`.

Do not run benches while `infra-test` is under load. Together the two VMs can
use every core on the Mac and the numbers will not be comparable.

## Create and start

There is no project mount. Copy the repository onto the guest disk, then build
and run from that copy.

```bash
limactl list
limactl create --name=zhttpd-bench --tty=false bench/lima/zhttpd-bench.yaml
limactl start zhttpd-bench

# Guest-local copy (example). Adjust the destination if one already exists.
limactl shell zhttpd-bench -- mkdir -p /home/listepo.guest/zhttpd
git archive HEAD | limactl shell zhttpd-bench -- tar -x -C /home/listepo.guest/zhttpd
# deps/ tarballs may be gitignored; copy them if setup-vm.sh needs them:
# limactl shell zhttpd-bench -- mkdir -p /home/listepo.guest/zhttpd/deps
# tar -C deps -cf - openssl-3.5.9.tar.gz nginx-1.30.6 pcre2-10.49 zlib-1.3.1 \
#   | limactl shell zhttpd-bench -- tar -x -C /home/listepo.guest/zhttpd/deps

limactl shell zhttpd-bench -- bash /home/listepo.guest/zhttpd/bench/lima/setup-vm.sh
limactl shell zhttpd-bench -- bash /home/listepo.guest/zhttpd/bench/run.sh
```

`setup-vm.sh` locates the repository from its own path (or `ROOT`). It writes
Zig caches and intermediate builds under `$HOME/zhttpd-build` on the guest
disk, and Linux binaries under `tools/linux/` and `zig-out-linux/` inside the
guest copy. It must not overwrite Darwin `tools/nginx`, `tools/oha`, or
`zig-out/` on the Mac.

On Linux, `bench/run.sh` pins the server and the load generator to disjoint
vCPUs with `taskset` (first half of the CPUs for the server, the rest for
oha). Override with `SERVER_CPUS` and `LOAD_CPUS`, or set either to `all` to
leave that side unpinned.

To stop only this VM when the Linux run is finished: `limactl stop zhttpd-bench`.
Leave the instance on disk (do not `limactl delete` unless asked).

## Notes from the first official Linux run (2026-11-10)

- Ubuntu images have `Europe/Kyiv` but not `Europe/Kiev`. If Lima copies a
  macOS timezone of `Europe/Kiev`, first-boot cloud-init can fail the timezone
  module and leave the guest on UTC. The YAML now sets `timezone: Europe/Kyiv`
  and adds a `Europe/Kiev -> Kyiv` symlink as a fallback.
- An earlier instance mounted the host home directory read-only even though
  the comment said there were no host mounts. This template uses `mounts: []`.
  Copy results back with `tar` over `limactl shell` when needed.
- The stock Ubuntu template also installs containerd; the bench does not use it.
- `io_uring` is not used (nginx 1.30.6 has no `aio uring`; zhttpd is epoll-only).
