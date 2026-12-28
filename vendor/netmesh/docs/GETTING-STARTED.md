# Getting Started with NetMesh

This guide takes you from `git clone` to a running NetMesh agent
exchanging signed envelopes with another agent, in five
minutes.

## What is NetMesh?

NetMesh is a **substrate protocol** for AI agents. It sits
below application protocols like A2A and MCP and above
network transports like TCP, QUIC, BLE, and Hyperswarm.
NetMesh is a *peer* of A2A/MCP, not a parent or a competitor.

In one sentence: **NetMesh is "TCP for agents"** — it gives
agents a portable way to discover each other, authenticate
each other, exchange signed envelopes, and translate between
incompatible application protocols (OpenAI ↔ Anthropic ↔ MCP,
etc.).

For the full design rationale, see
[`docs/ARCHITECTURE.md`](./ARCHITECTURE.md).

## Prerequisites

- **Go 1.19+** (for the Go SDK)
- **Python 3.8+** (for the Py SDK)
- **Node 18+** (for the TS SDK and Hyperswarm sidecar)
- **`make`** and **`git`**

```bash
# Debian/Ubuntu
sudo apt-get update
sudo apt-get install -y golang nodejs npm python3 python3-pip make git

# macOS
brew install go node python@3.11 make
```

## Clone and build

```bash
git clone https://github.com/<your-org>/netmesh
cd netmesh
make install-dev          # one-time
make test                 # runs all test suites (~30s)
```

If every suite passes, you're ready to start.

## Quickstart: Two agents talking

The fastest way to see NetMesh work is to run the polyglot
demo. This spins up a router, a Go orchestrator, a Python
agent, and a second Go agent; the orchestrator issues a
SKILL_REQUEST in OpenAI format, the router translates it to
Anthropic format for the worker, the worker replies, and the
router translates the reply back to OpenAI.

```bash
make demo
```

Expected output (simplified):

```
[router] listening on :7777
[orchestrator] hello (openai/2025-01-01)
[py-agent] hello (openai/2025-01-01)
[go-agent] hello (anthropic/2025-01-01)
[orchestrator] sending skill_request to go-agent
[router] translating openai → anthropic for go-agent
[go-agent] got SKILL_REQUEST (anthropic shape)
[go-agent] replying with anthropic-shape result
[router] translating anthropic → openai for py-agent
[py-agent] got SKILL_RESPONSE (openai shape)
[orchestrator] DONE
```

## Two statements

Since v1.20, joining a mesh is two statements — in any of the five
languages, from inside any framework. Everything else is inside: the
keypair, the signed card, the TCP listener, the DNS-SD
advertisement, the peer table, the encrypted session, the
request/reply correlation, the signing.

One thing to know before you write the handler: since v1.24 the
`capabilities` you list are the **admission list**, not a
description. The mesh answers the skills it advertises, and a peer
that asks for anything else gets an error instead of a result:

```
mesh: this mesh does not offer the skill "translate"; it offers [summarise]
```

So if your handler can do more than your capabilities say, list the
extra skills — the capabilities go on the signed card and into the
announcement, and the mesh keeps the promise both of them make. A
mesh that advertises **nothing** is not restricted: an empty list
promises nothing, so there is nothing to check against.

### Python

```python
import netmesh

async def handler(request):
    # request["skill"] is the skill that was asked for;
    # request["params"] is the parameters it was asked with.
    return {"summary": f'the corpus index is {request["params"]["text"]}'}

# The mesh is already serving when this returns.
m = await netmesh.mesh(
    name="researcher",
    capabilities=["summarise"],
    handler=handler,
)

# The peer has to be in the peer table — it comes from the
# announcement the responder heard, or from add_peer().
reply = await m.call(peer_id, "summarise", {"text": "..."})
print(reply["summary"])
```

### TypeScript

```ts
import { mesh } from "netmesh/mesh.js";

const m = await mesh({
  name: "researcher",
  capabilities: ["summarise"],
  handler: async (request) => {
    // request.skill is the skill that was asked for;
    // request.params is the parameters it was asked with.
    const text = request.params.text as string;
    return { summary: `the corpus index is ${text}` };
  },
});

// The mesh is already serving when this returns.
const reply = await m.call(peerId, "summarise", { text: "..." });
console.log(reply.summary);
```

The same two statements exist in Go (`mesh.New` / `m.Call`) and in
Rust (`Mesh::new` / `m.call`) — the contract is
[`docs/MESH-API.md`](./MESH-API.md).

### Several calls at once (v1.21)

A mesh keeps a **pool of TCP connections per peer**, so several calls
to the same peer can be in flight at once and a connection that just
carried an exchange is reused by the next call. There is nothing to
turn on: the pool is the default.

```python
# Four calls at once, each on its own connection.
import asyncio

replies = await asyncio.gather(
    m.call(peer_id, "summarise", {"text": "one"}),
    m.call(peer_id, "summarise", {"text": "two"}),
    m.call(peer_id, "summarise", {"text": "three"}),
    m.call(peer_id, "summarise", {"text": "four"}),
)
```

If you want to change the shape of the pool, there are three options,
with the same names in every language:

| Option | Default | What it does |
|--------|---------|--------------|
| `maxConnsPerPeer` | 4 | How many connections the mesh holds for one peer. A call that finds the pool at its cap waits for a connection to come free, up to its deadline. |
| `idleTimeout` | 60 seconds | How long a connection nobody is using is kept before it is closed. |
| `disablePool` | false | Open a fresh connection for every call and close it afterwards — the behaviour before v1.21. Set it when you want a fresh session for every exchange. |

In Python they are `max_conns_per_peer`, `idle_timeout` and
`disable_pool` (the camelCase spellings work too); in Go
`mesh.Options.MaxConnsPerPeer`, `mesh.Options.IdleTimeout` and
`mesh.Options.DisablePool`; in Rust `MeshOptions::with_max_conns_per_peer`,
`MeshOptions::with_idle_timeout` and `MeshOptions::with_disable_pool`.

### What the handler receives, and what it returns

The handler is called once per incoming request. It receives one
argument, and returns one value.

**It receives a request.** In Python the request is a mapping — a
`dict` — so `request["skill"]` and `request["params"]` are the two
fields a handler usually wants; the rest (`request["peer"]`,
`request["requestId"]`, `request["sessionId"]`, `request["deadline"]`)
are there too, and the same names are readable as attributes
(`request.peer`, `request.request_id`, …). In TypeScript it is an
object with the same fields under their wire names: `peer`, `skill`,
`params`, `requestId`, `sessionId`, `deadline`.

**It returns a map** — a JSON object of the result. In Python that is
a `dict`; in TypeScript it is a `Record<string, unknown>`, or a
promise of one. An async handler is fine in both.

**A handler that raises produces an error reply**, not silence: the
reply carries the error, and the caller's `call` fails with it. The
mesh does not swallow errors.

**A mesh with no handler still serves.** A request that arrives with
no handler is answered with an error.

**The handler runs on its own task** — a goroutine, a task, a thread.
A handler that blocks does not block the mesh.

Nothing on the wire changed: the request and the reply are the
`SKILL_REQUEST` and `SKILL_RESPONSE` messages NetMesh already had.

## Build your first agent (Go)

The whole agent, in about 30 lines:

```go
package main

import (
    "context"
    "fmt"

    "github.com/example/netmesh/pkg/mesh"
)

func main() {
    m, err := mesh.New(context.Background(), mesh.Options{
        Name:         "my-agent",
        Capabilities: []string{"summarise"},
        Handler: func(ctx context.Context, req mesh.Request) (map[string]any, error) {
            return map[string]any{"summary": "…" + req.Params["text"].(string)}, nil
        },
    })
    if err != nil {
        panic(err)
    }

    // Serve starts the listener and the DNS-SD responder.
    if err := m.Serve(context.Background()); err != nil {
        panic(err)
    }
    defer m.Close()

    fmt.Println("my peer id:", m.PeerID())

    // Call a peer that the responder announced (or one you filed
    // by hand with AddPeer).
    reply, err := m.Call(context.Background(), peerID, "summarise",
        map[string]any{"text": "hello"})
    if err != nil {
        panic(err)
    }
    fmt.Println("reply:", reply)
}
```

Save it as `agent.go`, then:

```bash
go mod init myagent
go mod edit -replace github.com/example/netmesh=/path/to/netmesh
go get github.com/example/netmesh/pkg/...
go run agent.go
```

If you want to see the wire instead of the API, the
[integration guide](./INTEGRATION.md) has a raw TCP client that
speaks the envelope protocol by hand — with no encryption, so it is
a teaching example, not a deployment.

## Build your first agent (Python)

The Python SDK is stdlib-only except for `cryptography`:

```bash
pip install cryptography
```

```python
import asyncio, sys
sys.path.insert(0, "/path/to/netmesh/py/src")
from netmesh.mesh import Mesh

async def handler(request):
    # request["params"] holds the caller's parameters.
    return {"summary": request["params"]["text"]}

async def main():
    m = Mesh(
        name="my-agent",
        capabilities=["summarise"],
        handler=handler,
    )
    await m.serve()          # starts the listener and the responder
    print("my peer id:", m.peer_id)

    reply = await m.call(peer_id, "summarise", {"text": "hello"})
    print("reply:", reply)

asyncio.run(main())
```

(The full example is in `py/examples/quickstart.py`.)

## Build your first agent (TypeScript)

```bash
cd ts && npm install
```

```typescript
import { Mesh } from "./src/mesh.js";

const m = new Mesh({
  name: "my-agent",
  capabilities: ["summarise"],
  handler: async (request) => ({ summary: request.params.text }),
});

await m.serve();
console.log("my peer id:", m.peerId);

const reply = await m.call(peerId, "summarise", { text: "hello" });
console.log("reply:", reply);
```

```typescript
import { generateKeyPair } from "./src/identity.js";
import { Envelope, TypeHello, Version, newId } from "./src/protocol.js";
import { checkEnvelopeWithReplay, newReplayCache } from "./src/security.js";

const kp = generateKeyPair();
console.log("My peer ID:", kp.peerId);
```

## Build your first agent (Rust)

```bash
cd rs && cargo build --release
```

```rust
use netmesh::mesh::{Mesh, MeshOptions};
use netmesh::canonical::Value;
use std::sync::Arc;

fn main() -> Result<(), String> {
    let options = MeshOptions::new("my-agent")
        .with_capabilities(&["summarise"])
        .with_handler(Arc::new(|request: netmesh::mesh::Request| {
            let mut params = match request.params {
                Value::Object(m) => m,
                _ => Default::default(),
            };
            let text = params.get("text")
                .and_then(|v| match v {
                    Value::String(s) => Some(s.clone()),
                    _ => None,
                })
                .unwrap_or_default();
            Ok(Value::Object([("summary".to_string(), Value::String(text))].into_iter().collect()))
        }));

    let m = Mesh::new(options)?;
    m.serve()?;
    println!("my peer id: {}", m.peer_id());

    // The peer id comes from the peer table, which the DNS-SD
    // announcement fills.
    let peer_id = "the-peer-id";
    let reply = m.call(&peer_id, "summarise", Value::Object(Default::default()))?;
    println!("reply: {:?}", reply);
    Ok(())
}
```

The Rust SDK has no external crates — the JSON type is the SDK's
own (`netmesh::canonical::Value`), not `serde_json`'s.

## Wire protocol at a glance

NetMesh envelopes are JSON objects with this shape:

```json
{
  "type": "SKILL_REQUEST",
  "version": "1.1",
  "from": "ed25519:abc123...",
  "to": "ed25519:def456...",
  "appProtocol": "openai",
  "appVersion": "2025-01-01",
  "sessionId": "...",
  "id": "01901234-5678-7abc-9def-...",
  "ts": "2026-09-30T11:04:03.123Z",
  "payload": { ... },
  "signature": "<hex ed25519 signature over canonical JSON of the rest>"
}
```

Frames are length-prefixed (4-byte big-endian length, then
the JSON bytes). Canonical JSON uses Go's encoding/json with
sorted keys at marshal time.

For the full spec, see [`docs/SPEC.md`](./SPEC.md).

## Routing, translation, and discovery

Three v1.1 features you get for free:

- **Routing**: a TCP router (`demo/cmd/router`) that
  accepts HELLOs, registers peer→connection mappings, and
  forwards envelopes. It enforces signature + freshness +
  replay protection.
- **Translation** (`demo/cmd/translation-router`): if peer A
  speaks `openai/2025-01-01` and peer B speaks
  `anthropic/2025-01-01`, the translation router rewrites
  the envelope payload on the wire so each side sees its
  expected shape.
- **mDNS discovery** (`pkg/dnssd` to advertise, `pkg/transport/mdns`
  to browse): agents on the same LAN can find each other via
  `_netmesh._tcp` without any configuration.

## Files, and a mesh that agrees

Two things arrived after v1.1 that are worth knowing about on
day one.

### Sending a file to another agent

`netmesh-ftp/1.0` is a first-class app protocol: an agent offers
a file, the receiver accepts or rejects, the bytes move in
windowed chunks, and the result is checksum-verified. There is an
engine in all four SDKs, and the four engines are proven to
interoperate over a real socket.

```go
// Offer a file to a peer over an established session.
conn := ftp.NewConn(stream, kp, peerID)          // stream is an iface.Stream
src, _ := ftp.OpenFileSource("report.pdf")
defer src.Close()

sender := ftp.NewSender(kp.PeerID(), peerID, conn, ftp.DefaultLimits())
m, err := sender.Send(ctx, src, ftp.OfferOptions{
    ChunkSize: 64 << 10,
    Window:    8,
    MimeType:  "application/pdf",
})
```

The engine has the same shape in the other three SDKs — a sender, a
receiver, a source, a sink. The wire format does not change.

```sh
make demo-ftp-agent     # drive a transfer from the command line
```

Read [`docs/FTP.md`](./FTP.md) for the wire format, the engine
API in each SDK, and the difference between aborting a transfer
and releasing it.

### A mesh that agrees rather than just talks

`pkg/routing` picks which peer takes a job, by capability, load
and trust — and returns the reasons with the answer.
`pkg/board` and `pkg/blackboard` are the shared surfaces: signed,
content-ordered, Merkle-anchored, so two coordinators that
disagree converge, and what was decided can be proven afterwards.

```sh
make demo-mesh-router      # who takes the job, and why
make demo-mesh-agreement   # two coordinators, one task, taken twice
make demo-mesh-partition   # the link breaks, and heals
```

Read [`docs/MESH.md`](./MESH.md) for the story, and for the
honest list of what these do not do.

### A relay that snoops, and learns nothing

`pkg/secure` seals every payload with XChaCha20-Poly1305 over a
forward-secret X25519 session key. Since v1.14 that is in **all
five SDKs**, byte for byte, and it is demonstrated rather than
asserted: a Go agent and an agent written in another language
exchange encrypted payloads through a relay that records every
byte, and the demo prints what the relay saw.

```sh
make demo-mesh-secure      # the relay routed every frame and read none of it
```

The demo needs one of the interop peers — the TypeScript one
(`npm install` in `ts/`), the Python one, or the Rust one.

### The encrypted session, in your language

Since v1.15 the whole handshake is in all five SDKs: the
HELLO/WELCOME/CHALLENGE/RESPONSE/READY exchange, the X25519 key
agreement, the sealed payload, the peer binding, and the refusal to
fall back to plaintext.

```ts
// TypeScript — async.
import { Session } from "netmesh/secure-session.js";

const session = await Session.dial(stream, kp, peerID, {
  card,
  expectedPeer: peerID,   // refuse a WELCOME from anybody else
});
await session.send(env);           // the payload is sealed
const got = await session.recv();  // and unsealed
```

```python
# Python — async since v1.16. The synchronous Session is a wrapper
# over the same implementation, so the two cannot drift apart.
from netmesh.secure_session import Agent, SessionOpts

agent = await Agent.connect(host, port, kp, peer_id, SessionOpts(
    card=card,
    expected_peer=peer_id,
))
await agent.send(env)
got = await agent.recv()
```

```rust
// Rust — async since v1.16, on NetMesh's own executor: crates.io
// is unreachable from the build environment, so there is no tokio.
use netmesh::async_rt::block_on;
use netmesh::secure_session::{Agent, SessionOpts};

let mut opts = SessionOpts::new(card);
opts.expected_peer = peer_id;
let agent = Agent::dial(reader, writer, kp, &peer_id, &opts)?;
block_on(agent.send(&env))?;
let got = block_on(agent.recv())?;
```

`expectedPeer` is the check that matters. Without it, a relay that
terminates the handshake can answer in its own name, derive the
same session key, and read everything. Set it whenever you know
who you meant to talk to.

### Finding the mesh on your own

An agent that is told nothing about its peers can still find them,
learn what they can do, and route work to the right one.

```go
import "github.com/example/netmesh/pkg/peers"

// The directory holds the peers you know about.
dir := peers.NewDirectory()

// The scout turns a hint into a fact: it dials each peer, runs the
// real handshake, and files the card that comes back.
scout := &peers.Scout{
    Self: kp,
    Card: card,
    Dir:  dir,
    Dial: func(ctx context.Context, peer identity.PeerID) (transport.DuplexStream, error) {
        return agent.OpenStream(peer)
    },
}
scout.Discover(ctx)

// The router follows the directory. Its peer table fills itself —
// nobody calls Register.
matcher := routing.New()
matcher.Attach(dir)

decision, err := matcher.Select(routing.Request{Requires: "summarise"})
```

Two rules, and the code keeps them apart:

- The **rendezvous point** (a topic, an mDNS domain) says *that* a
  peer exists. That is a hint, and it is filed as one.
- The peer's **signed card**, fetched over a live handshake, says
  *what it can do*. That is a fact, and the router routes on it.

```sh
make demo-mesh-discover
```

### Being the one that is waited for

So far every example has *dialled*. A mesh needs both sides to be
able to wait, and until v1.18 only Go could accept a connection.

```python
# Python — the agent that is waited for.
from netmesh.listener import Listener
from netmesh.secure_session import SessionOpts

listener = Listener(
    kp, card,
    host="0.0.0.0", port=0,
    opts=SessionOpts(card=card, expected_peer=peer_id),
)

async def on_connect(agent):
    got = await agent.recv()                 # its own connection, reader, inbox
    await agent.send(Envelope(
        type="DELEGATE", from_=my_id, to=agent.peer(),
        payload={"secret": "the corpus index is 3333-4444-5555"},
    ))

await listener.start(on_connect)
print("listening on", listener.address)
```

```ts
// TypeScript — the same.
import { Listener } from "netmesh/listener.js";
const listener = new Listener(kp, card, { card, expectedPeer: peerID }, "0.0.0.0", 0);
await listener.start(async (agent) => {
  const got = await agent.recv();
  await agent.send(newEnvelope({ type: "DELEGATE", from: peerID, to: agent.peer(), payload: { secret } }));
});
```

```rust
// Rust — the same. No tokio: crates.io is not reachable.
use netmesh::listener::Listener;
let listener = Listener::new(kp, SessionOpts::new(card), "0.0.0.0:0")?;
let listener = listener.start(Arc::new(move |agent| { /* ... */ }));
```

The listener learns *who* is talking from the peer's **signed card**,
in the handshake — not from the transport, and not from a name you
gave it. If you know which peer you expect, pin it:
`expected_peer`. A handshake that fails is not fatal: the connection
is closed and the listener keeps accepting.

### Announcing yourself on the LAN

An agent that only waits has to be *found*. The Go SDK advertises
itself with a DNS-SD library; the other three have no such library,
so they answer the query themselves.

```python
# Python — announce this agent.
from netmesh.mdns import Responder

responder = Responder(
    peer_id=my_id,
    port=4242,                      # the port your transport listens on
    capabilities=["summarise"],      # hints; the real thing is in your card
)
responder.start()
```

```ts
// TypeScript — the same.
import { Responder } from "netmesh/mdns.js";
const responder = new Responder({ peerId: myID, port: 4242, capabilities: ["summarise"] });
await responder.start();
```

```rust
// Rust — the same.
use netmesh::mdns::{Responder, ResponderOptions};
let responder = Responder::new(ResponderOptions::new(&my_id, 4242)).start()?;
```

The answer is byte for byte the one the shared vector pins
(`test/mdns_vectors.json`), so a Go agent finds a TypeScript, Python
or Rust agent on the same LAN and dials the address it discovered.

The responder is **RFC 6762**, and it takes a moment to settle: it
probes for its name first (three probes, 250 ms apart, after a random
0-250 ms delay), then announces the name it won (twice, a second
apart). A browser that asks in the first second may get no answer —
the announcement is what finds the agent. It is also why two agents
with the same peer id do not both claim the same name: the loser of
the tiebreak takes a new one, "netmesh-abc12345 (2)".

One thing to be clear about: **DNS-SD carries no signatures.** The
advertisement says *that* a peer exists. What it can *do* comes from
the signed card, fetched over a live handshake — the same two-layer
trust as the announcement.

### The agent, and why it is isolated

An **agent** owns a connection, a reader and an inbox. Nothing is
shared between agents.

```python
# Ten agents in one process, ten independent conversations.
agents = [
    await Agent.connect(host, port, kp, peer_id, SessionOpts(card=card, expected_peer=peer_id))
    for peer_id in peers
]
```

The reader is the agent's own — a task in Python and TypeScript, a
thread in Rust — so a caller that awaits `recv` is never parked in
a socket read, and one agent's traffic can never turn up in
another agent's inbox.

Use the plain `Session` when you have one connection and want the
simplest API. Use the `Agent` when you have several, or when the
read has to happen somewhere other than where you are waiting.

## Next steps

- Read [`docs/INTEGRATION.md`](./INTEGRATION.md) — the four
  integration paths (A2A bridge, TCP wire-protocol, in-process
  Go, custom transport) with code in Go and Python.
- Read [`docs/FTP.md`](./FTP.md) — the file transfer protocol.
- Read [`docs/MESH.md`](./MESH.md) — task matching, agreement,
  revocation and the demos.
- Read [`docs/SPEC.md`](./SPEC.md) — the protocol spec.
- Read [`docs/ARCHITECTURE.md`](./ARCHITECTURE.md) — design
  rationale and tradeoffs.
- Read [`docs/SECURITY-MODEL.md`](./SECURITY-MODEL.md) —
  threat model and what NetMesh does and doesn't defend.
- Look at [`demo/`](./../demo/) — runnable end-to-end demos.
- Look at [`examples/`](./../examples/) — small programs
  demonstrating each SDK.

## Where to get help

- GitHub Discussions for design questions.
- GitHub Issues for bugs and feature requests.
- `docs/FAQ.md` for common questions.
- Security disclosures: `security@netmesh.dev`.

## What's next?

`CHANGELOG.md` has the full history, and the
[status document](./STATUS.md) has the honest state of every part.
The open ends, as of v1.21:

- **Real LLM integration in the demo agents** — they still answer
  with canned responses. The protocol around them is real; the
  brains behind the demo handlers are not.
- **Zero-knowledge credentials** — the capability credential today
  is an ed25519 signature over a fixed set of public inputs. It is
  a real signature and it verifies offline, but it is not a ZK
  proof: it says "the org signed this", not "the org signed this
  *and* I know nothing else about it".
- **A peer-to-peer transport in the agent API** — `pkg/agent`
  still runs on the in-process transport. The Mesh API is the path
  that talks over the network, and `pkg/agent` has not caught up.
- **Client-side multiplexing** — the pool keeps several connections
  per peer open, but there is no way to write several requests on
  one connection and read the replies back out of order.
- **IPv6** — the DNS-SD responder and the transports are IPv4 only.
