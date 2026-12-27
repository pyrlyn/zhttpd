# AGENTS.md

If an AGENTS.md or CLAUDE.md exists higher in the tree, follow it too; on conflict, ask the creator.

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

- Every note starts with YAML frontmatter: `title` and `tags` (the repository name plus the note
  type: `moc`, `overview`, `architecture`, `module`, `guide`, `reference`, `spec`, `research` or
  `adr`).
- Link notes with wiki-links (`[[Note]]`, `[[Note#Heading]]`, `[[Note|text]]`) and embed with
  `![[file]]`. Use Markdown links only for URLs and for source files and folders.
- Every new note is linked from `docs/Home.md` or from a note it links to. No orphan notes and no
  broken wiki-links.
- `README.md`, `AGENTS.md`, `CONTRIBUTING.md`, the changelog and the plan files stay plain GitHub
  Markdown.
- A change that alters behavior a note describes updates that note in the same pull request.

## CI workflows

`.github/workflows/*.yml` are generated from the CUE package in `ci/cue`, which takes the shared
rules from [pyrlyn/ci](https://github.com/pyrlyn/ci). Edit the CUE, never the YAML:

```bash
bash ci/cue/gen.sh         # write the workflows
bash ci/cue/gen.sh check   # fail when they differ
bash ci/cue/gen.sh update  # take the newest pyrlyn/ci, then write them
```
