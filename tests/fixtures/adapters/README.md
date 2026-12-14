Small configurations for the adapter unit tests in src/caddy.zig and
src/litespeed.zig: one accepted file per adapter, and one with a directive the
adapter does not support, which must fail with an explicit diagnostic.
