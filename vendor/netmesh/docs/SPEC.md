# NetMesh v1.0 Specification

**Status:** Stable
**Date:** 2026-09-10
**Supersedes:** docs/SPEC-DELTA-v1.0.md (the delta is now folded in)
**License:** Apache 2.0

> NetMesh is a **networking substrate for AI agents**. It
> sits next to MCP and A2A, not above them. A2A defines
> what agents say. MCP defines how agents use tools.
> NetMesh defines how any of those messages reach their
> peer — over any transport, through any topology, with
> cryptographic identity, store-and-forward when needed.

---

## 1. Goals and non-goals

### 1.1 Goals

1. **Transport-pluggable**: a NetMesh peer can run on
   in-process bus, TCP+TLS, QUIC, file/USB/sneakernet, BLE.
   New transports are added without changing agents.
2. **Application-protocol-agnostic**: NetMesh carries any
   payload. A2A and MCP are first-class profiles, but
   netmesh-native (HELLO, DELEGATE, SKILL_OFFER, ...) is
   the default.
3. **Cryptographic identity built in**: every peer has an
   ed25519 keypair; the public key (hex) is the peerId.
   No bearer tokens, no OAuth on the wire.
4. **Store-and-forward**: when a peer is unreachable, the
   message is held by intermediaries until it can be
   delivered.
5. **Airgappable**: the same code can run on a
   network-connected laptop, an airgapped Raspberry Pi, and
   a phone over BLE.
6. **Multi-language**: the spec is language-neutral; Go is
   the first reference implementation, TypeScript is next.

### 1.2 Non-goals

- **Agent framework**: NetMesh is not a runtime. It does
  not schedule, plan, or call LLMs.
- **Reputation**: NetMesh signs envelopes and verifies them, but it
  keeps no score of who has been good. Reputation is delegated to
  identity-layer systems (DID, VC, EAS) that sit outside it.
- **Storage layer**: the store is a transient buffer for
  store-and-forward. It is not a database.
- **DNS, NAT-traversal**: out of scope. The transports use
  operator-supplied addresses; the DHT sidecar is the exception,
  and it borrows its NAT traversal from Hyperswarm.

## 2. Concepts

| Concept         | Description                                         |
|-----------------|-----------------------------------------------------|
| `Peer`          | An agent identified by its `peerId` (ed25519 pubkey, hex) |
| `Envelope`      | A unit of messaging; the only thing on the wire     |
| `Transport`     | Pluggable byte-pipe (local-bus, tcp+tls, file, ble) |
| `Multiplexer`   | A Transport that delegates to a list of inner Transports |
| `Store`         | Local buffer for offline / unreachable peers        |
| `App protocol`  | A protocol carried in `Envelope.Payload` (a2a, mcp, custom) |
| `Session`       | An end-to-end message stream between two peers      |

## 3. Identity

Every peer has an ed25519 keypair. The public key, hex-encoded
(64 lowercase hex chars), is the `peerId`. The 32-byte raw
private key is the secret. A peer may carry multiple
keypairs (rotation, per-transport, per-app-protocol), but
only one is the **primary** peerId at a time.

```text
peerId = hex(ed25519.PublicKey)   // 64 chars
```

The Agent Card (see §6) carries the peerId and a human-
readable name. The card is signed by the peerId's key.

## 4. Envelope

The Envelope is the only thing on the wire. v0.1 envelopes
are valid v1.0 envelopes; v1.0 readers ignore unknown
fields.

### 4.1 Fields

| Field          | Type      | Required | Notes |
|----------------|-----------|----------|-------|
| `type`         | string    | yes      | Message type, e.g. `HELLO`, `DELEGATE`, `a2a.task` |
| `version`      | string    | yes      | NetMesh envelope version (`"1.0"`) |
| `from`         | peerId    | yes      | Sender |
| `to`           | peerId    | yes      | Recipient (or broadcast topic) |
| `id`           | string    | yes      | Message id (UUID) |
| `sessionId`    | string    | no       | For grouping related messages |
| `ts`           | RFC 3339  | yes      | Send time, UTC, millisecond precision |
| `ttl`          | int       | no       | Time-to-live, seconds; v0 readers ignore |
| `appProtocol`  | string    | no       | e.g. `a2a`, `mcp`, `netmesh-native` (default) |
| `appVersion`   | string    | no       | Version of the app protocol, e.g. `1.0` |
| `payload`      | bytes     | yes      | The actual message (JSON, CBOR, or anything) |
| `signature`    | string    | yes      | ed25519 signature over canonical form |

### 4.2 Canonical form

Signatures are over a **canonical JSON** of the envelope
with `signature: ""` and sorted keys. See
`pkg/identity/canonical.go` for the exact rules.

### 4.3 Transport frame

On the wire, an envelope is wrapped in a length-prefixed
frame:

```text
+--------+----------------+
| 4-byte | N-byte         |
| BE len | JSON envelope  |
+--------+----------------+
```

Max payload is 16 MiB. Larger payloads are split (v1.1).

## 5. Transports

A `Transport` is anything that can move bytes between two
peerIds. v1.0 ships:

| Transport  | Use case                          | Maturity |
|------------|-----------------------------------|----------|
| local-bus  | in-process (tests, demos)         | stable   |
| tcp+tls    | internet (default)                | stable   |
| quic       | internet, low latency             | stable (v1.3) |
| mdns       | LAN discovery (DNS-SD)            | stable (v1.2) |
| file       | airgapped, sneakernet, USB        | stable   |
| ble        | phone/edge                        | stub     |
| multi      | combine N transports              | stable   |
| hyperswarm | internet P2P via a DHT            | partial — the sidecar client, not a transport |

The interface is small. It is declared in
`pkg/transport/iface/iface.go`, and the transports that implement it
live beside it:

```go
type Transport interface {
    // LocalInfo returns info about this transport and how it can
    // be reached.
    LocalInfo() TransportInfo

    // OpenStream dials a peer. Returns nil if the peer is not
    // reachable via this transport.
    OpenStream(ctx context.Context, peer PeerID) (Stream, error)

    // Inbound returns a channel of streams from remote peers.
    // The channel is closed when the transport is closed.
    Inbound() <-chan Stream

    // Lookup returns the transport's known addresses for a peer,
    // if any. Used by the multiplexer to pick a transport.
    Lookup(peer PeerID) ([]TransportInfo, bool)

    // Close shuts the transport down.
    Close() error
}

type Stream interface {
    Read(ctx context.Context, maxBytes int) ([]byte, error)
    Write(ctx context.Context, b []byte) error
    Close() error
    RemotePeerID() PeerID
    LocalPeerID() PeerID
    Metadata() StreamMetadata
}
```

## 6. Agent Card

Every peer has an Agent Card — a JSON document describing
the peer. v1.0 cards are valid v0.1 cards; new fields are
added in v1.0.

```json
{
  "agentId": "<peerId>",
  "name": "research-agent",
  "description": "...",
  "version": "1.0",
  "capabilities": ["summarize", "search"],
  "transportEndpoints": [
    { "transport": "tcp+tls", "addr": "agent.example.com:4433" }
  ]
}
```

The card is signed by the peerId's key.

## 7. Session lifecycle

### 7.1 Handshake

1. Initiator sends `HELLO` with its card, capabilities,
   and a nonce.
2. Responder sends `WELCOME` with its card, accepted/
   rejected, and a nonce.
3. Initiator sends `READY` (echoing the responder's
   nonce).
4. Responder sends `READY_ACK` (echoing the initiator's
   nonce).

After `READY_ACK`, the session is open and may exchange
arbitrary envelopes.

### 7.2 Heartbeat

Either peer may send `PING`; the other replies `PONG` with
the same id. A peer that doesn't pong in 30s is considered
stale.

### 7.3 Close

Either peer sends `BYE` with a reason. The other peer
delivers any in-flight messages and closes the stream.

## 8. Messaging

### 8.1 NetMesh-native messages

| Type               | Direction | Purpose                       |
|--------------------|-----------|-------------------------------|
| `HELLO`            | c→s       | handshake                     |
| `WELCOME`          | s→c       | handshake                     |
| `READY`            | c→s       | handshake                     |
| `READY_ACK`        | s→c       | handshake                     |
| `DELEGATE`         | c→s       | multi-step task delegation    |
| `DELEGATE_ACCEPT`  | s→c       | delegation accepted           |
| `DELEGATE_FAIL`    | s→c       | delegation refused            |
| `DELEGATE_RESULT`  | s→c       | delegation result             |
| `SKILL_OFFER`      | c→s       | advertise a skill             |
| `SKILL_REQUEST`    | c→s       | ask for a skill               |
| `SKILL_RESPONSE`   | s→c       | skill bundle                  |
| `SKILL_TRANSFER`   | c→s       | push a skill bundle           |
| `CAPABILITY_QUERY` | c→s       | "who can do X?"               |
| `CAPABILITY_OFFER` | s→c       | "I can do X"                  |
| `DOCUMENT_PUSH`    | c↔s       | push a document               |
| `DOCUMENT_PULL`    | c↔s       | fetch a document              |
| `POLICY_UPDATE`    | c→s       | update a peer's policy        |
| `STORE`            | c→s       | store for offline peer        |
| `RETRIEVE`         | c→s       | pick up stored messages       |
| `REVOKE`           | c→s       | revoke capability/skill/key   |
| `PING` / `PONG`    | c↔s       | heartbeat                     |
| `ERROR`            | c↔s       | protocol error                |
| `BYE`              | c↔s       | close                         |

### 8.2 Application protocols

NetMesh carries any payload. v1.0 ships with profile
adapters for the 12 most common agent framework wire
formats (plus `netmesh-native`). All 14 are registered in
`docs/app-protocols.json`.

| # | AppProtocol            | Owner                    | Spec doc                          |
|---|------------------------|--------------------------|-----------------------------------|
| 1 | `netmesh-native`       | NetMesh                  | this document                     |
| 2 | `a2a/1.0`              | Google A2A               | `docs/a2a-profile.md`             |
| 3 | `mcp/2025-06-18`       | Anthropic MCP            | `docs/mcp-profile.md`             |
| 4 | `openai/2025-01-01`    | OpenAI Chat Completions  | `docs/openai-profile.md`          |
| 5 | `openai-assistants/2025-01-01` | OpenAI Assistants | `docs/openai-assistants-profile.md` |
| 6 | `anthropic/2025-01-01` | Anthropic Messages       | `docs/anthropic-profile.md`       |
| 7 | `google/v1beta`        | Google Gemini            | `docs/google-profile.md`          |
| 8 | `langchain/1`          | LangChain                | `docs/langchain-profile.md`       |
| 9 | `crewai/1`             | CrewAI                   | `docs/crewai-profile.md`          |
| 10 | `autogen/0.4`         | Microsoft AutoGen / AG2  | `docs/autogen-profile.md`         |
| 11 | `semantic-kernel/1`    | Microsoft Semantic Kernel| `docs/semantic-kernel-profile.md` |
| 12 | `llamaindex/0.10`      | LlamaIndex               | `docs/llamaindex-profile.md`      |
| 13 | `haystack/2`           | deepset Haystack         | `docs/haystack-profile.md`        |
| 14 | `dspy/2.6`             | Stanford DSPy            | `docs/dspy-profile.md`            |

The conversion between equivalent shapes in different
frameworks (e.g. OpenAI ChatMessage → Anthropic Message)
is handled by `pkg/translate/`. This makes NetMesh a
genuine substrate: an OpenAI-style agent and an
Anthropic-style agent can talk through the same wire
without either knowing the other's API.

Custom app protocols are allowed; they should be registered
in `docs/app-protocols.json` and given a stable name.

## 9. Store-and-forward

When a peer is unreachable, a NetMesh node can hold the
message on its behalf. The mechanism:

1. Sender wraps the envelope in a `STORE` envelope
   addressed to the offline peer.
2. The closest reachable NetMesh node (`STORE_FOR` peer)
   accepts the `STORE`, validates the inner envelope, and
   persists it with a TTL.
3. When the offline peer comes online, it sends `RETRIEVE`.
   The store returns any held envelopes.
4. The store enforces quota (per-peer message count and
   total bytes) and expiry (TTL).

A v1.0 store has two backends: in-memory (tests) and file
(`~/.netmesh/store/`).

## 10. Relay

A NetMesh node may also be a relay: it forwards envelopes
it can't deliver itself, in exchange for a relay fee
(out of scope for v1.0). The relay chain is recorded in
`Envelope.RelayChain` (v1.0) — a list of peerIds that
have handled the envelope. A relay refuses to forward if
the chain is longer than `MAX_RELAY_HOPS` (default 8).

## 11. Security

### 11.1 Identity

- Every envelope is signed with the sender's ed25519 key.
- Recipients MUST verify the signature.
- A peer with no matching card MUST be treated as
  untrusted (`Policy.AcceptUnknownPeers = false` by
  default).

The signature covers the **canonical form** of the envelope:
every field except the signature itself, with the payload
canonicalised too. The recipient needs no key of its own to
check it — the sender's public key is the hex of the
envelope's own `from`, because a peer id *is* the hash of
the peer's public key.

The check happens in the receive path of every SDK, **before
the decrypt**: the session signs *after* it encrypts, so the
signature covers the ciphertext, and a check made after the
decrypt would be checking the signature against the wrong
bytes. A HELLO is exempt — the sender has not proved its
identity yet, and the HELLO is what proves it.

The shared vector file `test/secure_vectors.json` carries a
signed, encrypted envelope and a tampered copy of it, and all
five SDKs answer the same way: the good one verifies, the
tampered one does not.

### 11.2 Replay protection

- Every envelope has a `ts` timestamp and a UUID `id`.
- Recipients reject envelopes with `ts` more than 5
  minutes in the past or future.
- Envelopes with the same `id` are deduped.

The window is symmetric: an envelope five minutes ahead is
refused just as one five minutes behind is. A clock that runs
fast is as suspicious as one that runs slow. The window is
inclusive: an envelope exactly five minutes old is still
fresh, and one millisecond older is not.

A refusal is an error, not a silent drop. The receiving
session's `recv()` throws, and the caller closes the
connection.

Both rules are enforced by the receive path of every SDK, in
the module named `admission`: the Go's `pkg/admission`, the
TypeScript's `admission`, the Python's `netmesh.admission`,
the Rust's `netmesh::admission` and the Kotlin's
`netmesh.Admission`. The shared vector file
`test/admission_vectors.json` pins their answers to the Go's,
case for case.

The replay cache belongs to the **mesh**, not to the
session. A mesh holds several connections to the same peer —
four by default — and a per-session cache would let a
captured envelope through once per connection: the replay
would be accepted four times over. One cache per mesh catches
it the first time, whichever connection it arrives on.

A peer that reconnects does not get a fresh cache: the mesh's
cache remembers the ids it has already seen, for as long as
the retention window lasts.

### 11.3 Transport security

- `tcp+tls` and `quic` use TLS 1.3 with peer-id
  certificates. The cert's CN is the peerId.
- `file` transport is the operator's responsibility
  (signatures cover the on-disk file).
- `ble` is stub in v1.0; pairing is platform-specific in
  v1.1.

### 11.4 Trust

NetMesh v1.0 doesn't ship a trust/reputation system. The
recommended pattern is to gate each peer with a
`Policy` (allowlist, rate limit, capability list). v1.1
will add an optional `EAS`-style attestation chain.

### 11.5 Capability gating

- A router MAY restrict an envelope type to peers that hold a
  capability.
- The capabilities a peer holds come from its signed Agent
  Card, which the handshake verifies — so they are the peer's
  own claim and nobody else's.
- A peer that holds no capability is refused for the gated
  types.

The rule is deliberately simple: a gated type requires the peer
to hold **at least one** capability. Which capability a type
needs is a deployment decision, and the mesh has no way to know
it.

The gate is **disabled by default**. A gate that is wired up
but not configured refuses nobody: turning it on is the
operator's decision, not a protocol's.

The gate lives with the other admission rules, in the module
named `admission`, and every SDK has it: the Go's
`pkg/admission`, the TypeScript's `admission`, the Python's
`netmesh.admission`, the Rust's `netmesh::admission` and the
Kotlin's `netmesh.Admission`. The mesh path consults it
before it dispatches an envelope.

An envelope addressed to somebody else is not this mesh's to
answer, so the mesh refuses it too — the address is checked
beside the gate, and the two wildcards, `<broadcast>` and
`<router>`, are for everybody.

## 12. Conformance

A v1.0-conformant NetMesh implementation MUST:

- Use ed25519 for identity and signatures.
- Implement the Envelope format from §4.
- Implement the local-bus and at least one of
  tcp+tls / quic / file transports.
- Verify signatures on every received envelope.
- Reject envelopes with stale `ts`, and with a `ts` more than
  five minutes in the future.
- Dedupe received envelopes by their `id`, with a cache that
  spans the whole mesh rather than one session.
- Refuse an envelope that is addressed to another agent.
- Speak the netmesh-native message types from §8.1.

A v1.0-conformant NetMesh implementation SHOULD:

- Implement the multi transport.
- Implement the store.
- Speak A2A and/or MCP profiles if it interoperates with
  A2A / MCP agents.
- Support translation between known app-protocol pairs
  (openai ↔ anthropic, openai ↔ google, anthropic ↔ google,
  openai ↔ langchain, openai ↔ crewai, openai ↔ autogen,
  openai ↔ dspy, openai ↔ a2a) so a sender and receiver do
  not need to share an app-protocol.

## 13. Translation router (substrate behavior)

When a v1.0-conformant router forwards an envelope whose
`appProtocol` is not in the destination peer's HELLO
`protocols` list, the router MAY translate the envelope to
a supported framework before forwarding.

Translation paths defined in v1.0:

| Source     | Targets                              |
|------------|--------------------------------------|
| `openai`   | `anthropic`, `google`, `langchain`,  |
|            | `crewai`, `autogen`, `dspy`, `a2a`   |
| `anthropic`| `openai`, `google`, `langchain`,     |
|            | `crewai`, `autogen`, `dspy`, `a2a`   |
| `google`   | `anthropic`, `openai`                |
| `langchain`| `openai`, `anthropic`                |
| `crewai`   | `openai`                             |
| `autogen`  | `openai`                             |
| `dspy`     | `openai`                             |

The reference translation router is `demo/translation-router`.
It translates request envelopes; responses are forwarded
as-is. The router re-signs envelopes whose payload changed.

## 14. v1.1 extensions

### 14.1 Hyperswarm / HyperDHT transport

A v1.1-conformant transport implementation may use
[Hyperswarm](https://github.com/holepunchto/hyperswarm) for
internet P2P discovery and NAT traversal via UDP. The
Hyperswarm Noise keypair is the **transport identity**;
the NetMesh peerId is the **application identity**, bound
via the verified Agent Card.

The reference implementation pairs `pkg/transport/hyperswarm`
with `scripts/netmesh-hyperswarm.cjs`. The Node sidecar
runs Hyperswarm's DHT; the Go transport drives it via a
local TCP control socket and bridges each Hyperswarm
connection through a local TCP port. Production deployments
replace the Node sidecar with the official `hyperswarm`
package and the same control protocol.

### 14.2 A2A JSON-RPC external surface

A v1.1-conformant agent may expose its skills as an
**A2A v1.0 JSON-RPC** endpoint at `/a2a` and serve its
Agent Card at `/.well-known/agent-card.json` so external
A2A agents can discover and call it.

Implemented methods (using the v1.0 PascalCase names):

- `SendMessage` — start a Task, get a Task object back.
- `GetTask` — fetch Task state by id.
- `ListTasks` — enumerate recent Tasks.
- `CancelTask` — cancel a working Task.

Streaming, push notifications, and gRPC bindings remain
future work.

The bridge package (`pkg/interop/a2a`) includes a
`Bridge.NetMeshInvoker()` that wires A2A's `Invoker` to
a NetMesh envelope send, so JSON-RPC calls land on the
NetMesh substrate (authenticated internally via
signature + replay protection; externally via the
mechanism chosen for that endpoint).

### 14.3 mDNS / DNS-SD discovery

A v1.1-conformant agent may advertise its presence on the
local network using mDNS under service type `_netmesh._tcp`.
The Agent ID (peerId) is advertised in the TXT record so
peers can resolve a service instance back to a NetMesh
identity without trusting the discovery channel — the
Agent Card fetched over NetMesh is the source of truth.

The reference implementation is `pkg/dnssd` — the DNS-SD
responder, the parser and the comparator — and it
intentionally avoids external mDNS libraries to keep the
build hermetic. It implements RFC 6762 and RFC 6763, so it
is suitable for production LAN use, not only for a stub.
`pkg/transport/mdns` additionally browses for peers with
`github.com/grandcat/zeroconf`.

### 14.4 JSONL audit logging

A v1.1-conformant router SHOULD record one JSON line per
envelope check (signature, freshness, replay, quota) via
the `pkg/security.AuditLogger` API. The default
configuration writes to `audit.jsonl` next to the agent's
key file. Records are append-only and safe to parse
line-by-line.

### 14.5 Future work (v1.2+)

- Real QUIC transport (using `quic-go`).
- BLE transport (using `tinygo/bluetooth` or platform API).
- STUN/TURN for NAT-traversal.
- DID/VC/EAS attestation chain.
- Envelope-level streaming (split/reassemble >16 MiB).
- Protobuf / CBOR payload alternatives.
- Capability-based authorization (v0 carried this in the
  Improved NetMesh reference impl; moving into the
  canonical netmesh spec).
- ZK-capability credentials (Groth16 / gnark).

---

## Appendix A — Wire format example

```text
000000a3  # length = 163
7b227479 7065223a2244454c4547415445222c227665 7273696f6e223a22312e30222c226672 6f6d223a22
... (160 bytes of JSON) ...
```

(Actual length depends on payload.)

## Appendix B — Reference implementations

- Go: `pkg/`, `cmd/netmesh/`, `test/`
- TypeScript: planned for v1.0.x

## Appendix C — Acknowledgments

NetMesh is a substrate. It is intentionally orthogonal to
A2A and MCP, and we thank their authors for the parallel
work that made the v1.0 framing possible.
