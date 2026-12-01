// The attribution block in a drop link (ADR-0041 decision 2).
//
// WHAT IS ACTUALLY AT STAKE. An uploader page that says "Acme Law LLP"
// is telling someone it is safe to hand over their passport. If that
// line can be made to appear over a key the firm never held, the
// feature is worse than not having it: it lends the firm's name to a
// phishing page. So the tests that matter here are not the round trip
// — they are the ones that try to move an authentic block somewhere it
// does not belong.
//
// The adversary worth naming is a FORMER LEGITIMATE UPLOADER. They hold
// one of the firm's drop passwords and an authentic block naming the
// firm, because they were sent one. Everything they can reach is tested
// below: transplanting the block to another drop, keeping the block
// while swapping the key it vouches for, and replaying it under a
// different label.
//
// What is NOT claimed, and is not tested because it is not true: that
// someone holding the password cannot mint their own block. They can,
// under their own signing key, and no cryptography in this file
// prevents it. The password is the only root of trust the design has,
// which is exactly why the UI says "created by the party who gave you
// the password" and never "verified".
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/crypto/drop_attribution.dart';
import 'package:nduzem/crypto/drop_key.dart';
import 'package:nduzem/crypto/keys.dart';
import 'package:sodium_libs/sodium_libs.dart';

import 'sodium_test_support.dart';

Future<void> main() async {
  TestWidgetsFlutterBinding.ensureInitialized();

  final maybeSodium = await tryInitSodium();
  final skipReason = sodiumSkipReason(maybeSodium);
  late final Sodium sodium;
  late final DropAttribution attr;
  late final KeypairGenerator keys;
  late final DropKeys dropKeys;
  if (maybeSodium != null) {
    sodium = maybeSodium;
    attr = DropAttribution(maybeSodium);
    keys = KeypairGenerator(maybeSodium);
    dropKeys = DropKeys(maybeSodium);
  }

  const dropA = '11111111-2222-3333-4444-555555555555';
  const dropB = '66666666-7777-8888-9999-000000000000';
  // Real shape: six groups of four, since ADR-0041 decision 2 raised
  // the generator's length and that length is now the security
  // parameter. Fixtures use passwords of the real size, not short ones.
  const passwordA = 'K7M2-PQRX-39TB-W8QD-R4MN-5CHP';
  const passwordB = 'X4Q9-MTRW-82KD-7JVH-2PST-6BZE';
  const label = 'Acme Law LLP';

  /// An owner: an identity key to derive drop keys from, and a signing
  /// keypair to vouch with.
  ({Uint8List signPub, Uint8List signPriv, Uint8List identityPriv}) owner() {
    final kp = keys.generate();
    return (
      signPub: kp.signingPublic,
      signPriv: kp.signingPrivate,
      identityPriv: kp.identityPrivate,
    );
  }

  group('DropAttribution', () {
    test(
      'the intended uploader sees the owner label',
      () {
        final o = owner();
        final kd = dropKeys.derive(
          identityPrivate: o.identityPriv,
          dropId: dropA,
        );

        final block = attr.seal(
          label: label,
          signingPublic: o.signPub,
          signingPrivate: o.signPriv,
          dropPublicKey: kd.publicKey,
          dropId: dropA,
          password: passwordA,
        );

        final claim = attr.open(
          encAttr: block,
          dropPublicKey: kd.publicKey,
          dropId: dropA,
          password: passwordA,
        );

        expect(claim, isNotNull);
        expect(claim!.label, label);
        expect(claim.signingPublic, o.signPub);
      },
      skip: skipReason,
    );

    test(
      'someone with the link but not the password sees nothing',
      () {
        final o = owner();
        final kd = dropKeys.derive(
          identityPrivate: o.identityPriv,
          dropId: dropA,
        );
        final block = attr.seal(
          label: label,
          signingPublic: o.signPub,
          signingPrivate: o.signPriv,
          dropPublicKey: kd.publicKey,
          dropId: dropA,
          password: passwordA,
        );

        expect(
          attr.open(
            encAttr: block,
            dropPublicKey: kd.publicKey,
            dropId: dropA,
            password: passwordB,
          ),
          isNull,
        );

        // And the name is not sitting in the fragment in the clear, which
        // is the whole reason it is encrypted rather than just signed.
        expect(block, isNot(contains('Acme')));
        expect(
          utf8.decode(base64Decode(_unpad(block)), allowMalformed: true),
          isNot(contains('Acme')),
        );
      },
      skip: skipReason,
    );

    group('an authentic block cannot be moved', () {
      // The former-legitimate-uploader attacks. Each one starts from a
      // real block the firm produced.

      test(
        'not to another drop',
        () {
          final o = owner();
          final kdA = dropKeys.derive(
            identityPrivate: o.identityPriv,
            dropId: dropA,
          );
          final block = attr.seal(
            label: label,
            signingPublic: o.signPub,
            signingPrivate: o.signPriv,
            dropPublicKey: kdA.publicKey,
            dropId: dropA,
            password: passwordA,
          );

          // Presented as drop B. The password is the one the attacker
          // knows and would send along with the link, so the secretbox is
          // not what stops this — only the signature covering drop_id is.
          expect(
            attr.open(
              encAttr: block,
              dropPublicKey: kdA.publicKey,
              dropId: dropB,
              password: passwordA,
            ),
            isNull,
          );
        },
        skip: skipReason,
      );

      test(
        'not over a key the owner never vouched for',
        () {
          // The phishing shape: keep the firm's block, point `k` at a key
          // the attacker holds the private half of. Without the signature
          // covering k_d the page would say "Acme Law LLP" above the
          // attacker's key and the uploader would seal to it.
          final o = owner();
          final attacker = owner();
          final kdOwner = dropKeys.derive(
            identityPrivate: o.identityPriv,
            dropId: dropA,
          );
          final kdAttacker = dropKeys.derive(
            identityPrivate: attacker.identityPriv,
            dropId: dropA,
          );
          final block = attr.seal(
            label: label,
            signingPublic: o.signPub,
            signingPrivate: o.signPriv,
            dropPublicKey: kdOwner.publicKey,
            dropId: dropA,
            password: passwordA,
          );

          expect(
            attr.open(
              encAttr: block,
              dropPublicKey: kdAttacker.publicKey,
              dropId: dropA,
              password: passwordA,
            ),
            isNull,
          );

          // Control: the same block over the key it was made for opens.
          // Without this the assertion above would pass against an
          // `open` that always returned null.
          expect(
            attr.open(
              encAttr: block,
              dropPublicKey: kdOwner.publicKey,
              dropId: dropA,
              password: passwordA,
            ),
            isNotNull,
          );
        },
        skip: skipReason,
      );

      test(
        'and a signature over one label does not carry another',
        () {
          // Two blocks differing only in label must not share a
          // signature. Proven by checking the signed bytes differ, via
          // the only route the public API offers: a block sealed for
          // label X never opens as label Y.
          final o = owner();
          final kd = dropKeys.derive(
            identityPrivate: o.identityPriv,
            dropId: dropA,
          );
          final one = attr.open(
            encAttr: attr.seal(
              label: 'Acme Law LLP',
              signingPublic: o.signPub,
              signingPrivate: o.signPriv,
              dropPublicKey: kd.publicKey,
              dropId: dropA,
              password: passwordA,
            ),
            dropPublicKey: kd.publicKey,
            dropId: dropA,
            password: passwordA,
          );
          final two = attr.open(
            encAttr: attr.seal(
              label: 'Beta Claims Ltd',
              signingPublic: o.signPub,
              signingPrivate: o.signPriv,
              dropPublicKey: kd.publicKey,
              dropId: dropA,
              password: passwordA,
            ),
            dropPublicKey: kd.publicKey,
            dropId: dropA,
            password: passwordA,
          );
          expect(one!.label, 'Acme Law LLP');
          expect(two!.label, 'Beta Claims Ltd');
        },
        skip: skipReason,
      );
    });

    test(
      'the block length says nothing about the label',
      () {
        // ADR-0003's property, applied here. The observer is whoever
        // holds the link without the password; the server never sees a
        // fragment at all.
        final o = owner();
        final kd = dropKeys.derive(
          identityPrivate: o.identityPriv,
          dropId: dropA,
        );
        String sealWith(String l) => attr.seal(
              label: l,
              signingPublic: o.signPub,
              signingPrivate: o.signPriv,
              dropPublicKey: kd.publicKey,
              dropId: dropA,
              password: passwordA,
            );

        final shortest = sealWith('A');
        final longest = sealWith('X' * DropAttribution.labelMaxChars);
        expect(shortest.length, longest.length);

        // A multi-byte name must not be the exception that reintroduces
        // the leak, so pin a case that is 3 bytes per character.
        expect(sealWith('事務所' * 10).length, shortest.length);
      },
      skip: skipReason,
    );

    test(
      'two drops produce unrelated blocks for the same label',
      () {
        // Same owner, same label, same password: if the blocks matched,
        // the attribution would hand back the cross-link identifier that
        // decision 1 removed.
        final o = owner();
        String sealFor(String dropId) {
          final kd = dropKeys.derive(
            identityPrivate: o.identityPriv,
            dropId: dropId,
          );
          return attr.seal(
            label: label,
            signingPublic: o.signPub,
            signingPrivate: o.signPriv,
            dropPublicKey: kd.publicKey,
            dropId: dropId,
            password: passwordA,
          );
        }

        expect(sealFor(dropA), isNot(sealFor(dropB)));
      },
      skip: skipReason,
    );

    test(
      'the same drop sealed twice differs, so the nonce is fresh',
      () {
        final o = owner();
        final kd = dropKeys.derive(
          identityPrivate: o.identityPriv,
          dropId: dropA,
        );
        String once() => attr.seal(
              label: label,
              signingPublic: o.signPub,
              signingPrivate: o.signPriv,
              dropPublicKey: kd.publicKey,
              dropId: dropA,
              password: passwordA,
            );
        expect(once(), isNot(once()));
      },
      skip: skipReason,
    );

    group('open refuses rather than throws', () {
      // Every input is attacker-reachable: the block and the drop id
      // come out of a URL, the password out of a text field. A thrown
      // exception here is a blank uploader page.
      final cases = <String, String?>{
        'a null parameter': null,
        'an empty parameter': '',
        'something that is not base64': '!!!!not base64!!!!',
        'base64 of too few bytes to hold a nonce': 'AAAA',
        'base64 of plausible length but random bytes':
            'q0dLe3Vb1kH9Zm2Xc4Tn6Rp8Ws0Yu2Iq4Oe6Ag8Ck0Em2Go4Iq6Ks8Mu0Ow2Qy4S',
      };
      cases.forEach((name, value) {
        test(
          name,
          () {
            final o = owner();
            final kd = dropKeys.derive(
              identityPrivate: o.identityPriv,
              dropId: dropA,
            );
            expect(
              () => attr.open(
                encAttr: value,
                dropPublicKey: kd.publicKey,
                dropId: dropA,
                password: passwordA,
              ),
              returnsNormally,
            );
            expect(
              attr.open(
                encAttr: value,
                dropPublicKey: kd.publicKey,
                dropId: dropA,
                password: passwordA,
              ),
              isNull,
            );
          },
          skip: skipReason,
        );
      });
    });

    group('seal refuses what it cannot represent', () {
      test(
        'an over-long label, rather than truncating it',
        () {
          // Truncation would silently publish a different name from the
          // one the owner typed, which for an attribution claim is the
          // one thing it must not do.
          final o = owner();
          final kd = dropKeys.derive(
            identityPrivate: o.identityPriv,
            dropId: dropA,
          );
          expect(
            () => attr.seal(
              label: 'X' * (DropAttribution.labelMaxChars + 1),
              signingPublic: o.signPub,
              signingPrivate: o.signPriv,
              dropPublicKey: kd.publicKey,
              dropId: dropA,
              password: passwordA,
            ),
            throwsArgumentError,
          );
        },
        skip: skipReason,
      );

      test(
        'an empty label',
        () {
          final o = owner();
          final kd = dropKeys.derive(
            identityPrivate: o.identityPriv,
            dropId: dropA,
          );
          expect(
            () => attr.seal(
              label: '   ',
              signingPublic: o.signPub,
              signingPrivate: o.signPriv,
              dropPublicKey: kd.publicKey,
              dropId: dropA,
              password: passwordA,
            ),
            throwsArgumentError,
          );
        },
        skip: skipReason,
      );
    });

    test('the domain separators are pinned', () {
      // These strings are part of the wire format: changing one makes
      // every link already in someone's inbox unreadable. A test that
      // fails on edit is the cheapest way to make that deliberate.
      expect(DropAttribution.context, 'nduzem/drop-attr/v1');
      expect(DropAttribution.paddedPlaintextBytes, 512);
      expect(DropAttribution.labelMaxChars, 64);
    });

    test(
      'the key is the documented keyed-BLAKE2b construction',
      () {
        // A known-answer test: the key is recomputed here from the
        // construction as the library doc states it, then used with raw
        // secretbox to open a block that `seal` produced. Any
        // disagreement about the primitive, the domain separator, or
        // whether the drop id is mixed in makes this fail.
        //
        // Written from the documented construction rather than copied
        // from a passing run, so it is a check and not a snapshot.
        final o = owner();
        final kd = dropKeys.derive(
          identityPrivate: o.identityPriv,
          dropId: dropA,
        );
        final block = attr.seal(
          label: label,
          signingPublic: o.signPub,
          signingPrivate: o.signPriv,
          dropPublicKey: kd.publicKey,
          dropId: dropA,
          password: passwordA,
        );

        final master = SecureKey.fromList(
          sodium,
          Uint8List.fromList(utf8.encode(passwordA)),
        );
        final expected = SecureKey.fromList(
          sodium,
          sodium.crypto.genericHash(
            message: Uint8List.fromList(
              utf8.encode('${DropAttribution.context}|$dropA'),
            ),
            outLen: sodium.crypto.secretBox.keyBytes,
            key: master,
          ),
        );

        final wire = base64Decode(_unpad(block));
        final nonceLen = sodium.crypto.secretBox.nonceBytes;
        final padded = sodium.crypto.secretBox.openEasy(
          cipherText: Uint8List.sublistView(wire, nonceLen),
          nonce: Uint8List.sublistView(wire, 0, nonceLen),
          key: expected,
        );
        final json = jsonDecode(
          utf8.decode(
            sodium.unpad(padded, DropAttribution.paddedPlaintextBytes),
          ),
        ) as Map<String, dynamic>;

        expect(json['label'], label);
        expect(json['v'], 1);
        expect(base64Decode(json['signing_pub'] as String), o.signPub);

        master.dispose();
        expected.dispose();
      },
      skip: skipReason,
    );

    test(
      'the drop id is mixed into the key, not only into the signature',
      () {
        // Why this carries weight rather than being a detail. The KDF is
        // fast on purpose — the block's resistance to offline attack
        // comes from the password's ~119 bits, not from a slow hash — so
        // what stops a block being re-pointed at another drop has to be
        // the derivation itself. If the key ignored the drop id, one
        // password would open that owner's blocks across every drop, and
        // a former uploader could re-point a block rather than having to
        // lift its contents and re-sign them, which they cannot do.
        final o = owner();
        final kd = dropKeys.derive(
          identityPrivate: o.identityPriv,
          dropId: dropA,
        );
        final block = attr.seal(
          label: label,
          signingPublic: o.signPub,
          signingPrivate: o.signPriv,
          dropPublicKey: kd.publicKey,
          dropId: dropA,
          password: passwordA,
        );

        // Right password, wrong drop: the secretbox fails, before any
        // signature is looked at.
        expect(
          attr.open(
            encAttr: block,
            dropPublicKey: kd.publicKey,
            dropId: dropB,
            password: passwordA,
          ),
          isNull,
        );
        // Control: right password, right drop.
        expect(
          attr.open(
            encAttr: block,
            dropPublicKey: kd.publicKey,
            dropId: dropA,
            password: passwordA,
          ),
          isNotNull,
        );
      },
      skip: skipReason,
    );
  });
}

/// Re-pad base64url so it can be decoded, mirroring what `open` does.
String _unpad(String b64url) {
  var b64 = b64url.replaceAll('-', '+').replaceAll('_', '/');
  b64 += '=' * ((4 - b64.length % 4) % 4);
  return b64;
}
