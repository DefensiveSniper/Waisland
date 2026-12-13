# wai-exec-server

`wai-exec-server` is the process and filesystem execution layer used by the
kernel. It owns the local process backend, the local filesystem backend, and
the sandbox helper that filesystem operations are routed through.

Waisland executes on the user's own machine only, so there is one environment:
`local`. `EnvironmentManager` hands out that environment (or none, which
withholds the shell and filesystem tools from the model).

It provides:

- `EnvironmentManager` / `Environment`: the execution + filesystem + HTTP
  capabilities selected for a session
- `ExecBackend` / `ExecutorFileSystem`: the process and filesystem traits
- `HttpClient` + `ReqwestHttpClient`: environment-owned HTTP requests, used by
  the streamable-HTTP MCP transport
- the sandbox helper entrypoint dispatched from the top-level binary's arg0
  handling

## Filesystem sandbox helper

Filesystem operations take an optional `sandbox` policy. When that policy is
`ReadOnly` or `WorkspaceWrite`, the operation runs in a hidden helper process
launched from the top-level executable and prepared through the shared sandbox
transform path. The helper reads one JSON request on stdin and writes one JSON
response on stdout.

Filesystem operations available through `ExecutorFileSystem`:

- read file / write file
- create directory / read directory
- get metadata
- remove
- copy
- canonicalize / join / parent

## Process backend

`LocalProcess` spawns and supervises processes through `wai-utils-pty`, in
either PTY or piped mode.

Behavior notes:

- Reusing a live process id is rejected.
- PTY-backed processes accept later writes; piped processes reject writes
  unless they started with `pipeStdin`.
- Output is retained per process with sequence numbers so callers can poll from
  a cursor; exit and close are observable through the same event log.
- Exited processes are evicted after a retention window.

## Errors

`ExecServerError` covers spawn failures, transport close, JSON
serialization, HTTP request failures, protocol violations, and structured
server-side rejections. JSON-RPC error helpers map these onto the standard
codes:

- `-32600`: invalid request
- `-32602`: invalid params
- `-32603`: internal error
