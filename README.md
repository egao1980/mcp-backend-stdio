# mcp-backend-stdio

stdio (newline JSON-RPC) backend for [`mcp-protocol`](https://github.com/egao1980/mcp-protocol). Wraps [`rpc-backend-stdio`](https://github.com/egao1980/rpc-backend-stdio). Dual-era: modern `2026-07-28` (`server/discover`) and legacy `2025-11-25` (`initialize`).

```lisp
(asdf:load-system "mcp-backend-stdio")
(mcp-backend-stdio:use-stdio-mcp-backend)

;; client (optional :probe t runs mcp-initialize / discover-then-legacy)
(mcp-protocol:mcp-connect :command '("my-mcp-server") :probe t)

;; server on *standard-input* / *standard-output*
(mcp-protocol:mcp-serve (make-instance 'mcp-protocol:mcp-server))
```

While serving, server notifications (`mcp-log`, `send-progress`, `notify-resources-updated`, …) are written on the same stream. They may come from any thread: each line is written under the transport's lock (`rpc-backend-stdio` ≥ 0.1.2).

## Client: server messages, streams, the child (0.3.0)

The client's transport routes what the server sends to mcp-protocol 0.4.0's
handlers: notifications to `mcp-client-handle-notification` (list_changed bumps
`mcp-client-tools-generation` and calls `:on-tools-changed`, `notifications/message`
goes to `:log-handler`, progress to `:progress-handler`, every one to
`:notification-hook`), requests to `mcp-client-handle-request` (ping, `roots/list`
from `:roots`, sampling and elicitation through their handlers; -32601 otherwise),
and writes the answers back. Requests run `:dispatch :concurrent` by default, so a
sampling handler may take its time while the reader keeps routing.

```lisp
;; a child launched on first use
(mcp-protocol:mcp-connect :command '("my-server" "--stdio")
                          :env '(("TOKEN" . "x")) :directory #p"/srv/project/"
                          :error-output #p"/tmp/my-server.log"
                          :log-handler (lambda (m) (format t "[~a] ~a~%"
                                                           (mcp-protocol:mcp-log-message-level m)
                                                           (mcp-protocol:mcp-log-message-data m)))
                          :on-tools-changed (lambda (client) (declare (ignore client)) …)
                          :probe t)

;; a supervised child (supervisor-protocol 0.5.0 channel unit)
(multiple-value-bind (in out) (supervisor-protocol:unit-channel-streams unit)
  (mcp-protocol:mcp-connect :input in :output out :probe t))

(mcp-backend-stdio:close-stdio-mcp-client client)   ; EOF to the server; a :command child is reaped
```

## Server: requests at once (0.4.0)

`mcp-serve` runs each request on a thread of its own (`:dispatch :concurrent`, rpc-backend-stdio 0.6.1), so a slow `tools/call` does not hold `tools/list` or another call. Notifications run in order on one thread while requests run: `notifications/cancelled` reaches `mcp-cancel` during the call. `initialize` is a barrier: what the client pipelines after it waits for its answer. A tool that exhausts the stack is answered -32603 and serving goes on.

```lisp
(mcp-protocol:mcp-serve server)                       ; :concurrent, initialize as barrier
(mcp-protocol:mcp-serve server :dispatch :reader)     ; the 0.3 loop, one line at a time
(let ((*project* p))                                  ; specials the tools read on their threads
  (mcp-protocol:mcp-serve server :bindings '(*project*)))
```

Handler threads see the standard streams and the specials named in `:bindings`, with their values on the serving thread.

## Sessions (0.5.0)

Each `mcp-serve` is one mcp-protocol 0.8.0 session: `mcp-protocol:*mcp-session*` is bound on the serving thread and on every handler thread, so subscriptions, log level and protocol version belong to that connection. When the stream ends, `end-mcp-session` drops them. Needs mcp-protocol 0.8.0.

## Cancelled requests (0.6.0)

Each request's id is bound to `mcp-protocol:*mcp-request-id*`, so `notifications/cancelled` cancels the token of the running tool (`mcp-protocol:mcp-request-cancelled-p`, `check-mcp-cancelled`, `*mcp-cancel-token*`; mcp-protocol 0.12.0). It needs `:dispatch :concurrent`, the default: with `:reader` the cancel is read after the call has ended.

## Log level and trace context (0.7.0)

`mcp-connect` takes the client's `:log-level` and `:trace-context` (mcp-protocol 0.13.0).

## Asking an older client (0.7.0)

In a session before 2026-07-28, `mcp-protocol:request-elicitation`, `request-sampling` and `request-roots` in a tool send the client a JSON-RPC request and wait for its answer (mcp-protocol 0.13.0, `*mcp-requester*`). `(mcp-protocol:mcp-client-can-p "elicitation")` is true when the client declared the capability. It needs `:dispatch :concurrent`, the default: with `:reader` the answer could not be read, and `mcp-client-can-p` is NIL. The wait ends with the answer or the connection; a cancelled call waits on.

## License

MIT
