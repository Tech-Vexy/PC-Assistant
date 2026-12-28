// NetMesh — end-to-end encrypted sessions (Dart port of
// ts/src/secure.ts).
//
// The two agents run an X25519 key exchange, derive a session key,
// and every envelope after the handshake has its payload encrypted
// with XChaCha20-Poly1305. The relay sees headers and ciphertext.
//
// The bytes have to match the other SDKs exactly —
// test/secure_vectors.json pins the card's canonical form, the key
// derivation and the AEAD.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart' hide KeyPair;

import 'canonical.dart';
import 'identity.dart';
import 'xchacha20.dart' as aead;

/// The AEAD identifier in an encrypted payload.
const String sessionAlg = aead.alg;

/// The HKDF label for the session key — part of the wire contract.
const String sessionKeyInfo = 'netmesh-v1.5-session-key-v1';

// ---- the agent card -------------------------------------------------------

/// A signed agent card (SPEC §5).
class AgentCard {
  AgentCard({
    required this.version,
    required this.agentId,
    required this.publicKey,
    required this.displayName,
    required this.capabilities,
    required this.supportedProtocols,
    required this.endpoints,
    required this.createdAt,
    required this.expiresAt,
    required this.nonce,
    required this.signature,
    this.organization,
  });

  factory AgentCard.fromJson(Map<String, dynamic> j) => AgentCard(
        version: j['version'] as String? ?? '',
        agentId: j['agentId'] as String? ?? '',
        publicKey: j['publicKey'] as String? ?? '',
        displayName: j['displayName'] as String? ?? '',
        organization: j['organization'] as String?,
        capabilities: _stringList(j['capabilities']),
        supportedProtocols: _stringList(j['supportedProtocols']),
        endpoints: _stringList(j['endpoints']),
        createdAt: j['createdAt'] as String? ?? '',
        expiresAt: j['expiresAt'] as String? ?? '',
        nonce: j['nonce'] as String? ?? '',
        signature: j['signature'] as String? ?? '',
      );

  final String version;
  final String agentId;
  final String publicKey;
  final String displayName;
  final String? organization;
  final List<String> capabilities;
  final List<String> supportedProtocols;
  final List<String> endpoints;
  final String createdAt;
  final String expiresAt;
  final String nonce;
  final String signature;

  Map<String, dynamic> toJson() => {
        'version': version,
        'agentId': agentId,
        'publicKey': publicKey,
        'displayName': displayName,
        if (organization != null) 'organization': organization,
        'capabilities': capabilities,
        'supportedProtocols': supportedProtocols,
        'endpoints': endpoints,
        'createdAt': createdAt,
        'expiresAt': expiresAt,
        'nonce': nonce,
        'signature': signature,
      };

  /// A copy with a replaced signature (used by signCard).
  AgentCard copyWith({String? signature}) => AgentCard(
        version: version,
        agentId: agentId,
        publicKey: publicKey,
        displayName: displayName,
        organization: organization,
        capabilities: List.of(capabilities),
        supportedProtocols: List.of(supportedProtocols),
        endpoints: List.of(endpoints),
        createdAt: createdAt,
        expiresAt: expiresAt,
        nonce: nonce,
        signature: signature ?? this.signature,
      );
}

List<String> _stringList(Object? v) =>
    v is List ? v.map((e) => e.toString()).toList() : const [];

/// Options for building a card.
class CardOpts {
  CardOpts({
    this.displayName,
    this.organization,
    this.capabilities,
    this.endpoints,
    this.supportedProtocols,
    this.ttlMs,
  });

  final String? displayName;
  final String? organization;
  final List<String>? capabilities;
  final List<String>? endpoints;
  final List<String>? supportedProtocols;
  final int? ttlMs;
}

/// The canonical form of a card: fields sorted, signature omitted.
Map<String, Json> cardCanonicalMap(AgentCard card) {
  final map = <String, Json>{
    'version': card.version,
    'agentId': card.agentId,
    'publicKey': card.publicKey,
    'displayName': card.displayName,
    'capabilities': card.capabilities,
    'supportedProtocols': card.supportedProtocols,
    'endpoints': card.endpoints,
    'createdAt': normalizeTs(card.createdAt),
    'expiresAt': normalizeTs(card.expiresAt),
    'nonce': card.nonce,
  };
  if (card.organization != null && card.organization!.isNotEmpty) {
    map['organization'] = card.organization;
  }
  return map;
}

/// The canonical bytes of a card — what gets signed.
Uint8List cardCanonicalBytes(AgentCard card) => canonical(cardCanonicalMap(card));

/// Signs a card; returns a new card with the signature set.
Future<AgentCard> signCard(KeyPair kp, AgentCard card) async {
  final sig = await sign(kp, cardCanonicalBytes(card));
  return card.copyWith(signature: bytesToHex(sig));
}

/// Verifies a card: its signature, that agentId is the hex of the
/// public key, and that it has not expired.
Future<bool> verifyCard(AgentCard card, [DateTime? now]) async {
  if (card.signature.isEmpty) return false;
  final Uint8List pub;
  try {
    pub = publicKeyFromPeerId(card.publicKey);
  } catch (_) {
    return false;
  }
  if (peerIdFromPublicKey(pub) != card.agentId) return false;
  final Uint8List sig;
  try {
    sig = hexToBytes(card.signature);
  } catch (_) {
    return false;
  }
  if (!await verify(pub, cardCanonicalBytes(card), sig)) return false;
  final expires = DateTime.tryParse(card.expiresAt);
  if (expires != null && expires.isBefore(now ?? DateTime.now())) {
    return false;
  }
  return true;
}

/// Builds and signs a fresh agent card.
Future<AgentCard> newAgentCard(KeyPair kp, [CardOpts? opts]) async {
  opts ??= CardOpts();
  final ttl = opts.ttlMs ?? 30 * 24 * 60 * 60 * 1000;
  final created = DateTime.now().toUtc();
  final expires = created.add(Duration(milliseconds: ttl));
  final card = AgentCard(
    version: '1',
    agentId: peerIdFromPublicKey(kp.pub),
    publicKey: bytesToHex(kp.pub),
    displayName: opts.displayName ?? 'agent',
    capabilities: (opts.capabilities ?? const []).toList()..sort(),
    supportedProtocols:
        (opts.supportedProtocols ?? const ['netmesh/1']).toList()..sort(),
    endpoints: (opts.endpoints ?? const []).toList()..sort(),
    createdAt: newRfc3339(created),
    expiresAt: newRfc3339(expires),
    nonce: crypto.sha256.convert(randomBytes(16)).toString().substring(0, 32),
    signature: '',
    organization: opts.organization,
  );
  return signCard(kp, card);
}

// ---- the key exchange -----------------------------------------------------

/// An X25519 ephemeral keypair.
class Ephemeral {
  Ephemeral({required this.priv, required this.pub});

  /// 32-byte private key.
  final Uint8List priv;

  /// 32-byte public key.
  final Uint8List pub;
}

final X25519 _x25519 = X25519();

/// Generates a fresh X25519 ephemeral keypair.
Future<Ephemeral> generateEphemeral() async {
  final kp = await _x25519.newKeyPair();
  final priv = Uint8List.fromList(await kp.extractPrivateKeyBytes());
  final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
  return Ephemeral(priv: priv, pub: pub);
}

/// The raw X25519 shared secret between an ephemeral private key and
/// a remote ephemeral public key.
Future<Uint8List> sharedSecret(
  Uint8List localEphemeralPriv,
  Uint8List remoteEphemeralPub,
) async {
  if (localEphemeralPriv.length != 32) {
    throw ArgumentError('the local ephemeral priv must be 32 bytes');
  }
  if (remoteEphemeralPub.length != 32) {
    throw ArgumentError('the remote ephemeral pub must be 32 bytes');
  }
  final kp = await _x25519.newKeyPairFromSeed(localEphemeralPriv);
  final shared = await _x25519.sharedSecretKey(
    keyPair: kp,
    remotePublicKey: SimplePublicKey(
      remoteEphemeralPub,
      type: KeyPairType.x25519,
    ),
  );
  return Uint8List.fromList(await shared.extractBytes());
}

/// Derives the 32-byte session key from a shared secret and the two
/// static ed25519 identities. Both peers call it with the same
/// arguments — just swapped — and get the same key.
Future<Uint8List> sessionKey(
  Uint8List localPub,
  Uint8List remotePub,
  Uint8List shared,
) async {
  if (localPub.length != 32) {
    throw ArgumentError('the local pub must be 32 bytes');
  }
  if (remotePub.length != 32) {
    throw ArgumentError('the remote pub must be 32 bytes');
  }
  if (shared.length != 32) {
    throw ArgumentError('the shared secret must be 32 bytes');
  }

  // The salt is the two public keys, sorted, so it does not depend
  // on which side is computing it.
  final a = Uint8List.fromList(localPub);
  final b = Uint8List.fromList(remotePub);
  final ordered = _compareBytes(a, b) > 0 ? [b, a] : [a, b];
  final salt = crypto.sha256.convert(Uint8List.fromList([...ordered[0], ...ordered[1]]));

  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: aead.keyLength);
  final key = await hkdf.deriveKey(
    secretKey: SecretKeyData(shared),
    nonce: salt.bytes,
    info: utf8.encode(sessionKeyInfo),
  );
  return Uint8List.fromList(await key.extractBytes());
}

int _compareBytes(Uint8List a, Uint8List b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
  }
  return a.length.compareTo(b.length);
}

// ---- the encrypted payload ------------------------------------------------

/// The wire form of an encrypted payload.
class EncryptedPayload {
  EncryptedPayload({required this.alg, required this.nonce, required this.ct});

  factory EncryptedPayload.fromJson(Map<String, dynamic> j) => EncryptedPayload(
        alg: j['alg'] as String? ?? '',
        nonce: j['nonce'] as String? ?? '',
        ct: j['ct'] as String? ?? '',
      );

  final String alg;
  final String nonce; // base64 24-byte nonce
  final String ct; // base64 ciphertext, tag appended

  Map<String, dynamic> toJson() => {'alg': alg, 'nonce': nonce, 'ct': ct};

  bool get isEncrypted => alg == sessionAlg;
}

/// The envelope fields the AAD is built from.
class EnvelopeHeader {
  EnvelopeHeader({required this.type, required this.from, required this.to, required this.id});

  final String type;
  final String from;
  final String to;
  final String id;
}

/// The AAD binds the ciphertext to the envelope's header.
Uint8List aad(EnvelopeHeader env) =>
    Uint8List.fromList(utf8.encode('${env.type}\n${env.from}\n${env.to}\n${env.id}'));

/// Encrypts a payload into its wire form. A nonce is only supplied by
/// the shared test vectors.
EncryptedPayload sealPayload(
  Uint8List key,
  Uint8List plaintext,
  EnvelopeHeader header, {
  Uint8List? nonce,
}) {
  final sealed = aead.seal(key, plaintext, aad: aad(header), nonce: nonce);
  return EncryptedPayload(
    alg: sessionAlg,
    nonce: base64.encode(sealed.nonce),
    ct: base64.encode(sealed.ciphertext),
  );
}

/// Decrypts an encrypted payload.
Uint8List openPayload(Uint8List key, EncryptedPayload payload, EnvelopeHeader header) {
  if (payload.alg != sessionAlg) {
    throw ArgumentError('unknown algorithm ${payload.alg}');
  }
  final nonce = base64.decode(payload.nonce);
  final ciphertext = base64.decode(payload.ct);
  return aead.open(key, nonce, ciphertext, aad: aad(header));
}
