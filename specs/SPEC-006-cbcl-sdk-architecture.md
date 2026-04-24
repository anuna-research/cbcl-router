---
id: SPEC-006
title: CBCL SDK Architecture
status: draft
version: 0.1.0
audience: architecture, sdk, protocol, integration
created: 2026-04-24
source-protocol: ../../handbook/engineering/usdd-agent-protocol.md
related:
  - ../../cbcl-rs
  - ../
  - ../../elf-slack-bridge
  - ../docs/cbcl-primitives-architecture.md
  - ../docs/diagrams/cbcl-worked-example-movement.mmd
license: CC BY 4.0
---

# SPEC-006: CBCL SDK Architecture

## Information Table

| Field | Value |
| --- | --- |
| Document ID | SPEC-006 |
| Title | CBCL SDK Architecture |
| Status | draft |
| Version | 0.1.0 |
| Date | 2026-04-24 |
| Owners | Anuna Research |
| Primary audience | SDK implementers, protocol maintainers, bridge authors, router operators |
| Existing assets | `../../cbcl-rs`, `../` (`cbcl-lfe-router`), `../../elf-slack-bridge` |
| Source protocol | `../../handbook/engineering/usdd-agent-protocol.md` |

## 1. Purpose

This specification defines how to package the CBCL primitive architecture into reusable SDK components.

The SDK architecture MUST keep the protocol substrate small and reusable:

```text
CBCL signed object
Gordian Envelope encoded as dCBOR
did-crdt identity resolution
replication lanes
iroh native transport
cbcl-lfe-router HTTP/WSS bridge
replaceable dialect packages
application-specific adapters
```

The goal is to make the correct sequence easy to use and hard to violate:

```text
build dialect statement
canonicalize and sign CBCL bytes
wrap signed bytes in Gordian Envelope
encode envelope as dCBOR
publish envelope frame to a replication lane
move frame over router or iroh
open envelope with recipient keys
verify CBCL signer keys
dispatch to dialect runtime
apply local policy
```

This specification is not an implementation plan for one monolithic repository. It is the boundary map for packages, services, interfaces, tests, and migration from the current working repos.

## 2. Existing Context

### 2.1 Current Repositories

`../../cbcl-rs` already provides the protocol kernel:

```text
crates/cbcl-core
crates/cbcl-parser
crates/cbcl-cli
crates/cbcl-wasm
crates/cbcl-ffi
```

`../` (`cbcl-lfe-router`) already provides the BEAM/OTP router:

```text
apps/cbcl_router/src/cbcl-parser.lfe
apps/cbcl_router/src/cbcl-csexp.lfe
apps/cbcl_router/src/cbcl-ingress-handler.lfe
apps/cbcl_router/src/cbcl-agent-ws.lfe
apps/cbcl_router/src/cbcl-dispatcher.lfe
apps/cbcl_router/src/cbcl-agent-registry.lfe
apps/cbcl_router/src/cbcl-storage.lfe
apps/cbcl_router/src/cbcl-auth.lfe
```

`../../elf-slack-bridge` already provides the first integration:

```text
bridge/src/cbcl.ts
bridge/src/router.ts
bridge/src/slack.ts
bridge/src/index.ts
agents/hello-elf/src/main.ts
bridge/vendor/cbcl-wasm
agents/hello-elf/vendor/cbcl-wasm
```

### 2.2 Current Problem

The current working system proves the end-to-end shape, but SDK responsibilities are still mixed:

- The Slack bridge vendors `cbcl-wasm` directly.
- Router HTTP calls are hand-written in `bridge/src/router.ts`.
- CBCL message construction is bridge-local in `bridge/src/cbcl.ts`.
- The router owns service behavior and parser parity, but it is not a reusable client SDK.
- The envelope layer is not yet expressed as a first-class package.
- Identity resolution and replication lanes are architectural concepts, not stable contracts.

This specification turns those implicit boundaries into explicit packages and contracts.

## 3. Scope

### 3.1 In Scope

- Rust crate boundaries for protocol primitives.
- TypeScript package boundaries for bridge and application developers.
- Service boundary for `cbcl-lfe-router`.
- Adapter role for `elf-slack-bridge`.
- Interfaces for:
  - signed CBCL object handling
  - Gordian Envelope and dCBOR frame encoding
  - identity key resolution
  - replication lane publish/subscribe/catch-up
  - router HTTP/WSS client behavior
  - dialect package behavior
- Traceable requirements, contracts, tests, observability, and ADRs.

### 3.2 Out of Scope

- Final cryptographic suite selection.
- Production did-crdt key-management policy.
- Native iroh deployment topology.
- Full router clustering and durable storage.
- Final npm/crates.io publishing governance.
- Full migration implementation for `elf-slack-bridge`.

Out-of-scope topics are represented as requirements or ADRs only where package boundaries must anticipate them.

## 4. Terminology

| Term | Meaning |
| --- | --- |
| CBCL object | The canonical signed semantic statement. This is the meaning-bearing payload. |
| Dialect | A replaceable vocabulary that interprets CBCL objects, such as `hence:task` or `tool/skill`. |
| Gordian Envelope | The privacy/container structure used to wrap signed CBCL bytes. |
| dCBOR | Deterministic CBOR profile used to produce stable envelope bytes. |
| Envelope frame | Opaque dCBOR bytes plus routing metadata, digest, and optional hints. |
| Replication lane | Named publication and catch-up scope; first-reader term for topic/partition. |
| Router bridge | `cbcl-lfe-router`, an HTTP/WSS adapter into the same frame/lane model. |
| Native transport | iroh-based peer-to-peer movement of envelope frames. |
| Identity resolver | Interface that resolves recipient keys and signer verification keys. |

## 5. Synthetic Users

### User A: Protocol Maintainer

Role: Maintains `cbcl-rs` and protocol invariants.

Goals:

- Preserve parser/canonicalization correctness.
- Keep semantic signing rules stable.
- Prevent transport or app concerns from leaking into CBCL core.

Constraints:

- Must support Rust, WASM, FFI, and test vectors.
- Must preserve compatibility with Lean-derived vectors.

### User B: Integration Developer

Role: Builds bridges such as Slack, webhooks, browser producers, or CLI tools.

Goals:

- Build, sign, wrap, and publish a message without learning all internals.
- Receive receipts and replies through router or lane clients.
- Avoid custom HTTP/router glue in each integration.

Constraints:

- Often works in TypeScript.
- Needs a short happy path and stable error messages.

### User C: Dialect Author

Role: Defines a domain vocabulary such as `hence:task`, `tool/skill`, policy, or workflow.

Goals:

- Provide typed builders and validators.
- Reuse CBCL core without controlling transport.
- Ship test vectors and examples.

Constraints:

- Must not redefine core CBCL performatives.
- Must stay within parser and expansion limits.

### User D: Router Operator

Role: Runs `cbcl-lfe-router` for HTTP/WSS participants.

Goals:

- Authenticate producers and subscribers.
- Relay opaque envelope frames where possible.
- Verify plaintext only when authorized.
- Emit receipts, logs, and metrics.

Constraints:

- Must not become global coordinator.
- Must preserve privacy boundaries.

## 6. Happy Paths

### Happy Path HP-001: Slack Slash Command to Agent Reply

Preconditions:

- Slack bridge has a bearer credential for the router.
- Hello agent is connected over WSS and registered for `elf:hello`.
- TypeScript SDK has access to CBCL WASM bindings.

Steps:

1. Slack sends `/elf hello bob` to `elf-slack-bridge`.
2. Slack adapter verifies Slack HMAC.
3. Dialect builder creates a CBCL ask for `elf:hello`.
4. CBCL core canonicalizes and signs the message.
5. Envelope package wraps signed CBCL bytes in Gordian Envelope encoded as dCBOR.
6. Router client posts the envelope frame to `/ingress/v1/messages`.
7. Router authenticates producer and accepts the frame.
8. Router dispatches to the WSS agent or relays according to configured mode.
9. Agent replies with a signed CBCL object.
10. Bridge receives or polls receipt result and posts Slack response.

Postconditions:

- Slack receives `hello, bob!`.
- Router receipt links request, lane, digest, and reply.
- No Slack-specific code exists in CBCL core, envelope, identity, lane, or router packages.

Failure modes:

- Slack HMAC fails: adapter rejects before CBCL construction.
- CBCL validation fails: SDK returns typed validation error.
- Envelope encoding fails: SDK returns deterministic encoding error.
- Router returns 401: router client surfaces authentication error.
- Agent unavailable: router receipt records accepted-but-undispatched or timeout state.

### Happy Path HP-002: Native Peer Publish

Preconditions:

- Publisher and subscriber share a lane.
- did-crdt resolver can resolve recipient and signer keys.
- Native iroh transport is configured.

Steps:

1. Publisher creates a dialect statement.
2. CBCL core canonicalizes and signs it.
3. Envelope package wraps and encrypts signed bytes.
4. Lane transport publishes the frame over iroh.
5. Subscriber receives frame from lane.
6. Subscriber opens envelope using recipient key.
7. Subscriber verifies CBCL signer key.
8. Subscriber dispatches to dialect runtime.

Postconditions:

- Publisher and subscriber converge on the same envelope frame digest.
- Each subscriber applies local policy independently.

Failure modes:

- Recipient key unavailable: frame remains opaque.
- Signer key revoked: frame is retained but rejected for semantic use.
- Dialect unavailable: frame remains stored but undispatched.

## 7. Architecture Overview

### 7.1 Layered Package Model

```text
Applications and adapters
  elf-slack-bridge
  browser/webhook bridges
  agent runtimes
  hence runtime

High-level SDKs
  cbcl-sdk
  @cbcl/sdk

Dialect packages
  cbcl-dialect-hence-task
  cbcl-dialect-tool-skill
  cbcl-dialect-policy

Client and transport packages
  cbcl-router-client
  @cbcl/router-client
  cbcl-iroh

Primitive packages
  cbcl-core
  cbcl-parser
  cbcl-envelope
  cbcl-identity
  cbcl-identity-did-crdt
  cbcl-lane

External protocol dependencies
  bc-envelope-rust
  dCBOR
  did-crdt
  iroh
```

### 7.2 Dependency Rule

Dependencies MUST point inward:

```text
apps -> sdk -> dialects/client/transports -> primitives -> external protocol dependencies
```

The following dependencies are prohibited:

- `cbcl-core` depending on router, iroh, Slack, HTTP, WSS, or did-crdt implementation code.
- `cbcl-envelope` depending on dialect packages.
- `cbcl-lane` depending on iroh or router implementations.
- `cbcl-lfe-router` becoming a required dependency of native iroh users.
- Dialect packages importing Slack or router-specific code.

### 7.3 Component Map

| Component | Package | Responsibility |
| --- | --- | --- |
| CBCL kernel | `cbcl-core`, `cbcl-parser` | Types, parsing, canonicalization, signatures, bounds, dialect verification. |
| Envelope | `cbcl-envelope` | Gordian Envelope construction, dCBOR encoding, encryption, elision, frame digest. |
| Identity | `cbcl-identity`, `cbcl-identity-did-crdt` | Key resolution interfaces and did-crdt implementation. |
| Lane model | `cbcl-lane` | Lane IDs, cursors, receipts, frame metadata, transport-neutral contracts. |
| Router client | `cbcl-router-client`, `@cbcl/router-client` | HTTP/WSS protocol for `cbcl-lfe-router`. |
| Native transport | `cbcl-iroh` | iroh mapping for lane publish, subscribe, blobs, and catch-up. |
| SDK facade | `cbcl-sdk`, `@cbcl/sdk` | One-call composition of build, sign, wrap, publish, receive, open, verify, dispatch. |
| Dialects | `cbcl-dialect-*`, `@cbcl/dialect-*` | Domain builders, validators, typed events, test vectors. |
| Router service | `cbcl-lfe-router` | HTTP/WSS bridge, auth, receipts, optional verify path, storage, fan-out. |
| Slack adapter | `@cbcl/slack-adapter`, `elf-slack-bridge` | Slack HMAC, command mapping, response formatting. |

## 8. Functional Requirements

REQ-001: Protocol Kernel Packaging

The system SHALL keep CBCL parsing, canonicalization, bounds verification, core preservation, and signature verification in protocol-kernel packages FOR Rust, WASM, and FFI consumers WITH no dependency on transport, router, application, or dialect-runtime packages.

Trace:
- CON-001
- TEST-001
- OBS-001

REQ-002: Gordian Envelope Packaging

The system SHALL provide an envelope package that wraps signed canonical CBCL bytes in Gordian Envelope encoded as dCBOR WITH deterministic frame bytes, frame digest access, encryption metadata, elision support, and opaque relay compatibility.

Trace:
- CON-002
- TEST-002
- OBS-002

REQ-003: Identity Resolver Abstraction

The system SHALL define an identity resolver interface for recipient encryption keys and signer verification keys WITH a did-crdt implementation provided as an adapter rather than a dependency of CBCL core.

Trace:
- CON-003
- TEST-003
- OBS-003

REQ-004: Replication Lane Abstraction

The system SHALL define transport-neutral replication lane types for lane IDs, cursors, frame metadata, receipts, and catch-up ranges WITH implementations able to use router WSS/HTTP or iroh without changing CBCL or dialect packages.

Trace:
- CON-004
- TEST-004
- OBS-004

REQ-005: Router Client SDK

The system SHALL provide Rust and TypeScript router client packages for `/ingress/v1/messages`, receipt retrieval, WSS subscription, agent registration, and catch-up WITH typed errors and retry-safe request identifiers.

Trace:
- CON-005
- TEST-005
- OBS-005

REQ-006: Native iroh Transport

The system SHALL provide a native iroh transport package that maps replication lanes to iroh topics and moves opaque envelope frames and blob references WITHOUT interpreting CBCL or dialect semantics.

Trace:
- CON-004
- TEST-006
- OBS-006

REQ-007: High-Level SDK Facade

The system SHALL provide high-level Rust and TypeScript SDK facades that compose dialect builders, CBCL signing, Gordian Envelope wrapping, identity resolution, and lane publishing WITH lower-level escape hatches for advanced consumers.

Trace:
- CON-001
- CON-002
- CON-003
- CON-004
- CON-005
- TEST-007

REQ-008: Dialect Package Boundary

The system SHALL package each dialect as an independent builder, validator, dispatcher, and test-vector bundle WITHOUT owning transport, envelope, identity implementation, or router behavior.

Trace:
- CON-006
- TEST-008

REQ-009: Router Service Boundary

`cbcl-lfe-router` SHALL remain an optional HTTP/WSS bridge service that can relay opaque envelope frames and verify plaintext only when authorized WITHOUT becoming the required coordinator for native transports.

Trace:
- CON-005
- TEST-005
- OBS-005

REQ-010: Slack Bridge Migration

`elf-slack-bridge` SHALL migrate bridge-local CBCL and router code into reusable TypeScript SDK packages WHILE retaining only Slack-specific HMAC verification, command mapping, and Slack response behavior in the bridge application.

Trace:
- CON-007
- TEST-009

REQ-011: Versioned Frame Profile

The system SHALL define a versioned frame profile that records envelope profile, dCBOR encoding profile, CBCL profile, lane ID, key epoch, digest, and optional routing hints WITH backward-compatible parsing rules.

Trace:
- CON-002
- CON-008
- TEST-010
- OBS-002

REQ-012: Cross-Language Conformance

The system SHALL maintain cross-language conformance vectors for Rust, WASM, TypeScript, LFE, and FFI consumers WITH deterministic CBCL canonical bytes and deterministic envelope frame bytes.

Trace:
- TEST-011
- OBS-001
- OBS-002

## 9. Non-Functional Requirements

NFR-001: Deterministic Encoding

Envelope frame bytes SHALL be deterministic for identical envelope content, encoding profile, and key material UNDER Rust and TypeScript/WASM implementations WITH byte-for-byte equality in conformance tests.

Trace:
- REQ-002
- REQ-012
- TEST-002
- TEST-011
- OBS-002

NFR-002: Parser Safety

CBCL parsing and dialect expansion SHALL enforce declared resource bounds UNDER adversarial input WITH no unbounded recursion, no core performative redefinition, and no accepted malformed messages.

Trace:
- REQ-001
- TEST-001
- TEST-012
- OBS-001

NFR-003: Opaque Relay Privacy

Router and lane transports SHALL relay encrypted envelope frames WITHOUT requiring plaintext access UNDER normal bridge operation WITH no plaintext CBCL content written to router logs unless explicit authorized verification mode is enabled.

Trace:
- REQ-002
- REQ-009
- TEST-005
- OBS-007

NFR-004: Cross-Language SDK Usability

The TypeScript SDK SHALL allow a bridge developer to build, wrap, publish, and await a receipt for a basic dialect message in no more than 20 lines of application code UNDER the default router path WITH documented error handling.

Trace:
- REQ-007
- REQ-010
- TEST-007
- TEST-009

NFR-005: Modular Dependency Size

Primitive packages SHALL be usable independently UNDER Rust builds WITH no dependency on iroh, router client, Slack, or did-crdt implementation unless the corresponding feature flag or adapter crate is enabled.

Trace:
- REQ-001
- REQ-003
- REQ-004
- TEST-013

NFR-006: Observability

SDK clients and router service SHALL expose frame digest, lane ID, profile version, operation result, and error class as structured observability fields UNDER publish, receive, open, verify, and dispatch operations.

Trace:
- OBS-001
- OBS-002
- OBS-004
- OBS-005

## 10. Contract Specifications

CON-001: Signed CBCL Object

Interface: `SignedCbclObject`

Purpose:

Represents signed canonical CBCL bytes plus parse metadata.

Shape:

```rust
pub struct SignedCbclObject {
    pub canonical_bytes: Vec<u8>,
    pub digest: Digest,
    pub signer: Did,
    pub signature: Signature,
    pub dialect: Option<DialectId>,
    pub performative: Performative,
}
```

Pre-conditions:

- `canonical_bytes` were produced by `cbcl-parser`.
- Resource limits were enforced before signing.
- Signature covers exact canonical bytes.

Post-conditions:

- `digest` is stable for identical canonical bytes.
- `dialect` and `performative` are derivable without dialect execution.

Error model:

- `ParseError`
- `CanonicalizationError`
- `LimitError`
- `SignatureError`
- `DialectVerificationError`

Implements:
- REQ-001
- REQ-007

Verified by:
- TEST-001
- TEST-011

CON-002: Envelope Frame

Interface: `EnvelopeFrame`

Purpose:

Carries signed CBCL bytes inside a Gordian Envelope encoded as dCBOR.

Shape:

```rust
pub struct EnvelopeFrame {
    pub profile: FrameProfile,
    pub lane: LaneId,
    pub epoch: KeyEpoch,
    pub digest: Digest,
    pub dcbor_bytes: Vec<u8>,
    pub routing_hints: RoutingHints,
}
```

Pre-conditions:

- Payload is a `SignedCbclObject` or a supported elided/encrypted representation of one.
- dCBOR profile version is declared.
- Encryption recipients are resolved before encryption where required.

Post-conditions:

- `dcbor_bytes` are deterministic for the same frame content.
- `digest` binds to the envelope frame.
- Frame can be relayed without plaintext access.

Error model:

- `EnvelopeConstructionError`
- `DcborEncodingError`
- `EncryptionError`
- `ElisionError`
- `UnsupportedFrameProfile`

Implements:
- REQ-002
- REQ-011

Verified by:
- TEST-002
- TEST-010
- TEST-011

CON-003: Identity Resolver

Interface: `IdentityResolver`

Purpose:

Resolves recipient encryption keys and signer verification keys.

Shape:

```rust
pub trait IdentityResolver {
    fn recipient_keys(
        &self,
        lane: &LaneId,
        epoch: KeyEpoch,
    ) -> Result<Vec<EncryptionKey>, IdentityError>;

    fn signer_key(
        &self,
        signer: &Did,
        at: VerificationTime,
    ) -> Result<VerificationKey, IdentityError>;
}
```

Pre-conditions:

- Resolver has access to current or historical identity state.
- Caller provides lane and epoch for recipient resolution.
- Caller provides signer DID and verification time/cursor for signer resolution.

Post-conditions:

- Revoked or deactivated keys are not returned as current keys.
- Resolver errors distinguish unavailable, revoked, deactivated, and unsupported identities.

Error model:

- `IdentityUnavailable`
- `KeyRevoked`
- `KeyDeactivated`
- `UnsupportedDidMethod`
- `ResolutionTimeout`

Implements:
- REQ-003

Verified by:
- TEST-003

CON-004: Lane Transport

Interface: `LaneTransport`

Purpose:

Publishes, subscribes, and catches up opaque envelope frames.

Shape:

```rust
pub trait LaneTransport {
    async fn publish(&self, frame: EnvelopeFrame) -> Result<Receipt, LaneError>;
    async fn subscribe(&self, lane: LaneId) -> Result<FrameStream, LaneError>;
    async fn catch_up(&self, lane: LaneId, since: Cursor) -> Result<Vec<EnvelopeFrame>, LaneError>;
}
```

Pre-conditions:

- Frame has a declared lane ID.
- Frame profile is supported by the transport implementation.
- Caller is authorized for the lane.

Post-conditions:

- Accepted frames produce receipts bound to lane, digest, and cursor.
- Duplicate frame publishes are idempotent by digest.
- Transport does not interpret CBCL payload.

Error model:

- `UnauthorizedLane`
- `UnsupportedFrameProfile`
- `CursorExpired`
- `TransportUnavailable`
- `DuplicateAccepted`

Implements:
- REQ-004
- REQ-006

Verified by:
- TEST-004
- TEST-006

CON-005: Router Client

Interface: `RouterClient`

Purpose:

Provides typed access to `cbcl-lfe-router` HTTP/WSS APIs.

Shape:

```typescript
interface RouterClient {
  publish(frame: EnvelopeFrame): Promise<Receipt>;
  getReceipt(id: ReceiptId): Promise<ReceiptState>;
  subscribe(lane: LaneId, since?: Cursor): AsyncIterable<EnvelopeFrame>;
  registerAgent(registration: AgentRegistration): Promise<AgentSession>;
}
```

Pre-conditions:

- Bearer/JWT/DID authentication is configured.
- Router endpoint profile is supported.
- Frame profile is supported by router.

Post-conditions:

- Publish returns accepted receipt or typed failure.
- Subscription yields opaque frames or authorized plaintext events, according to policy.
- Agent sessions reconnect or fail with typed close reasons.

Error model:

- `RouterAuthError`
- `RouterUnavailable`
- `ReceiptNotFound`
- `UnsupportedFrameProfile`
- `SubscriptionClosed`
- `DispatchTimeout`

Implements:
- REQ-005
- REQ-009

Verified by:
- TEST-005

CON-006: Dialect Package

Interface: `DialectPackage`

Purpose:

Provides typed builders, validators, and dispatch hooks for one dialect.

Shape:

```rust
pub trait DialectPackage {
    fn dialect_id(&self) -> DialectId;
    fn build(&self, input: DialectInput) -> Result<CbclMessage, DialectError>;
    fn validate(&self, object: &SignedCbclObject) -> Result<DialectEvent, DialectError>;
    fn dispatch(&self, event: DialectEvent, ctx: DispatchContext) -> Result<(), DialectError>;
}
```

Pre-conditions:

- Dialect definition passes CBCL dialect verification.
- Builders produce CBCL messages within declared bounds.

Post-conditions:

- Dialect package does not perform transport I/O.
- Dialect validation is deterministic.

Error model:

- `DialectShapeError`
- `UnsupportedPerformative`
- `BoundsExceeded`
- `DispatchRejected`

Implements:
- REQ-008

Verified by:
- TEST-008

CON-007: Slack Adapter

Interface: `SlackAdapter`

Purpose:

Maps Slack requests to SDK publish calls and SDK replies to Slack responses.

Shape:

```typescript
interface SlackAdapter {
  verifyRequest(req: SlackRequest): Promise<VerifiedSlackRequest>;
  toDialectInput(req: VerifiedSlackRequest): Promise<DialectInput>;
  respond(req: VerifiedSlackRequest, result: ReceiptState): Promise<void>;
}
```

Pre-conditions:

- Slack signing secret is configured.
- Dialect mapping is registered.

Post-conditions:

- Invalid Slack signatures do not enter CBCL construction.
- Slack-specific code does not enter protocol packages.

Error model:

- `SlackSignatureError`
- `SlackCommandUnsupported`
- `SlackResponseError`

Implements:
- REQ-010

Verified by:
- TEST-009

CON-008: Frame Profile

Interface: `FrameProfile`

Purpose:

Versioned profile binding envelope, dCBOR, CBCL, and lane metadata.

Shape:

```rust
pub struct FrameProfile {
    pub profile_id: String,
    pub profile_version: Semver,
    pub envelope_profile: String,
    pub dcbor_profile: String,
    pub cbcl_profile: String,
}
```

Pre-conditions:

- Profile ID is recognized by encoder/decoder.
- Unknown profile versions are rejected or negotiated.

Post-conditions:

- Receipts and logs record profile ID and version.
- Cross-language vectors pin profile behavior.

Error model:

- `UnsupportedProfile`
- `ProfileMismatch`
- `DowngradeRejected`

Implements:
- REQ-011

Verified by:
- TEST-010
- TEST-011

## 11. Architecture Decisions

ADR-001: Layered SDK Instead of Monolithic SDK

Status: proposed

Context:

The architecture combines parser safety, deterministic envelopes, identity resolution, lane replication, router bridge APIs, native transports, dialect semantics, and application adapters. A monolithic SDK would be easy to demo but hard to audit and hard to reuse across Rust, TypeScript, router, and native iroh paths.

Decision:

Package the SDK as layered primitives plus a high-level facade. The facade composes lower packages but MUST NOT contain unique protocol logic.

Alternatives considered:

- Single `cbcl-sdk` crate/package containing all behavior.
- Router-centered SDK where all clients depend on `cbcl-lfe-router`.
- App-centered SDK grown out of `elf-slack-bridge`.

Consequences:

- More packages to manage.
- Clearer test boundaries.
- Native iroh users do not depend on router.
- Slack bridge migration becomes extraction of reusable packages, not a forked app SDK.

Trace:
- REQ-001
- REQ-007
- REQ-009

ADR-002: Gordian Envelope Encoded as dCBOR for Transport Wrapper

Status: proposed

Context:

Generic CBOR allows multiple encodings for the same semantic data. The architecture needs stable frame bytes for digests, receipts, replication, and cross-language conformance. It also needs a privacy structure with encryption, elision, and progressive disclosure rather than a custom ad hoc map.

Decision:

Use Gordian Envelope as the wrapper structure and dCBOR as the deterministic encoding profile for envelope frames.

Alternatives considered:

- Custom CBOR map.
- Raw encrypted CBCL bytes.
- JSON envelope.
- Signing dCBOR as the semantic object.

Consequences:

- Adds dependency on Blockchain Commons envelope/dCBOR ecosystem.
- Avoids inventing envelope semantics.
- Preserves CBCL as the signed semantic object.
- Provides deterministic frame bytes for receipts and lane deduplication.

Trace:
- REQ-002
- REQ-011
- NFR-001

ADR-003: Identity Resolver Interface With did-crdt Adapter

Status: proposed

Context:

did-crdt is the intended identity primitive, but CBCL core should remain usable in tests, local deployments, `did:key` scenarios, and future identity methods.

Decision:

Define `IdentityResolver` in a generic package and provide did-crdt as a concrete adapter.

Alternatives considered:

- Hard-code did-crdt into CBCL core.
- Leave identity entirely to applications.
- Put identity only in router.

Consequences:

- Slightly more wiring for applications.
- Clear separation between signer verification and recipient decryption.
- Router and native iroh paths can share the same identity contract.

Trace:
- REQ-003
- CON-003

ADR-004: Replication Lanes Are Transport-Neutral

Status: proposed

Context:

The same object model must work over HTTP/WSS router, iroh gossip, tests, and future durable storage. If lane semantics are tied directly to iroh topics or router endpoints, app code will diverge.

Decision:

Define `cbcl-lane` as a transport-neutral model. Implement router and iroh as lane transports.

Alternatives considered:

- Use iroh topic as the primary abstraction.
- Use router partition as the primary abstraction.
- Treat lanes as dialect-level subject IDs.

Consequences:

- Clear distinction between replication scope and semantic thread.
- Test transports can exercise lane behavior without network dependencies.
- Additional mapping layer required for router and iroh.

Trace:
- REQ-004
- REQ-006

ADR-005: TypeScript SDK Uses WASM-Backed CBCL Initially

Status: proposed

Context:

`elf-slack-bridge` already vendors `cbcl-wasm`. Reimplementing the parser in TypeScript would create parser differential risk.

Decision:

The initial TypeScript SDK MUST call the Rust/WASM parser and canonicalizer for CBCL operations.

Alternatives considered:

- Native TypeScript parser.
- HTTP call to router for canonicalization.
- LFE parser via service.

Consequences:

- Build and packaging complexity around WASM.
- Parser source of truth remains Rust/Lean-aligned.
- Bridge apps can run without synchronous router canonicalization calls.

Trace:
- REQ-007
- REQ-010
- REQ-012

ADR-006: Router Remains Bridge Service, Not Coordinator

Status: proposed

Context:

`cbcl-lfe-router` is valuable for HTTP-only and WSS participants, but native peers should be able to exchange the same envelope frames over iroh without routing through the BEAM service.

Decision:

The router is an optional bridge and verifier path. It MUST NOT become the semantic coordinator, global reasoner, or required transport for all SDK users.

Alternatives considered:

- Router as central coordinator.
- Router as mandatory storage layer.
- Router as dialect runtime.

Consequences:

- Applications must handle local policy and dialect interpretation.
- Router implementation can stay focused on auth, receipt, relay, catch-up, and optional verification.
- Native and bridge paths converge on envelope frame semantics.

Trace:
- REQ-005
- REQ-009

ADR-007: Ship Router Path Before Native iroh SDK

Status: proposed

Context:

The router path exists today and powers `elf-slack-bridge`. The native iroh path is architecturally important but introduces more deployment and key-management complexity.

Decision:

Phase 1 packages should stabilize the router path, envelope profile, identity interface, and TypeScript SDK. Native iroh transport follows after frame/lane contracts stabilize.

Alternatives considered:

- Build iroh transport first.
- Build all packages concurrently.
- Block SDK release until did-crdt and iroh are production-ready.

Consequences:

- Faster extraction from existing working systems.
- Lower initial scope.
- Requires contract discipline so router-first choices do not prevent native transport later.

Trace:
- REQ-005
- REQ-006
- REQ-010

## 12. Purity Boundary Map

### Pure Core

- `cbcl-core`: message types, canonical serialization, signatures, digest computation.
- `cbcl-parser`: parsing, validation, dialect verification, resource-bound checks.
- `cbcl-envelope`: deterministic envelope construction from explicit inputs; dCBOR encode/decode; digest computation.
- `cbcl-lane`: lane IDs, cursors, receipts, metadata transformations.
- Dialect builders and validators: deterministic CBCL message construction and validation.

### Effectful Shell

- `cbcl-identity-did-crdt`: reads DID CRDT state, resolves keys.
- `cbcl-router-client`: HTTP and WSS I/O.
- `cbcl-iroh`: peer discovery, gossip, streams, blobs.
- `cbcl-lfe-router`: HTTP/WSS server, auth, storage, dispatch, fan-out.
- `@cbcl/slack-adapter`: Slack HMAC verification and Slack API calls.
- Application runtimes: local policy, side effects, agent actions.

### Boundary Contracts

| Type | Direction |
| --- | --- |
| `SignedCbclObject` | Pure core to envelope, dialect runtime, verifier |
| `EnvelopeFrame` | Envelope core to lane transport and router |
| `IdentityResolver` | Effectful identity shell into envelope/verifier operations |
| `Receipt` | Lane transport/router to applications |
| `DialectEvent` | Dialect validator to application runtime |

### Dependency Rule

Dependencies point inward:

```text
effectful shell -> pure core
pure core -/-> effectful shell
```

### Enforcement

- Rust crates use feature flags to avoid accidental transport dependencies.
- TypeScript packages enforce dependency direction through workspace boundaries.
- Architecture tests check forbidden imports.
- CI runs conformance vectors across Rust, WASM, TypeScript, and LFE where applicable.

## 13. Test Specifications

TEST-001: CBCL Kernel Conformance

Verifies:
- REQ-001
- NFR-002

Method:

- Run existing Lean-derived test vectors against `cbcl-core`, `cbcl-parser`, WASM bindings, and LFE parser.
- Assert parse, reject, canonicalization, and resource-bound behavior.

Acceptance criteria:

- 100% vector pass rate for required profile.
- No accepted malformed messages.
- Canonical bytes match reference.

TEST-002: Envelope Determinism

Verifies:
- REQ-002
- NFR-001

Method:

- Build identical Gordian Envelope frames in Rust and TypeScript/WASM.
- dCBOR encode both.
- Compare bytes and digests.

Acceptance criteria:

- Byte-for-byte equality for all deterministic vectors.
- Digest equality for identical frames.
- Profile mismatch errors for incompatible versions.

TEST-003: Identity Resolver Behavior

Verifies:
- REQ-003

Method:

- Use fixture DID documents and did-crdt histories.
- Resolve current, historical, revoked, rotated, and deactivated keys.

Acceptance criteria:

- Current keys resolve.
- Revoked/deactivated keys are rejected with typed errors.
- Historical verification is cursor/time aware.

TEST-004: Lane Transport Contract

Verifies:
- REQ-004

Method:

- Run the same lane contract suite against in-memory, router, and future iroh transports.
- Publish duplicate frames, catch up from cursors, subscribe to lanes.

Acceptance criteria:

- Accepted frames produce lane/digest/cursor receipts.
- Duplicate frames are idempotent.
- Catch-up returns deterministic order according to cursor semantics.

TEST-005: Router Client Integration

Verifies:
- REQ-005
- REQ-009
- NFR-003

Method:

- Start local `cbcl-lfe-router`.
- Publish envelope frame.
- Subscribe over WSS.
- Retrieve receipt.
- Exercise auth failures and unsupported frame profiles.

Acceptance criteria:

- Client surfaces typed success and failure states.
- Router can relay opaque frames without plaintext.
- Authorized verify path is explicit and auditable.

TEST-006: iroh Transport Contract

Verifies:
- REQ-006

Method:

- Run lane contract suite against local iroh peers.
- Publish and subscribe to the same lane.
- Verify opaque frames are delivered unchanged.

Acceptance criteria:

- Frame bytes received equal frame bytes published.
- Transport does not require CBCL parsing.
- Blob references roundtrip where present.

TEST-007: SDK Facade Happy Path

Verifies:
- REQ-007
- NFR-004

Method:

- Use high-level SDK to build, sign, wrap, publish, receive, open, verify, and dispatch a basic dialect event.

Acceptance criteria:

- Happy path requires no manual canonicalization or envelope assembly.
- Advanced users can access lower-level components.
- Errors preserve underlying error class.

TEST-008: Dialect Package Contract

Verifies:
- REQ-008

Method:

- Run dialect-specific builders and validators against valid and invalid examples.
- Verify no transport imports.

Acceptance criteria:

- Builders produce bounded CBCL messages.
- Validators reject wrong dialect/performative shapes.
- Package has test vectors and README.

TEST-009: Slack Bridge Migration

Verifies:
- REQ-010

Method:

- Replace bridge-local CBCL and router glue with `@cbcl/sdk`, `@cbcl/router-client`, and `@cbcl/slack-adapter`.
- Run slash command integration test.

Acceptance criteria:

- Slack app behavior remains unchanged.
- `bridge/src/cbcl.ts` and `bridge/src/router.ts` are deleted or reduced to thin compatibility wrappers.
- Slack-specific code is not imported by generic SDK packages.

TEST-010: Frame Profile Compatibility

Verifies:
- REQ-011

Method:

- Decode supported, unsupported, older, and newer profile frames.
- Attempt downgrade and mismatch cases.

Acceptance criteria:

- Supported profile decodes.
- Unsupported profile rejects clearly.
- Downgrade is rejected unless explicitly configured.

TEST-011: Cross-Language Conformance

Verifies:
- REQ-012
- NFR-001

Method:

- Maintain a shared vector suite containing CBCL source, canonical CBCL bytes, envelope profile, dCBOR frame bytes, and expected digests.
- Run from Rust, WASM, TypeScript, and LFE where applicable.

Acceptance criteria:

- All implementations produce expected bytes and digests.
- Failure diffs identify exact layer: CBCL, envelope, dCBOR, identity, or lane.

TEST-012: Fuzzing and Robustness

Verifies:
- NFR-002

Method:

- Fuzz CBCL parser, dCBOR/envelope decoder, and router frame ingestion.

Acceptance criteria:

- No crashes, hangs, panics, or unbounded memory growth.
- Malformed frames produce typed errors.

TEST-013: Dependency Boundary Test

Verifies:
- NFR-005

Method:

- Run cargo feature matrix and TypeScript import-boundary checks.

Acceptance criteria:

- Primitive packages build without router, iroh, Slack, or did-crdt adapter dependencies.
- Forbidden import checks pass.

## 14. Observability Specifications

OBS-001: CBCL Kernel Events

Signals:

- `cbcl_parse_total{result, profile}`
- `cbcl_canonicalize_total{result, profile}`
- `cbcl_verify_total{result, error_class}`

Traces:
- REQ-001
- NFR-002

OBS-002: Envelope Events

Signals:

- `cbcl_envelope_encode_total{result, profile}`
- `cbcl_envelope_decode_total{result, profile}`
- `cbcl_envelope_digest_mismatch_total{profile}`

Fields:

- `frame_digest`
- `envelope_profile`
- `dcbor_profile`
- `lane_id`
- `key_epoch`

Traces:
- REQ-002
- REQ-011
- NFR-001

OBS-003: Identity Resolution Events

Signals:

- `cbcl_identity_resolve_total{purpose, result, method}`
- `cbcl_identity_key_rejected_total{reason}`

Traces:
- REQ-003

OBS-004: Lane Events

Signals:

- `cbcl_lane_publish_total{transport, result}`
- `cbcl_lane_subscribe_total{transport, result}`
- `cbcl_lane_catchup_total{transport, result}`

Fields:

- `lane_id`
- `cursor`
- `frame_digest`

Traces:
- REQ-004
- REQ-006

OBS-005: Router Client Events

Signals:

- `cbcl_router_publish_total{result}`
- `cbcl_router_receipt_poll_total{result}`
- `cbcl_router_wss_session_total{result}`

Fields:

- `router_url_hash`
- `receipt_id`
- `lane_id`
- `frame_digest`
- `error_class`

Traces:
- REQ-005
- REQ-009

OBS-006: SDK Facade Events

Signals:

- `cbcl_sdk_publish_total{language, result}`
- `cbcl_sdk_receive_total{language, result}`
- `cbcl_sdk_dispatch_total{dialect, result}`

Traces:
- REQ-007
- REQ-008

OBS-007: Privacy Boundary Events

Signals:

- `cbcl_plaintext_access_total{component, reason, result}`
- `cbcl_opaque_relay_total{component, result}`

Requirement:

Plaintext access events MUST include component and reason. They MUST NOT include plaintext CBCL content.

Traces:
- NFR-003
- REQ-009

## 15. Implementation Plan

### Phase 0: Specification Approval

Tasks:

- Review this spec with protocol, router, and bridge maintainers.
- Resolve open questions on package names and initial frame profile.
- Confirm external dependency posture for Gordian Envelope and dCBOR.

Exit criteria:

- ADR-001 through ADR-007 accepted or amended.
- REQ/NFR/CON/TEST traceability reviewed.

### Phase 1: Extract Router Path SDK

Tasks:

- Add `cbcl-router-client` Rust crate or TypeScript package first, depending on migration priority.
- Add `@cbcl/router-client`.
- Add `@cbcl/core` wrapper over existing `cbcl-wasm`.
- Replace `elf-slack-bridge/bridge/src/router.ts` with `@cbcl/router-client`.

Exit criteria:

- Slack slash command still works.
- Router client integration tests pass.
- Bridge-local router glue is removed or reduced to compatibility wrapper.

### Phase 2: Envelope Profile

Tasks:

- Add `cbcl-envelope`.
- Integrate Gordian Envelope and dCBOR.
- Define `FrameProfile`.
- Add deterministic envelope vectors.

Exit criteria:

- TEST-002 and TEST-010 pass in Rust.
- TypeScript/WASM conformance path identified.

### Phase 3: Identity and Lane Contracts

Tasks:

- Add `cbcl-identity` traits.
- Add did-crdt adapter crate/package.
- Add `cbcl-lane` with in-memory test transport.
- Update router client to implement lane transport.

Exit criteria:

- TEST-003 and TEST-004 pass.
- Router path uses lane concepts rather than bespoke receipt-only flow.

### Phase 4: TypeScript SDK Facade and Slack Migration

Tasks:

- Add `@cbcl/sdk`.
- Add `@cbcl/slack-adapter`.
- Migrate `elf-slack-bridge` to SDK packages.

Exit criteria:

- TEST-007 and TEST-009 pass.
- README quick starts exist for all TypeScript packages.

### Phase 5: Native iroh Transport

Tasks:

- Add `cbcl-iroh`.
- Map lanes to iroh topics.
- Run lane contract tests against local iroh peers.

Exit criteria:

- TEST-006 passes.
- Native and router paths exchange the same envelope frame vectors.

## 16. Package Layout Proposal

### Rust Workspace

```text
../../cbcl-rs/
  crates/
    cbcl-core/
    cbcl-parser/
    cbcl-envelope/
    cbcl-identity/
    cbcl-identity-did-crdt/
    cbcl-lane/
    cbcl-router-client/
    cbcl-iroh/
    cbcl-sdk/
    cbcl-wasm/
    cbcl-ffi/
    cbcl-cli/
```

### TypeScript Workspace

Location is open. Candidates:

- `../../cbcl-ts`
- `../../cbcl-rs/js`
- `../../elf-slack-bridge/packages`

Recommended long-term package set:

```text
@cbcl/core
@cbcl/envelope
@cbcl/router-client
@cbcl/sdk
@cbcl/slack-adapter
@cbcl/dialect-hence-task
@cbcl/dialect-tool-skill
```

Recommendation:

Start extraction in `../../elf-slack-bridge/packages` only if speed matters. Move to a dedicated workspace before publishing publicly.

### Services

```text
../
  apps/cbcl_router/

../../elf-slack-bridge/
  bridge/
  agents/hello-elf/
```

`cbcl-lfe-router` remains deployable service code. `elf-slack-bridge` remains reference integration code.

## 17. Migration Plan for `elf-slack-bridge`

Current:

```text
bridge/src/cbcl.ts
bridge/src/router.ts
bridge/src/slack.ts
bridge/src/index.ts
```

Target:

```text
@cbcl/core
  parse, canonicalize, sign helpers via WASM

@cbcl/router-client
  ingress, receipts, WSS

@cbcl/sdk
  build/sign/wrap/publish facade

@cbcl/slack-adapter
  Slack HMAC and request/response mapping

bridge/src/index.ts
  app wiring only
```

Migration steps:

1. Extract `bridge/src/router.ts` into `@cbcl/router-client`.
2. Extract `bridge/src/cbcl.ts` canonicalization calls into `@cbcl/core`.
3. Add `@cbcl/sdk` facade for the slash-command happy path.
4. Extract Slack HMAC helpers from `bridge/src/slack.ts` into `@cbcl/slack-adapter` if more than one Slack bridge will use them.
5. Leave deployment and Slack manifest in `elf-slack-bridge`.

## 18. Risks and Open Questions

### Risk RISK-001: External Envelope Dependency Maturity

Gordian Envelope and dCBOR integration depends on Blockchain Commons libraries and profiles. The team must confirm production readiness, maintenance status, and supported language bindings before committing to public SDK stability.

Mitigation:

- Hide dependency behind `cbcl-envelope`.
- Keep frame profile versioned.
- Maintain conformance vectors.

### Risk RISK-002: WASM Packaging Friction

TypeScript packages depending on WASM can be awkward across Bun, Node, browser, and serverless environments.

Mitigation:

- Provide explicit runtime support matrix.
- Publish separate node/browser builds if required.
- Keep FFI and pure Rust paths independent.

### Risk RISK-003: Router-First Bias

Shipping router client first could accidentally bake router assumptions into lane and SDK APIs.

Mitigation:

- Define `LaneTransport` before finalizing router client facade.
- Run lane contract tests against in-memory transport before iroh exists.

### Risk RISK-004: Identity Policy Leakage

Identity resolution can become policy enforcement if resolver APIs answer "should I trust this?" instead of "what key was valid?"

Mitigation:

- `IdentityResolver` returns keys and status.
- Local runtime owns trust policy.
- Observability distinguishes key resolution from policy decision.

## 19. Traceability Matrix

| Requirement | Contracts | Tests | Observability |
| --- | --- | --- | --- |
| REQ-001 | CON-001 | TEST-001, TEST-011 | OBS-001 |
| REQ-002 | CON-002 | TEST-002, TEST-010, TEST-011 | OBS-002 |
| REQ-003 | CON-003 | TEST-003 | OBS-003 |
| REQ-004 | CON-004 | TEST-004 | OBS-004 |
| REQ-005 | CON-005 | TEST-005 | OBS-005 |
| REQ-006 | CON-004 | TEST-006 | OBS-004 |
| REQ-007 | CON-001, CON-002, CON-003, CON-004, CON-005 | TEST-007 | OBS-006 |
| REQ-008 | CON-006 | TEST-008 | OBS-006 |
| REQ-009 | CON-005 | TEST-005 | OBS-005, OBS-007 |
| REQ-010 | CON-007 | TEST-009 | OBS-005, OBS-006 |
| REQ-011 | CON-002, CON-008 | TEST-010, TEST-011 | OBS-002 |
| REQ-012 | CON-001, CON-002, CON-008 | TEST-011 | OBS-001, OBS-002 |

## 20. References

- USDD Agent Protocol: `../../handbook/engineering/usdd-agent-protocol.md`
- CBCL Rust workspace: `../../cbcl-rs`
- CBCL LFE router: `../`
- ELF Slack bridge: `../../elf-slack-bridge`
- First-reader architecture deck: `./cbcl-primitives-architecture.md`
- dCBOR overview: <https://developer.blockchaincommons.com/dcbor/>
- Gordian Envelope Rust: <https://github.com/BlockchainCommons/bc-envelope-rust>

## 21. Approval Checklist

- [ ] REQ/NFR statements are unambiguous and verifiable.
- [ ] Contracts are sufficient for independent package implementation.
- [ ] ADRs cover all load-bearing architecture decisions.
- [ ] Test specifications cover parser, envelope, identity, lane, router, SDK, and migration behavior.
- [ ] Observability covers publish, receive, open, verify, dispatch, and privacy boundary events.
- [ ] Package boundaries preserve the dependency rule.
- [ ] `elf-slack-bridge` migration path is realistic.
- [ ] External dependency posture for Gordian Envelope and dCBOR is accepted.
