# The Mesh API — two statements

**Status: the contract for v1.20.0. This document is normative: the
four SDKs implement it, and a cross-SDK test proves they agree.**

## The promise

An agent joins a mesh, and talks to another agent, in **two
statements** — in any of the four languages, from inside any
framework.

```python
# Python
m = await netmesh.mesh(name="researcher", capabilities=["summarise"], handler=h)
reply = await m.call(peer_id, "summarise", {"text": "..."})
```

```ts
// TypeScript
const m = await netmesh.mesh({ name: "researcher", capabilities: ["summarise"], handler: h });
const reply = await m.call(peerId, "summarise", { text: "..." });
```

```go
// Go
m, err := netmesh.New(ctx, netmesh.Options{Name: "researcher", Capabilities: []string{"summarise"}, Handler: h})
reply, err := m.Call(ctx, peerID, "summarise", map[string]any{"text": "..."})
```

```rust
// Rust
let m = Mesh::new(MeshOptions::new("researcher"))?;
let reply = m.call(&peer_id, "summarise", payload)?;
```

Everything else — the keypair, the signed card, the TCP listener, the
DNS-SD advertisement, the peer table, the encrypted session, the
request/reply correlation, the signing — is inside.

The handler `h` is one function. It receives the request and returns
the result:

```python
async def h(request):
    return {"summary": "the corpus index is 3333-4444-5555"}
```

### A note on the Kotlin SDK

The Kotlin SDK is the fifth implementation of this API, and it is
**client-first**: it dials a peer it was given and calls a skill. It
does not listen persistently — the operating system does not let a
phone do that. The table below still lists the full API; the Kotlin
row marks the parts it has.

Since v1.28 it has the **connection pool**, and since v1.29 the
**DNS-SD responder**, so it is the fifth SDK with the whole of this
contract. The responder is **opt-in** — `ServerOptions.advertise` is
`false` — because iOS needs the multicast entitlement and Android's
Doze drops the lock. The reasoning, and what is missing, are in
[KOTLIN.md](KOTLIN.md).

## What the mesh is

A mesh participant is six things that today have to be wired
together by hand:

1. **An identity** — a keypair and the signed card that goes with it.
2. **A listener** — the half that waits for somebody to call.
3. **An advertisement** — the DNS-SD responder that says "I am here".
4. **A peer table** — the map from a peer id to an address.
5. **A session** — the encrypted channel to each peer.
6. **A dispatcher** — the loop that turns an incoming request into a
   call of the user's handler and the reply back.

The mesh owns all six.

## The API

### Construction

| Language | Signature |
|---|---|
| Go | `netmesh.New(ctx context.Context, opts Options) (*Mesh, error)` |
| TypeScript | `netmesh.mesh(options: MeshOptions): Promise<Mesh>` |
| Python | `await netmesh.mesh(**options) -> Mesh` |
| Rust | `Mesh::new(options: MeshOptions) -> Result<Mesh, String>` |
| Kotlin | `Mesh(keyPair: KeyPair, card: AgentCard, options: MeshOptions = MeshOptions())` — **client-first**: it dials, it does not serve |

The options, and what they mean in every language:

| Option | Meaning | Default |
|---|---|---|
| `name` | the display name on the card | `"netmesh-agent"` |
| `capabilities` | the skill ids the agent offers | `[]` |
| `protocols` | the app protocols it speaks | `["netmesh/1.0"]` |
| `handler` | the request handler (see below) | none |
| `key` / `keyPath` | the keypair to use | a fresh one, generated |
| `port` | the TCP port to listen on | `0` (the OS picks one) |
| `host` | the address to listen on | `"0.0.0.0"` |
| `advertise` | run the DNS-SD responder | `true` — **false** in the Kotlin, where it is opt-in |
| `expectedPeer` | refuse any peer but this one | none |
| `authorize` | the policy that decides whether a peer may call a skill (see below) | none |

A mesh with no handler still serves; a request that arrives with no
handler is answered with an error, never with silence.

**The capabilities and the protocols go on the card and in the
announcement.** The card is what the peer verifies in the handshake,
so it is where "what this agent can do" has to live; the announcement
is what a peer reads before it connects. All four SDKs put both in
both, and they sort the lists, so two agents that offer the same
capabilities in a different order produce the same canonical bytes.

### Serving

| Language | Signature |
|---|---|
| Go | `m.Serve(ctx) error` — blocks until the context is done |
| TypeScript | `await m.serve()` — returns when the listener is up |
| Python | `await m.serve()` — returns when the listener is up |
| Rust | `m.serve() -> Result<(), String>` — spawns the threads |
| Kotlin | `Server(keyPair, card, options, handler).start() -> Int` — the Kotlin's server is a separate object from the mesh, because the mesh is client-first |

In Python and TypeScript the mesh is already serving when
`netmesh.mesh(...)` returns, so `serve()` is only needed when the
caller wants to control the moment. In Go and Rust, `New` does not
start anything; `Serve` does. (The Rust `serve` takes no arguments: the
options are already in the `MeshOptions` it was built with.)

### Calling

| Language | Signature |
|---|---|
| Go | `m.Call(ctx context.Context, peer string, skill string, params map[string]any) (map[string]any, error)` |
| TypeScript | `await m.call(peer: string, skill: string, params: Record<string, unknown>): Promise<Record<string, unknown>>` |
| Python | `await m.call(peer: str, skill: str, params: dict) -> dict` |
| Rust | `m.call(peer: &str, skill: &str, params: Value) -> Result<Value, String>` |
| Kotlin | `m.call(peerId: String, skill: String, params: Json.Obj = Json.Obj()): Json.Obj` — after `m.dial(address, peerId)` |

`call` does all of this, in order:

1. Looks the peer up in the peer table. If it is not there yet, waits
   for it, up to the deadline (10 seconds by default; `m.deadline`
   changes it).
2. Opens a TCP connection to the address and runs the NetMesh
   handshake — HELLO/WELCOME/CHALLENGE/RESPONSE/READY, X25519, HKDF,
   and from then on XChaCha20-Poly1305. The peer's signed card is
   verified during the handshake, and the peer may be pinned with
   `expectedPeer`.
3. Sends a `SKILL_REQUEST` envelope with a fresh `requestId`.
4. Waits for the `SKILL_RESPONSE` with the same `requestId`, ignoring
   anything else that arrives on that session.
5. Returns the `result` map. If the response carries an `error`, the
   call fails with that error.

`call` opens a session per call and closes it afterwards. There is no
session pool in v1.20.0.

### The peer table

| Language | Signature |
|---|---|
| Go | `m.AddPeer(peerID, address string)`, `m.PeerAddress(peerID string) (string, bool)`, `m.Peers() []string` |
| TypeScript | `m.addPeer(peerId, address): void`, `m.peerAddress(peerId): string \| undefined`, `m.peers(): string[]` |
| Python | `m.add_peer(peer_id, address)`, `m.peer_address(peer_id) -> str \| None`, `m.peers() -> list[str]` |
| Rust | `m.add_peer(&peer_id, &address)`, `m.peer_address(&peer_id) -> Option<String>`, `m.peers() -> Vec<String>` |
| Kotlin | `m.dial(address: String, peerId: String)`, `m.peers(): List<PeerInfo>`, `m.peer(peerId: String): PeerInfo?` |

The table is filled two ways:

- **By the advertisement.** The DNS-SD responder's socket is on the
  mDNS group, so it *hears* the other hosts' announcements as well as
  sending its own. When a responder sees an announcement for a service
  that is not its own, it reads the peer id out of the TXT records
  and the address out of the SRV and A records, and files
  `peer id → host:port`.

  This is a **hint**, exactly like the mDNS TXT record it comes from:
  it says that somebody at that address claims to be that peer. The
  *fact* is the signed card, which arrives with the handshake.

- **By hand.** `addPeer(peerID, address)` puts an entry in directly.

A peer id in the table is not a promise that the peer is who it says
it is. `call` verifies the card during the handshake, and refuses a
peer that does not match `expectedPeer`.

If the dial fails, the entry is dropped from the table — it was stale
— and `call` fails with the dial error. It does not retry against a
different address: the table has one entry per peer.

### The announcement hook

The peer table is filled from the announcements the responder's socket
hears. The responder needs one new thing: a way to say "I saw a peer".

| Language | The hook |
|---|---|
| Go | `ResponderOptions.OnPeer func(peerID, address string)` |
| TypeScript | `ResponderOptions.onPeer?: (peerId: string, address: string) => void` |
| Python | `Responder(on_peer=...)` — a callable taking `(peer_id, address)` |
| Rust | `ResponderOptions::on_peer(...)` — a closure taking `(&str, &str)` |
| Kotlin | `MdnsResponderOptions.onPeer` — a function taking `(peerId: String, address: String)` |

The responder calls it when it sees a DNS-SD response for a service
that is **not** its own:

- the **TXT** records give the peer id (`peerId=<hex>`);
- the **SRV** record gives the port and the host name;
- the **A** record gives the address of that host name.

The address handed to the hook is `host:port` — the address a peer can
actually dial.

An announcement of the responder's *own* service is ignored, or the
host would file itself as its own peer.

The hook is optional. A responder without one behaves exactly as it
did in v1.19.

### The handler

The handler is called once per incoming `SKILL_REQUEST`.

| Language | Handler type |
|---|---|
| Go | `func(ctx context.Context, req Request) (map[string]any, error)` |
| TypeScript | `(request: Request) => Promise<Record<string, unknown>> \| Record<string, unknown>` |
| Python | `async def handler(request: Request) -> dict` (a sync function is fine too) |
| Rust | `fn(request: Request) -> Result<Value, String>` |

The `Request` carries:

| Field | Meaning |
|---|---|
| `peer` | the peer id of the caller |
| `skill` | the skill id that was asked for |
| `params` | the parameters |
| `requestId` | the id to echo in the reply |
| `sessionId` | the session the request arrived on |
| `deadline` | when the caller stops waiting |

Returning a map sends it back as the `result` of a `SKILL_RESPONSE`.
Raising (or returning an error) sends a `SKILL_RESPONSE` with the
`error` field set, and the caller's `call` fails with it.

The handler runs on its own task (a goroutine, a task, a thread). A
handler that blocks does not block the mesh.

## The wire contract

The request and the reply are the message types NetMesh already has.
No new envelope type, no new field, no wire change.

**Request** — `SKILL_REQUEST`:

```json
{
  "skillId": "summarise",
  "params": {"text": "..."},
  "requestId": "6f1c...-...",
  "deadline": "2026-11-08T10:00:00Z"
}
```

**Reply** — `SKILL_RESPONSE`:

```json
{
  "requestId": "6f1c...-...",
  "result": {"summary": "..."},
  "error": "",
  "completedAt": "2026-11-08T10:00:01Z"
}
```

The envelope carries `to` (the peer), `from` (us), `sessionId` (the
session), `type`, `id`, `ts` and the payload. The session encrypts the
payload and signs the envelope — the caller never sees that.

The Go SDK already had this exchange (`pkg/agent`, `OnSkillRequest` /
`OnSkillResponse`); v1.20.0 gives the other three SDKs the same one,
and gives all four the same two-statement way to reach it.

## The framework adapters

An agent usually lives inside an application with a web framework.
The mesh must not drag a framework into the SDK, so each SDK ships a
**zero-dependency** adapter that speaks the framework's shape:

| Language | Adapter | Framework |
|---|---|---|
| Python | `m.asgi(handler)` → an ASGI app | FastAPI, Starlette, Litestar, any ASGI server |
| TypeScript | `m.express(handler)` → `(req, res) => void` | Express, Connect, anything with that shape |
| Go | `m.HTTPHandler()` → an `http.Handler` | net/http, and every framework built on it |
| Rust | `m.handle(request)` → `Result<Value, String>` | axum, actix, rocket: three lines of glue |

The adapters take the **same** handler the mesh takes, so an agent
that serves the mesh can also serve HTTP with the same code.

The request the adapter builds:

```json
{"skill": "summarise", "params": {"text": "..."}}
```

The response it returns:

```json
{"result": {"summary": "..."}}
```

or

```json
{"error": "the model refused"}
```

The HTTP status is 200 for a result and 422 for an error — the error
is a *handled* outcome, not a broken request.

## The rules

These are the rules every SDK must follow. A test in each SDK proves
them.

1. **The peer table is a hint; the card is the fact.** The table says
   where to dial. The card, verified in the handshake, says who is on
   the other end.
2. **A request is answered exactly once.** Either a result or an
   error, never both, never neither.
3. **The reply carries the request's id.** A reply whose `requestId`
   does not match is ignored.
4. **The payload is encrypted.** A request that arrives in the clear
   on an encrypted session is an error, not a fallback.
5. **The envelope is signed.** The signature covers the ciphertext.
6. **A pinned peer is refused.** With `expectedPeer` set, a peer that
   is not the expected one is refused during the handshake.
7. **The mesh does not swallow errors.** `call` fails; it does not
   return an empty result.
8. **A mesh answers the skills it advertises.** A request for a skill
   that is not in the mesh's capabilities is refused with an error —
   never silently, never answered. The capabilities are the skill ids
   the agent offers, and they go on the card and in the announcement,
   so a mesh that answered an unoffered skill would be contradicting
   its own signed card.
9. **The card is the ceiling; the policy is the floor.** The
   `authorize` hook can refuse any call. It cannot widen what the
   card allows: an unoffered skill is refused before the policy is
   consulted.
10. **A stale envelope is refused, and so is a replay.** A received
    envelope whose timestamp is more than five minutes old — or more
    than five minutes in the future — is refused, and so is one whose
    id the mesh has already seen. SPEC §11.2 has said this since
    v1.0; v1.30.0 is the release that enforces it in all five SDKs,
    and v1.31.0 moved the cache from the session to the mesh: the pool
    holds several connections to the same peer, so a per-session cache
    would let a captured envelope through once per connection.
11. **The signature is verified before the decrypt.** The session signs
    *after* it encrypts, so the signature covers the ciphertext — a
    check made after the decrypt would be checking it against the
    wrong bytes. SPEC §11.1; v1.31.0 is the release that put the
    check in every SDK's receive path.
12. **A gated envelope type is for peers that hold a capability.** The
    capabilities come from the peer's signed card, so they are the
    peer's own claim. The gate is off by default, and a gate that is
    off refuses nobody. SPEC §11.5.
13. **An envelope addressed to somebody else is not this mesh's to
    answer.** It is refused before the handler sees it.

## v1.24 — who may call what

The mesh answers a request or refuses it, and there are two separate
questions in that. This release separates them, because they have
different answers and different owners.

**The card is the ceiling.** The `capabilities` option is the skill
ids the agent offers. They go on the signed card and into the DNS-SD
announcement. A peer that read the announcement knows what the agent
can do — so a mesh that answered a skill it did not advertise would
be contradicting its own signed card, and a peer would have no way to
know it could not.

So the mesh refuses a skill it did not advertise:

```
mesh: this mesh does not offer the skill "translate"; it offers [summarise]
```

The refusal is an **answer**: it comes back as a `SKILL_RESPONSE`
with an `error` in it, the caller's `call` fails, and the connection
stays good. A refused request is not a broken request.

**An empty capability list promises nothing, so nothing is refused.**
A mesh with no capabilities has made no claim to check against, so it
answers whatever its handler answers. This is the default, so the
default behaviour is unchanged for a mesh that does not advertise.

**The policy is the floor.** "Who may call what" is a deployment
decision: the card says who the peer is, not what it may do. So the
policy is a hook and not a default.

| Language | The option |
|---|---|
| Go | `Authorize func(peerID, skill string) error` |
| TypeScript | `authorize?: (peerId: string, skill: string) => void \| Promise<void>` |
| Python | `authorize: Callable[[str, str], Any]` — raise to refuse |
| Rust | `with_authorizer(Authorizer)` where `Authorizer = Arc<dyn Fn(&str, &str) -> Result<(), String> + Send + Sync>` |

Each SDK keeps its own idiom: Go returns an error, TypeScript throws,
Python raises, Rust returns a `Result`. The semantics are the same.

The hook is called with the **calling peer's id** and the **skill**
that was asked for. It can refuse any call, with a reason the peer
is told:

```
mesh: 6b44c9ed… is not allowed to call "summarise": not on the guest list
```

There is **no policy by default**. A mesh with no authorizer answers
any advertised skill to any peer with a valid signed card. If you
need one, the hook is where it goes.

### The order

The capability check comes first, and the policy is only consulted
for a skill the mesh actually offers. Two reasons: the card is a hard
ceiling, so a policy can never widen it; and a policy lookup — a
network call, a database read — is not worth paying for a request
that was never going to be answered.

### The adapters answer the same way

The framework adapters — `m.HTTPHandler()`, `m.express()` and
`m.asgi()` — call the same handler, so they follow the same rule: an
adapter does not answer a skill the agent did not advertise either.
The capabilities are on the signed card and in the announcement, and
an endpoint that answered an unoffered skill would be contradicting
them just as much as the mesh path would.

The **authorizer is not consulted on the adapter path.** It needs a
verified peer, and an HTTP request has no identity: the remote
address is a connection, not a peer. The capability check needs
nothing but the agent's own card, so it applies everywhere.

### What this is not

This is **not** peer authentication. The card is still verified in the
handshake, and a peer with an invalid signature is still refused
there. This is about what a *verified* peer is allowed to ask for.

And it is **not** the capability layer of `pkg/security`. That layer
is Go-only, it gates on the *caller's* capabilities, and it is wired
into the v0 router — not the mesh. The mesh's rule is about the
*callee's* own advertisement, and it is in all four SDKs.

### The tests

Each SDK has four: an unoffered skill is refused and the handler
never sees it; an empty capability list refuses nothing; the
authorizer can refuse a call; and the policy is not consulted for an
unoffered skill. The Go, TypeScript and Python SDKs have a fifth: the
HTTP adapter refuses an unoffered skill too.

The cross-SDK test
(`test/mesh_admission_cross_sdk_test.go`) has the TypeScript, Python
and Rust peers call the Go mesh with a skill it did not advertise and
insist that the refusal reaches them.

## The constraints

Each SDK has rules that come from its environment, and the
implementation must respect them.

**Go** — `go.mod` declares `go 1.26.0`; the code must still compile
with Go 1.22 (no `net.UDPConn` multicast methods: Go 1.26 removed
them — use `golang.org/x/net/ipv4`). The mesh lives in `pkg/mesh`.
No new module dependencies.

**TypeScript** — ES modules. `ts/src/mesh.ts` is exported from
`ts/src/index.ts` as `export * as mesh from "./mesh.js"`. The SDK has
no runtime dependencies; `tsx` is a dev dependency only. The tests
run with `npx tsx --test test/*.test.ts`.

**Python** — standard library only; there is no PyPI access. The
tests run with `python3 -m unittest discover -s test -p "test_*.py"`.
The mesh is async: `asyncio`. The ASGI adapter is a plain
`async def app(scope, receive, send)` — it must not import any web
framework.

**Rust** — **zero** Cargo dependencies; crates.io is not reachable, so
the build must work with `cargo --offline`. No tokio: the SDK has its
own runtime in `rs/src/async_rt.rs` (`block_on`, `block_on_timeout`).
The JSON value type is `canonical::Value`. The native shims are in
`rs/native/`; the socket options must be set *before* the bind, so
the socket is created in C (`nm_udp_socket`).

## The tests

Each SDK ships:

1. **A unit test for the request/reply exchange** over a real socket
   pair: the handler is called, the result comes back, the ids match.
2. **A test that a reply with the wrong `requestId` is ignored.**
3. **A test that a handler that raises produces an error reply.**
4. **A test for the peer table**: `addPeer` and the announcement path.
5. **A test for the framework adapter**: a fake request goes in, a
   response comes out.
6. **A test that a pinned peer is refused.**

And the gate: a **live cross-SDK test** (`test/mesh_cross_sdk_test.go`)
where a Go mesh calls an SDK mesh **by peer id** over real multicast
DNS — the address comes from the announcement, not from a
hand-written table — and the reply comes back. TypeScript, Python and
Rust.

## v1.21 — more than one connection

Until v1.21 a call opened a TCP connection, ran the handshake, made
the exchange and closed the connection. Two calls to the same peer
could not be in flight at once, and a peer that answered ten calls in
a row saw ten handshakes.

A mesh now keeps a **pool of connections per peer**.

### The rules

1. A call takes a connection out of the pool and puts it back when it
   is done.
2. An idle connection is handed straight to the next call. That is
   the reuse: a peer that answers ten calls in a row sees one
   handshake, not ten.
3. Several calls to the same peer can be in flight at once, each on
   its own connection. One exchange per connection — the caller reads
   the reply itself, so a connection carries one request at a time.
4. The pool holds at most `MaxConnsPerPeer` connections for one peer
   (four by default). A call that finds the pool at its cap waits for
   a connection to come free, up to its deadline.
5. A connection that failed at the transport level is closed, never
   reused. A peer that answered with a *skill* error has answered:
   that connection is good and goes back into the pool.
6. An idle connection is closed after `IdleTimeout` (a minute by
   default), so a mesh does not hold sockets open for ever.
7. `Close` closes every pooled connection, idle and in use. A call
   that is using one sees the socket close under it and fails, which
   is what should happen when the mesh is going away.

### The options

| Go | TypeScript | Python | Rust | Kotlin | Meaning |
|-----|------------|--------|------|--------|---------|
| `Options.MaxConnsPerPeer` | `MeshOptions.maxConnsPerPeer` | `max_conns_per_peer` | `MeshOptions::with_max_conns_per_peer` | `MeshOptions.maxConnsPerPeer` | How many connections the pool holds for one peer. Four by default. |
| `Options.IdleTimeout` | `MeshOptions.idleTimeout` | `idle_timeout` | `MeshOptions::with_idle_timeout` | `MeshOptions.idleTimeout` | How long an unused connection is kept. A minute by default. |
| `Options.DisablePool` | `MeshOptions.disablePool` | `disable_pool` | `MeshOptions::with_disable_pool` | `MeshOptions.disablePool` | Open a fresh connection for every call and close it afterwards — what a mesh did before v1.21. |

The names follow the rule the rest of the contract follows: the same
name in the same shape in every language. Python takes the camelCase
spellings as well, and so does the Kotlin.

There is one more, and it is a way to look at the pool rather than to
change it:

| Go | TypeScript | Python | Rust | Kotlin | Meaning |
|-----|------------|--------|------|--------|---------|
| `Mesh.Connections(peer)` | `mesh.connections(peer)` | `m.connections(peer)` | `mesh.connections(peer)` | `mesh.connections(peer)` | How many connections the mesh holds for a peer: the idle ones and the ones a call is using. |

It is the size of the pool for that peer, and it is how a test counts
the connections a peer opened.

### What a reader should notice

**Nothing changed on the wire.** A pooled connection is an ordinary
NetMesh session: the same handshake, the same `SKILL_REQUEST` and
`SKILL_RESPONSE`, the same card verification. The pool is about how
many TCP connections there are, not about what goes over them.

**The handshake is still checked once per connection, not once per
call.** The card a connection was opened with is the card the peer
had then. Reusing the connection reuses that verified identity — and
a peer whose key changed is a peer whose key changed for the life of
the connection, not for one call.

**One exchange per connection.** The caller reads the reply itself, so
a connection carries one request at a time. Concurrent calls need
concurrent connections — which is exactly what the pool provides.

**The forward secrecy is per connection.** This is the honest cost of
the pool. A pooled connection carries several exchanges, and they all
travel under one session's keys. A caller who wants a fresh session
for every exchange sets `disablePool` and pays a handshake for it.

### The tests

Each SDK ships the Go's seven:

1. The second call reuses the connection (the peer sees one session).
2. Concurrent calls use their own connections (the peer sees four).
3. The pool never holds more than the cap, and the calls that wait
   still succeed.
4. A skill error does not poison the pool.
5. An idle connection is closed.
6. The pool can be switched off, and every call gets a fresh
   connection.
7. `Close` closes the pooled connections.

The Go's implementation is the reference: `pkg/mesh/pool.go` and
`pkg/mesh/pool_test.go`. The Kotlin's is `kt/src/main/kotlin/netmesh/Pool.kt`
and `kt/src/test/kotlin/netmesh/PoolTest.kt` — the same seven, in the
same order, with the same expectations.

## What it does not do

- **No streaming.** A request has one result. The streaming
  primitives are in `ts/src/stream.ts` and are not wired into the
  mesh yet.
- **No peer authentication beyond the card.** The card says who the
  peer is, and the handshake refuses a peer whose card does not
  verify. Whether a *verified* peer may call a *particular* skill is
  the `authorize` hook's business — and it is off by default.
- **No broadcast.** `call` is one peer at a time. The blackboard and
  the board are the broadcast mechanisms.
- **IPv4 only**, like the responder.
