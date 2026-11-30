// Per-drop derived keypairs for drop links (ADR-0041 decision 1).
//
// The v1 fragment carried the owner's long-term identity_pub in every
// drop link they ever made, so two uploaders holding two links could
// compare the `k` parameter and learn they share a counterparty. That
// needs no leak, only that they compare notes, and in legal work those
// uploaders are often adverse to one another.
//
// The properties under test are the ones that make the fix real:
// different drops give unrelated keys (unlinkability), the same drop
// always gives the same key (so nothing is stored and a restore keeps
// working), and the derived keypair is a genuine X25519 pair that
// actually opens a sealed box (so an uploader's document is readable).
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/crypto/drop_key.dart';
import 'package:nduzem/crypto/keys.dart';
import 'package:nduzem/crypto/sealed_box.dart';
import 'package:sodium_libs/sodium_libs.dart';

import 'sodium_test_support.dart';

Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();

  final maybeSodium = await tryInitSodium();
  final skipReason = sodiumSkipReason(maybeSodium);
  late final Sodium sodium;
  late final DropKeys dropKeys;
  late final KeypairGenerator keys;
  if (maybeSodium != null) {
    sodium = maybeSodium;
    dropKeys = DropKeys(maybeSodium);
    keys = KeypairGenerator(maybeSodium);
  }

  const dropA = '11111111-2222-3333-4444-555555555555';
  const dropB = '66666666-7777-8888-9999-000000000000';

  group(
    'per-drop key derivation',
    () {
      test('is deterministic: same identity and drop give the same key', () {
        final identity = keys.generate();
        final first = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );
        final second = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );

        // This is what lets the server store nothing and a
        // recovery-key restore keep every outstanding link working.
        expect(second.publicKey, equals(first.publicKey));
        expect(second.privateKey, equals(first.privateKey));
      });

      test('different drops give unrelated keys — the actual fix', () {
        final identity = keys.generate();
        final a = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );
        final b = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropB,
        );

        expect(a.publicKey, isNot(equals(b.publicKey)));
        expect(a.privateKey, isNot(equals(b.privateKey)));
      });

      test('never equals the identity key that produced it', () {
        // If this failed, the link would still carry the long-term key
        // and the whole ADR would be a no-op while appearing to work.
        final identity = keys.generate();
        final derived = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );

        expect(derived.publicKey, isNot(equals(identity.identityPublic)));
        expect(derived.privateKey, isNot(equals(identity.identityPrivate)));
      });

      test('two owners deriving for the same drop id do not collide', () {
        final one = keys.generate();
        final two = keys.generate();
        final a = dropKeys.derive(
          identityPrivate: one.identityPrivate,
          dropId: dropA,
        );
        final b = dropKeys.derive(
          identityPrivate: two.identityPrivate,
          dropId: dropA,
        );

        expect(a.publicKey, isNot(equals(b.publicKey)));
      });

      test('produces a real X25519 pair that opens a sealed box', () {
        // The end-to-end property: an uploader seals K_file to the
        // public half taken from the link, and the owner opens it with
        // the private half re-derived on demand. If the derivation
        // produced a well-formed but mismatched pair, uploads would
        // succeed and be permanently unreadable.
        final identity = keys.generate();
        final derived = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );
        final sealedBox = SealedBox(sodium);
        final fileKey = sodium.randombytes.buf(32);

        final sealed = sealedBox.seal(
          message: fileKey,
          recipientIdentityPublic: derived.publicKey,
        );
        final opened = sealedBox.sealOpen(
          ciphertext: sealed,
          recipientIdentityPublic: derived.publicKey,
          recipientIdentityPrivate: derived.privateKey,
        );

        expect(opened, equals(fileKey));
      });

      test('the identity key cannot open what was sealed to a drop key', () {
        // Confirms the two keyspaces are genuinely separate, which is
        // why rotation must revoke live drops server-side rather than
        // leaving links that accept undecryptable uploads.
        final identity = keys.generate();
        final derived = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );
        final sealedBox = SealedBox(sodium);

        final sealed = sealedBox.seal(
          message: sodium.randombytes.buf(32),
          recipientIdentityPublic: derived.publicKey,
        );

        expect(
          () => sealedBox.sealOpen(
            ciphertext: sealed,
            recipientIdentityPublic: identity.identityPublic,
            recipientIdentityPrivate: identity.identityPrivate,
          ),
          throwsA(isA<SodiumException>()),
        );
      });

      test('a 32-byte public key, as the fragment and seal both need', () {
        final identity = keys.generate();
        final derived = dropKeys.derive(
          identityPrivate: identity.identityPrivate,
          dropId: dropA,
        );

        expect(derived.publicKey, hasLength(sodium.crypto.box.publicKeyBytes));
        expect(derived.privateKey, hasLength(sodium.crypto.box.secretKeyBytes));
        expect(base64Decode(derived.publicKeyB64), equals(derived.publicKey));
      });

      test('rejects empty inputs rather than deriving from nothing', () {
        final identity = keys.generate();

        expect(
          () => dropKeys.derive(
            identityPrivate: identity.identityPrivate,
            dropId: '',
          ),
          throwsArgumentError,
        );
        expect(
          () => dropKeys.derive(
            identityPrivate: Uint8List(0),
            dropId: dropA,
          ),
          throwsArgumentError,
        );
      });

      test('the derivation is pinned to a known answer', () {
        // A known-answer test over a fixed identity key. If a refactor
        // changes the domain separator, the message layout or the
        // primitive, every drop link already issued becomes
        // underivable — the same failure §3.6 describes for the OSRK
        // magic. This test is what makes that break loudly here rather
        // than quietly in the field.
        final identityPrivate = Uint8List.fromList(
          List<int>.generate(32, (i) => i),
        );
        final derived = dropKeys.derive(
          identityPrivate: identityPrivate,
          dropId: dropA,
        );

        // Recomputed independently from the documented construction
        // rather than copied from an earlier run of derive().
        final master = SecureKey.fromList(sodium, identityPrivate);
        final seedBytes = sodium.crypto.genericHash(
          message: Uint8List.fromList(
            utf8.encode('${DropKeys.context}|$dropA'),
          ),
          outLen: sodium.crypto.box.seedBytes,
          key: master,
        );
        master.dispose();
        final seed = SecureKey.fromList(sodium, seedBytes);
        final expected = sodium.crypto.box.seedKeyPair(seed);
        seed.dispose();

        expect(derived.publicKey, equals(expected.publicKey));
        expect(
          derived.privateKey,
          equals(expected.secretKey.extractBytes()),
        );
        expect(DropKeys.context, equals('nduzem/drop-key/v1'));
        expected.secretKey.dispose();
      });
    },
    skip: skipReason,
  );
}
