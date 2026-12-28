// NetMesh — ed25519 identity (Dart port of ts/src/identity.ts).
//
// Interoperates with the other SDKs: a key generated here loads in
// the Go SDK and vice versa. The private key is the 32-byte raw
// ed25519 seed; the public key is the 32-byte raw form used as the
// peer id (its hex).
//
// Crypto comes from package:cryptography (pure Dart, audited).

import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/cryptography.dart' as cryptography show KeyPair;

import 'canonical.dart';

const int peerIdLength = 64; // hex chars

/// A raw ed25519 keypair: 32-byte seed + 32-byte public key.
class KeyPair {
  KeyPair({required this.priv, required this.pub}) {
    if (priv.length != 32) {
      throw ArgumentError('ed25519 private key must be 32 bytes');
    }
    if (pub.length != 32) {
      throw ArgumentError('ed25519 public key must be 32 bytes');
    }
  }

  /// 32-byte raw ed25519 seed.
  final Uint8List priv;

  /// 32-byte raw ed25519 public key.
  final Uint8List pub;

  static final Ed25519 _ed25519 = Ed25519();

  /// The package:cryptography view of this keypair (cached).
  late final cryptography.KeyPair _cryptoKp = SimpleKeyPairData(
    priv,
    publicKey: SimplePublicKey(pub, type: KeyPairType.ed25519),
    type: KeyPairType.ed25519,
  );

  /// Generates a fresh keypair.
  static Future<KeyPair> generate() async {
    final kp = await _ed25519.newKeyPair();
    final priv = Uint8List.fromList(await kp.extractPrivateKeyBytes());
    final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
    return KeyPair(priv: priv, pub: pub);
  }

  /// Loads a keypair from its 64-byte wire form (seed || pub), the
  /// format the Go SDK writes, or a bare 32-byte seed (the public
  /// key is then derived).
  static Future<KeyPair> fromBytes(Uint8List raw) async {
    if (raw.length == 64) {
      return KeyPair(
        priv: Uint8List.fromList(raw.sublist(0, 32)),
        pub: Uint8List.fromList(raw.sublist(32, 64)),
      );
    }
    if (raw.length == 32) {
      final kp = await _ed25519.newKeyPairFromSeed(raw);
      final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
      return KeyPair(priv: Uint8List.fromList(raw), pub: pub);
    }
    throw ArgumentError('bad key length ${raw.length} (want 32 or 64)');
  }

  /// The 64-byte wire form (seed || pub) for Go interop.
  Uint8List toBytes() {
    final out = Uint8List(64);
    out.setRange(0, 32, priv);
    out.setRange(32, 64, pub);
    return out;
  }
}

String peerIdFromPublicKey(Uint8List pub) {
  if (pub.length != 32) {
    throw ArgumentError('ed25519 public key must be 32 bytes');
  }
  return bytesToHex(pub);
}

Uint8List publicKeyFromPeerId(String peer) {
  if (peer.length != peerIdLength) {
    throw ArgumentError('peerId must be $peerIdLength hex chars');
  }
  return hexToBytes(peer);
}

/// Signs [msg], returns the 64-byte signature.
Future<Uint8List> sign(KeyPair kp, Uint8List msg) async {
  final sig = await KeyPair._ed25519.sign(msg, keyPair: kp._cryptoKp);
  return Uint8List.fromList(sig.bytes);
}

/// Verifies a 64-byte signature over [msg].
Future<bool> verify(Uint8List pub, Uint8List msg, Uint8List sig) async {
  if (sig.length != 64) return false;
  return KeyPair._ed25519.verify(
    msg,
    signature: Signature(
      sig,
      publicKey: SimplePublicKey(pub, type: KeyPairType.ed25519),
    ),
  );
}

/// Signs an envelope: hex of the signature over its canonical bytes.
Future<String> signEnvelope(KeyPair kp, EnvelopeLike env) async {
  final msg = signBytes(env);
  return bytesToHex(await sign(kp, msg));
}

/// Verifies an envelope's signature against [pub].
Future<bool> verifyEnvelope(Uint8List pub, EnvelopeLike env) async {
  final sigHex = env.signature ?? '';
  if (sigHex.isEmpty) return false;
  final Uint8List sig;
  try {
    sig = hexToBytes(sigHex);
  } catch (_) {
    return false;
  }
  if (sig.length != 64) return false;
  return verify(pub, signBytes(env), sig);
}

String bytesToHex(Uint8List b) {
  final out = StringBuffer();
  for (final x in b) {
    out.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

Uint8List hexToBytes(String s) {
  if (s.length % 2 != 0) {
    throw ArgumentError('hex string must have even length');
  }
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Random bytes from a cryptographically secure source.
Uint8List randomBytes(int n) {
  final rng = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => rng.nextInt(256)));
}

/// A fresh RFC3339 timestamp with millisecond precision, "Z" suffix.
///
/// Matches the TS SDK's newRFC3339: always ".SSSZ" — including ".000Z"
/// when the millisecond is zero.
String newRfc3339([DateTime? at]) {
  final d = (at ?? DateTime.now()).toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  String three(int v) => v.toString().padLeft(3, '0');
  return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-${two(d.day)}'
      'T${two(d.hour)}:${two(d.minute)}:${two(d.second)}.${three(d.millisecond)}Z';
}
