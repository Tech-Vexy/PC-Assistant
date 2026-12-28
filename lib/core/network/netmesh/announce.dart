import 'dart:typed_data';

// NetMesh — the announcement.
//
// Port of ts/src/peers.ts. An announcement is how an agent says what
// it can do and where to reach it: its signed card, plus the
// transport and the address, signed again.
//
// The two signatures do different jobs. The card's signature says
// "this agent holds this key and claims these capabilities". The
// announcement's signature covers the card *and* the address, so a
// redirect — somebody rewriting the address to point at themselves —
// is caught.
//
// The bytes have to be the same in every SDK, or an announcement
// signed in one of them will not verify in the others. The shared
// vector file (test/announce_vectors.json) pins them — see
// test/netmesh_conformance_test.dart.

import 'canonical.dart';
import 'identity.dart';
import 'secure.dart';

/// The announcement wire version.
const String announceVersion = 'netmesh-announce/1';

/// One agent's self-description.
class Announcement {
  Announcement({
    required this.version,
    required this.card,
    required this.transport,
    required this.address,
    this.signature = '',
  });

  factory Announcement.fromJson(Map<String, dynamic> j) => Announcement(
        version: j['version'] as String? ?? '',
        card: AgentCard.fromJson(
            Map<String, dynamic>.from(j['card'] as Map? ?? const {})),
        transport: j['transport'] as String? ?? '',
        address: j['address'] as String? ?? '',
        signature: j['signature'] as String? ?? '',
      );

  final String version;
  final AgentCard card;
  final String transport;
  final String address;
  String signature;

  Map<String, dynamic> toJson() => {
        'version': version,
        'card': card.toJson(),
        'transport': transport,
        'address': address,
        'signature': signature,
      };
}

/// The canonical form of an announcement: the fields, with the card
/// in *its* canonical form — the one its signature covers.
///
/// The card's canonical form is used rather than its wire form,
/// because the canonical form is what every SDK agrees on.
Map<String, Json> announcementCanonicalMap(Announcement a) => {
      'version': a.version,
      'transport': a.transport,
      'address': a.address,
      'card': cardCanonicalMap(a.card),
    };

/// The canonical bytes of an announcement — what gets signed.
Uint8List announcementCanonicalBytes(Announcement a) =>
    canonical(announcementCanonicalMap(a));

/// Signs an announcement in place and returns it.
Future<Announcement> signAnnouncement(KeyPair kp, Announcement a) async {
  a.signature = bytesToHex(await sign(kp, announcementCanonicalBytes(a)));
  return a;
}

/// Verifies an announcement: the card's own signature, and the
/// announcement's.
Future<bool> verifyAnnouncement(Announcement a) async {
  if (a.card.signature.isEmpty) return false;
  final Uint8List cardPub;
  try {
    cardPub = publicKeyFromPeerId(a.card.publicKey);
  } catch (_) {
    return false;
  }
  final Uint8List cardSig;
  try {
    cardSig = hexToBytes(a.card.signature);
  } catch (_) {
    return false;
  }
  // The card's signature covers the card's canonical bytes.
  if (!await verify(cardPub, cardCanonicalBytes(a.card), cardSig)) {
    return false;
  }
  if (a.signature.isEmpty) return false;
  final Uint8List sig;
  try {
    sig = hexToBytes(a.signature);
  } catch (_) {
    return false;
  }
  return verify(cardPub, announcementCanonicalBytes(a), sig);
}

/// Builds an unsigned announcement.
Announcement newAnnouncement(AgentCard card, String transport, String address) =>
    Announcement(
      version: announceVersion,
      card: card,
      transport: transport,
      address: address,
    );

/// What an announcement says the agent can do.
List<String> announcementCapabilities(Announcement a) => a.card.capabilities;

/// What an announcement says the agent speaks.
List<String> announcementProtocols(Announcement a) =>
    a.card.supportedProtocols;
