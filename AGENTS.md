# AGENTS.md

If an AGENTS.md or CLAUDE.md exists higher in the tree, follow it too; on conflict, ask the creator.

## Organization rules

Follow the [pyrlyn organization rules](https://github.com/pyrlyn/.github/blob/main/docs/Home.md),
including the [Zig engineering profile](https://github.com/pyrlyn/.github/blob/main/docs/profiles/zig.md)
and [CUE-generated CI profile](https://github.com/pyrlyn/.github/blob/main/docs/profiles/ci-cue.md).
Keep the repository-specific rules below; ask the creator about conflicts rather than overriding
mandatory organization rules.

## What this repo is

zhttpd is an HTTP/1.0, HTTP/1.1, HTTP/2 and HTTP/3 server written in Zig for macOS (kqueue) and
Linux (epoll). It reads native TOML settings or nginx, Apache, OpenLiteSpeed and Caddy
configuration files through adapters that all build one shared HTTP model. TLS uses OpenSSL 3.5+
(AWS-LC is an optional HTTP/1.x backend), HTTP/2 uses nghttp2, and QUIC and HTTP/3 come from the
in-tree Zig package `modules/quic`. Tool versions and tasks are pinned in `mise.toml`.

| Path | Role |
| --- | --- |
| `src/` | Server, configuration adapters and SDK modules (Zig, some C) |
| `modules/quic/` | zquic: QUIC v1, HTTP/3 and QPACK package |
| `modules/raft/` | Optional Go Raft companion `zhttpd-raft` |
| `modules/wsgi/` | Python WSGI gateway reached over FastCGI |
| `examples/`, `include/` | Example configurations and applications, C and C++ headers |
| `tests/`, `scripts/`, `bench/` | Wire tests and fixtures, dependency and build scripts, benchmarks |
| `docs/` | Documentation vault |

## Documentation

Docs and specs are kept in Obsidian format. The repository root is the vault (`.obsidian/`);
notes live in `docs/` and start from `docs/Home.md`.

- Follow the [organization Markdown and Obsidian rules](https://github.com/pyrlyn/.github/blob/main/docs/markdown-vault.md).
- Link notes with wiki-links (`[[Note]]`, `[[Note#Heading]]`, `[[Note|text]]`) and embed with
  `![[file]]`. Use Markdown links only for URLs and for source files and folders.

## CI workflows

Use the repository's CUE package in `ci/cue` with shared rules from [pyrlyn/ci](https://github.com/pyrlyn/ci).
The generated outputs are `.github/workflows/*.yml`. The local commands are:

```bash
bash ci/cue/gen.sh         # write the workflows
bash ci/cue/gen.sh check   # fail when they differ
bash ci/cue/gen.sh update  # take the newest pyrlyn/ci, then write them
```
