// NetMesh Mesh keyPath loading — MeshOptions.keyPath reads the
// keypair from a file (raw wire form, bare seed, or hex text) when
// no explicit key is passed.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:device_assistant/core/network/netmesh/identity.dart';
import 'package:device_assistant/core/network/netmesh/mesh.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('netmesh_keypath_test');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<Mesh> startMesh(String? keyPath, {KeyPair? key}) async {
    final mesh = Mesh(
      MeshOptions(
        keyPath: keyPath,
        key: key,
        advertise: false,
        port: 0,
        handler: (_) async => const <String, dynamic>{'ok': true},
      ),
    );
    await mesh.start();
    addTearDown(mesh.close);
    return mesh;
  }

  test('loads the 64-byte wire form from a file', () async {
    final kp = await KeyPair.generate();
    final file = File('${tmp.path}/key.bin');
    await file.writeAsBytes(kp.toBytes());

    final mesh = await startMesh(file.path);
    expect(mesh.peerId, peerIdFromPublicKey(kp.pub));
    expect(mesh.kp.pub, kp.pub);
  });

  test('loads a bare 32-byte seed and derives the public key', () async {
    final kp = await KeyPair.generate();
    final file = File('${tmp.path}/seed.bin');
    await file.writeAsBytes(kp.priv);

    final mesh = await startMesh(file.path);
    expect(mesh.kp.pub, kp.pub);
    expect(mesh.peerId, peerIdFromPublicKey(kp.pub));
  });

  test('loads hex-encoded key text', () async {
    final kp = await KeyPair.generate();
    final file = File('${tmp.path}/key.hex');
    await file.writeAsString(bytesToHex(kp.toBytes()));

    final mesh = await startMesh(file.path);
    expect(mesh.kp.pub, kp.pub);
  });

  test('an explicit key wins over keyPath', () async {
    final fromFile = await KeyPair.generate();
    final explicit = await KeyPair.generate();
    final file = File('${tmp.path}/key.bin');
    await file.writeAsBytes(fromFile.toBytes());

    final mesh = await startMesh(file.path, key: explicit);
    expect(mesh.kp.pub, explicit.pub);
    expect(mesh.peerId, peerIdFromPublicKey(explicit.pub));
  });

  test('missing keyPath file surfaces an error from start()', () async {
    final mesh = Mesh(
      MeshOptions(
        keyPath: '${tmp.path}/does-not-exist.bin',
        advertise: false,
        port: 0,
        handler: (_) async => const <String, dynamic>{},
      ),
    );
    await expectLater(mesh.start(), throwsA(isA<FileSystemException>()));
  });
}
