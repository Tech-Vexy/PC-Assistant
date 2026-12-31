// NetMesh — XChaCha20-Poly1305 (Dart port of ts/src/chacha20poly1305.ts).
//
// The AEAD the end-to-end encrypted sessions use. Ported function
// for function so the bytes match the other SDKs exactly — the
// shared vectors in test/secure_vectors.json pin them.
//
// Construction: HChaCha20 derives a subkey from the session key and
// the first 16 nonce bytes; RFC 8439 ChaCha20-Poly1305 then runs
// with that subkey and a 12-byte nonce of four zero bytes followed
// by the last 8 nonce bytes. The 192-bit random nonce needs no
// counter state.
//
// Poly1305 uses BigInt — not the fastest, but obviously correct,
// and the payloads are messages rather than video.

import 'dart:math';
import 'dart:typed_data';

const String alg = 'xchacha20-poly1305';
const int keyLength = 32;
const int nonceLength = 24;
const int tagLength = 16;

const List<int> _constants = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574];
const int _mask32 = 0xffffffff;
final BigInt _p1305 = (BigInt.one << 130) - BigInt.from(5);

int _rotl(int v, int n) => ((v << n) | (v >>> (32 - n))) & _mask32;

void _quarterRound(List<int> s, int a, int b, int c, int d) {
  s[a] = (s[a] + s[b]) & _mask32;
  s[d] = _rotl(s[d] ^ s[a], 16);
  s[c] = (s[c] + s[d]) & _mask32;
  s[b] = _rotl(s[b] ^ s[c], 12);
  s[a] = (s[a] + s[b]) & _mask32;
  s[d] = _rotl(s[d] ^ s[a], 8);
  s[c] = (s[c] + s[d]) & _mask32;
  s[b] = _rotl(s[b] ^ s[c], 7);
}

void _rounds(List<int> working) {
  for (var i = 0; i < 10; i++) {
    _quarterRound(working, 0, 4, 8, 12);
    _quarterRound(working, 1, 5, 9, 13);
    _quarterRound(working, 2, 6, 10, 14);
    _quarterRound(working, 3, 7, 11, 15);
    _quarterRound(working, 0, 5, 10, 15);
    _quarterRound(working, 1, 6, 11, 12);
    _quarterRound(working, 2, 7, 8, 13);
    _quarterRound(working, 3, 4, 9, 14);
  }
}

/// The ChaCha20 block function (RFC 8439 §2.3).
Uint8List chacha20Block(Uint8List key, int counter, Uint8List nonce) {
  if (key.length != keyLength) {
    throw ArgumentError('the key must be $keyLength bytes');
  }
  if (nonce.length != 12) throw ArgumentError('the nonce must be 12 bytes');

  final state = List<int>.filled(16, 0);
  state.setRange(0, 4, _constants);
  for (var i = 0; i < 8; i++) {
    state[4 + i] = _readU32LE(key, i * 4);
  }
  state[12] = counter & _mask32;
  for (var i = 0; i < 3; i++) {
    state[13 + i] = _readU32LE(nonce, i * 4);
  }

  final working = List<int>.of(state);
  _rounds(working);

  final out = Uint8List(64);
  for (var i = 0; i < 16; i++) {
    _writeU32LE(out, (working[i] + state[i]) & _mask32, i * 4);
  }
  return out;
}

/// HChaCha20: the ChaCha20 block function with a zero counter,
/// keeping words 0-3 and 12-15.
Uint8List hchacha20(Uint8List key, Uint8List nonce16) {
  if (key.length != keyLength) {
    throw ArgumentError('the key must be $keyLength bytes');
  }
  if (nonce16.length != 16) {
    throw ArgumentError('the nonce must be 16 bytes');
  }

  final state = List<int>.filled(16, 0);
  state.setRange(0, 4, _constants);
  for (var i = 0; i < 8; i++) {
    state[4 + i] = _readU32LE(key, i * 4);
  }
  for (var i = 0; i < 4; i++) {
    state[12 + i] = _readU32LE(nonce16, i * 4);
  }

  final working = List<int>.of(state);
  _rounds(working);

  final out = Uint8List(32);
  for (var i = 0; i < 4; i++) {
    _writeU32LE(out, working[i] & _mask32, i * 4);
    _writeU32LE(out, working[12 + i] & _mask32, 16 + i * 4);
  }
  return out;
}

/// Encrypts (or decrypts) data with the ChaCha20 keystream.
Uint8List chacha20Xor(
  Uint8List key,
  int counter,
  Uint8List nonce,
  Uint8List data,
) {
  final out = Uint8List(data.length);
  for (var offset = 0; offset < data.length; offset += 64) {
    final block = chacha20Block(key, counter + offset ~/ 64, nonce);
    final end = offset + 64 > data.length ? data.length : offset + 64;
    for (var i = offset; i < end; i++) {
      out[i] = data[i] ^ block[i - offset];
    }
  }
  return out;
}

/// The Poly1305 one-time authenticator (RFC 8439 §2.5).
Uint8List poly1305(Uint8List msg, Uint8List key) {
  if (key.length != 32) {
    throw ArgumentError('the Poly1305 key must be 32 bytes');
  }

  var r =
      _leToBigInt(key.sublist(0, 16)) &
      BigInt.parse('0ffffffc0ffffffc0ffffffc0fffffff', radix: 16);
  final s = _leToBigInt(key.sublist(16, 32));

  var acc = BigInt.zero;
  for (var offset = 0; offset < msg.length; offset += 16) {
    final end = offset + 16 > msg.length ? msg.length : offset + 16;
    var n = _leToBigInt(msg.sublist(offset, end));
    n += BigInt.one << (8 * (end - offset));
    acc = ((acc + n) * r) % _p1305;
  }

  final tag = (acc + s) & ((BigInt.one << 128) - BigInt.one);
  final out = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    out[i] = ((tag >> (8 * i)) & BigInt.from(0xff)).toInt();
  }
  return out;
}

Uint8List _pad16(Uint8List data) {
  final remainder = data.length % 16;
  return remainder == 0 ? Uint8List(0) : Uint8List(16 - remainder);
}

Uint8List _macData(Uint8List aad, Uint8List ciphertext) {
  final aadPad = _pad16(aad);
  final ctPad = _pad16(ciphertext);
  final out = Uint8List(
    aad.length + aadPad.length + ciphertext.length + ctPad.length + 16,
  );
  var at = 0;
  out.setRange(at, at + aad.length, aad);
  at += aad.length;
  out.setRange(at, at + aadPad.length, aadPad);
  at += aadPad.length;
  out.setRange(at, at + ciphertext.length, ciphertext);
  at += ciphertext.length;
  out.setRange(at, at + ctPad.length, ctPad);
  at += ctPad.length;
  _writeU64LE(out, aad.length, at);
  _writeU64LE(out, ciphertext.length, at + 8);
  return out;
}

/// Encrypts plaintext; returns the nonce and ciphertext (tag appended).
/// A fresh random 24-byte nonce is generated unless one is supplied —
/// supplying one is only for the shared test vectors.
({Uint8List nonce, Uint8List ciphertext}) seal(
  Uint8List key,
  Uint8List plaintext, {
  Uint8List? aad,
  Uint8List? nonce,
}) {
  final effectiveAad = aad ?? Uint8List(0);
  if (key.length != keyLength) {
    throw ArgumentError('the key must be $keyLength bytes');
  }

  late final Uint8List actualNonce;
  if (nonce != null) {
    if (nonce.length != nonceLength) {
      throw ArgumentError('the nonce must be $nonceLength bytes');
    }
    actualNonce = nonce;
  } else {
    final rng = Random.secure();
    actualNonce = Uint8List.fromList(
      List.generate(nonceLength, (_) => rng.nextInt(256)),
    );
  }

  final subkey = hchacha20(key, Uint8List.fromList(actualNonce.sublist(0, 16)));
  final shortNonce = Uint8List(12);
  shortNonce.setRange(4, 12, actualNonce.sublist(16, 24));

  final otk = Uint8List.fromList(
    chacha20Block(subkey, 0, shortNonce).sublist(0, 32),
  );
  final body = chacha20Xor(subkey, 1, shortNonce, plaintext);
  final tag = poly1305(_macData(effectiveAad, body), otk);

  final ciphertext = Uint8List(body.length + tagLength);
  ciphertext.setRange(0, body.length, body);
  ciphertext.setRange(body.length, ciphertext.length, tag);
  return (nonce: actualNonce, ciphertext: ciphertext);
}

/// Decrypts a ciphertext produced by [seal]. Throws if the tag does
/// not match.
Uint8List open(
  Uint8List key,
  Uint8List nonce,
  Uint8List ciphertext, {
  Uint8List? aad,
}) {
  final effectiveAad = aad ?? Uint8List(0);
  if (key.length != keyLength) {
    throw ArgumentError('the key must be $keyLength bytes');
  }
  if (nonce.length != nonceLength) {
    throw ArgumentError('the nonce must be $nonceLength bytes');
  }
  if (ciphertext.length < tagLength) {
    throw ArgumentError('the ciphertext is too short');
  }

  final body = Uint8List.fromList(
    ciphertext.sublist(0, ciphertext.length - tagLength),
  );
  final tag = Uint8List.fromList(
    ciphertext.sublist(ciphertext.length - tagLength),
  );

  final subkey = hchacha20(key, Uint8List.fromList(nonce.sublist(0, 16)));
  final shortNonce = Uint8List(12);
  shortNonce.setRange(4, 12, nonce.sublist(16, 24));

  final otk = Uint8List.fromList(
    chacha20Block(subkey, 0, shortNonce).sublist(0, 32),
  );
  final expected = poly1305(_macData(effectiveAad, body), otk);
  if (!_equalBytes(expected, tag)) {
    throw StateError('the authentication tag does not match');
  }
  return chacha20Xor(subkey, 1, shortNonce, body);
}

/// Constant-time byte comparison.
bool _equalBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

int _readU32LE(Uint8List b, int at) =>
    (b[at] | (b[at + 1] << 8) | (b[at + 2] << 16) | (b[at + 3] << 24)) &
    _mask32;

void _writeU32LE(Uint8List out, int value, int at) {
  out[at] = value & 0xff;
  out[at + 1] = (value >>> 8) & 0xff;
  out[at + 2] = (value >>> 16) & 0xff;
  out[at + 3] = (value >>> 24) & 0xff;
}

void _writeU64LE(Uint8List out, int value, int at) {
  var v = value;
  for (var i = 0; i < 8; i++) {
    out[at + i] = v & 0xff;
    v = v ~/ 256;
  }
}

BigInt _leToBigInt(Uint8List b) {
  var out = BigInt.zero;
  for (var i = b.length - 1; i >= 0; i--) {
    out = (out << 8) | BigInt.from(b[i]);
  }
  return out;
}
