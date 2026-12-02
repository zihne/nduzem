// The uploader page's attribution line (ADR-0041 decision 2).
//
// WHY THIS IS TESTED AT THE WIDGET LEVEL AND NOT ONLY IN CRYPTO. The
// block's cryptography is covered in test/crypto/drop_attribution_test.
// What those tests cannot see is the sentence a human reads. This page
// is telling someone it is safe to upload a passport, and the claim it
// is entitled to make is narrow: the link came from whoever sent you
// the password. If the wording drifts to "verified" the crypto is still
// correct and the product has started lying, so the copy is asserted
// here as a property, not just rendered.
//
// The second thing only a widget test can catch is the failure
// direction. A password that does not open the block, and a link with
// no block at all, must look identical — nothing. Anything that
// distinguishes them turns the page into an oracle telling a
// link-holder when a guess was close.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nduzem/api/drop_uploads_api.dart';
import 'package:nduzem/crypto/drop_attribution.dart';
import 'package:nduzem/crypto/drop_key.dart';
import 'package:nduzem/crypto/keys.dart';
import 'package:nduzem/features/auth/auth_providers.dart';
import 'package:nduzem/features/drops/drop_upload_screen.dart';
import 'package:nduzem/features/drops/drop_upload_service.dart';
import 'package:sodium_libs/sodium_libs.dart';

import '../../crypto/sodium_test_support.dart';

class _FakeService extends Mock implements DropUploadService {}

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

  const dropId = '11111111-2222-3333-4444-555555555555';
  const otherDropId = '66666666-7777-8888-9999-000000000000';
  const password = 'K7M2-PQRX-39TB-W8QD-R4MN-5CHP';
  const ownerName = 'Acme Law LLP';

  String b64url(Uint8List b) => base64Encode(
        b,
      ).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');

  /// Pump the page with a live service that reports the drop open, so
  /// the password field and the attribution line are actually reached.
  Future<void> pump(
    WidgetTester tester, {
    required String dropKeyParam,
    required String? attrParam,
    String? type,
  }) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final service = _FakeService();
    when(() => service.info(any())).thenAnswer(
      (_) async => const DropUploadInfo(
        open: true,
        maxBytes: 100 * 1024 * 1024,
        passwordRequired: true,
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dropUploadServiceProvider.overrideWith((ref) async => service),
          sodiumProvider.overrideWith((ref) async => sodium),
        ],
        child: MaterialApp(
          home: DropUploadScreen(
            dropId: dropId,
            dropKeyParam: dropKeyParam,
            versionParam: '2',
            attrParam: attrParam,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    if (type != null) {
      await tester.enterText(find.byType(TextField).first, type);
      // No debounce to wait out — the derivation is a single keyed
      // BLAKE2b — but it still resolves through a FutureProvider, so
      // the frame has to settle before the line is on screen.
      await tester.pumpAndSettle();
    }
  }

  /// An owner plus a link for [forDropId], attributed or not.
  ({String keyParam, String? attrParam}) link({
    required bool attributed,
    String forDropId = dropId,
    String label = ownerName,
  }) {
    final kp = keys.generate();
    final kd = dropKeys.derive(
      identityPrivate: kp.identityPrivate,
      dropId: forDropId,
    );
    return (
      keyParam: b64url(kd.publicKey),
      attrParam: attributed
          ? attr.seal(
              label: label,
              signingPublic: kp.signingPublic,
              signingPrivate: kp.signingPrivate,
              dropPublicKey: kd.publicKey,
              dropId: forDropId,
              password: password,
            )
          : null,
    );
  }

  group(
    'attribution on the uploader page',
    () {
      testWidgets('the right password reveals who made the link',
          (tester) async {
        final l = link(attributed: true);
        await pump(
          tester,
          dropKeyParam: l.keyParam,
          attrParam: l.attrParam,
          type: password,
        );

        expect(
          find.textContaining(ownerName, findRichText: true),
          findsWidgets,
        );
      });

      testWidgets('and says exactly what that does and does not mean', (
        tester,
      ) async {
        // The property, not the prose: the page may explain the limit in
        // whatever words, but it must never claim a verification it has not
        // performed. The signing key came out of the block itself.
        final l = link(attributed: true);
        await pump(
          tester,
          dropKeyParam: l.keyParam,
          attrParam: l.attrParam,
          type: password,
        );

        expect(
          find.textContaining('not a check of who they are'),
          findsOneWidget,
        );
        for (final forbidden in [
          'Verified',
          'verified',
          'Confirmed identity',
        ]) {
          expect(
            find.textContaining(forbidden, findRichText: true),
            findsNothing,
            reason: 'the page must not claim "$forbidden" — the block proves '
                'control of the password channel and nothing wider',
          );
        }
      });

      group('a name is shown only when it is earned', () {
        testWidgets('not for a wrong password', (tester) async {
          final l = link(attributed: true);
          await pump(
            tester,
            dropKeyParam: l.keyParam,
            attrParam: l.attrParam,
            type: 'WRON-GPAS-SWRD-XXXX-YYYY-ZZZZ',
          );

          expect(
            find.textContaining(ownerName, findRichText: true),
            findsNothing,
          );
          expect(find.textContaining('This link was created by'), findsNothing);
        });

        testWidgets('and not before a password is typed', (tester) async {
          final l = link(attributed: true);
          await pump(tester, dropKeyParam: l.keyParam, attrParam: l.attrParam);

          expect(
            find.textContaining(ownerName, findRichText: true),
            findsNothing,
          );
        });

        testWidgets('a wrong password looks exactly like a link with no block',
            (
          tester,
        ) async {
          // The oracle property. Both states render the same absence, so a
          // link-holder grinding passwords learns nothing from the page
          // about whether a guess was close.
          final attributed = link(attributed: true);
          await pump(
            tester,
            dropKeyParam: attributed.keyParam,
            attrParam: attributed.attrParam,
            type: 'WRON-GPAS-SWRD-XXXX-YYYY-ZZZZ',
          );
          final wrongPassword =
              find.textContaining('created by').evaluate().length;

          final plain = link(attributed: false);
          await pump(
            tester,
            dropKeyParam: plain.keyParam,
            attrParam: null,
            type: password,
          );
          final noBlock = find.textContaining('created by').evaluate().length;

          expect(wrongPassword, noBlock);
          expect(wrongPassword, 0);
        });

        testWidgets('and still appears when the field changes mid-resolve',
            (tester) async {
          // The fast-typist case. Resolution is single-flight, so an
          // attempt arriving while another is in flight is skipped — and
          // if the skipped one was the last keystroke, a CORRECT password
          // would show no name, which is indistinguishable from a wrong
          // one. Two edits with no settle between them is the closest a
          // widget test gets to that race.
          final l = link(attributed: true);
          await pump(tester, dropKeyParam: l.keyParam, attrParam: l.attrParam);

          await tester.enterText(find.byType(TextField).first, 'K7M2-PQRX');
          await tester.enterText(find.byType(TextField).first, password);
          await tester.pumpAndSettle();

          expect(
            find.textContaining(ownerName, findRichText: true),
            findsWidgets,
            reason: 'the final password was dropped by the single-flight guard',
          );
        });

        testWidgets('not for a block minted for a different drop',
            (tester) async {
          // The transplant attack, end to end through the UI this time: a
          // real block from another of the owner's drops, attached to this
          // link. The crypto test proves `open` refuses it; this proves the
          // page does not render a name anyway.
          final other = link(attributed: true, forDropId: otherDropId);
          await pump(
            tester,
            dropKeyParam: other.keyParam,
            attrParam: other.attrParam,
            type: password,
          );

          expect(
            find.textContaining(ownerName, findRichText: true),
            findsNothing,
          );
        });
      });

      group('the line that says a name is waiting', () {
        // WHY THIS EXISTS AT ALL. The reference labels come out of the
        // fragment in the clear and render on load; the name does not,
        // because it is sealed under the password. Without this line a
        // link carrying both draws a page that looks finished with the
        // name simply missing, and the uploader cannot tell a feature
        // waiting on them from a broken one. That was reported from a
        // real link.
        const waiting = 'chose to show you their name';

        testWidgets('is there before a password is typed', (tester) async {
          final l = link(attributed: true);
          await pump(tester, dropKeyParam: l.keyParam, attrParam: l.attrParam);

          expect(find.textContaining(waiting), findsOneWidget);
          // And it does not pre-empt the thing it is describing.
          expect(
            find.textContaining(ownerName, findRichText: true),
            findsNothing,
          );
        });

        testWidgets('is absent on a link that carries no name', (tester) async {
          // The negative control. Most links are unattributed, and this
          // line must not appear on a page where nothing is waiting.
          final l = link(attributed: false);
          await pump(tester, dropKeyParam: l.keyParam, attrParam: null);

          expect(find.textContaining(waiting), findsNothing);
        });

        testWidgets('gives way to the name once the password opens it', (
          tester,
        ) async {
          final l = link(attributed: true);
          await pump(
            tester,
            dropKeyParam: l.keyParam,
            attrParam: l.attrParam,
            type: password,
          );

          expect(find.textContaining('This link was created by'), findsWidgets);
          expect(
            find.textContaining(waiting),
            findsNothing,
            reason: 'the promise and its fulfilment must not both be on screen',
          );
        });

        testWidgets('a wrong password leaves it exactly as an untyped one', (
          tester,
        ) async {
          // THE ORACLE PROPERTY, for the new line rather than the name.
          // The whole reason this is safe to show is that it keys on the
          // presence of `a` and nothing else. If anyone ever makes it
          // depend on whether the block OPENS, the page starts telling a
          // password grinder when a guess landed.
          final l = link(attributed: true);

          await pump(tester, dropKeyParam: l.keyParam, attrParam: l.attrParam);
          final untyped = find.textContaining(waiting).evaluate().length;

          await pump(
            tester,
            dropKeyParam: l.keyParam,
            attrParam: l.attrParam,
            type: 'WRON-GPAS-SWRD-XXXX-YYYY-ZZZZ',
          );
          final wrong = find.textContaining(waiting).evaluate().length;

          expect(wrong, untyped);
          expect(wrong, 1);
        });

        testWidgets('stays put on a block this link cannot open', (
          tester,
        ) async {
          // Same property from the other side: a real block minted for a
          // different drop, with the right password. The line is still
          // there because `a` is still there, and no name appears. It
          // promises that a name was attached, not that it is good.
          final other = link(attributed: true, forDropId: otherDropId);
          await pump(
            tester,
            dropKeyParam: other.keyParam,
            attrParam: other.attrParam,
            type: password,
          );

          expect(find.textContaining(waiting), findsOneWidget);
          expect(
            find.textContaining(ownerName, findRichText: true),
            findsNothing,
          );
        });

        testWidgets('does not stand between the uploader and sending', (
          tester,
        ) async {
          // The page's actual job, on a link where the name is still
          // sealed. Nothing here may gate the file picker.
          final l = link(attributed: true);
          await pump(tester, dropKeyParam: l.keyParam, attrParam: l.attrParam);

          expect(find.text('Send a file'), findsOneWidget);
          expect(find.textContaining('Choose files'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      });

      testWidgets('an attributed link still uploads like any other', (
        tester,
      ) async {
        // The negative control for the whole file. Attribution is an extra
        // line on the page and must not gate the page's actual job, so the
        // password field and the file picker are still there.
        final l = link(attributed: true);
        await pump(
          tester,
          dropKeyParam: l.keyParam,
          attrParam: l.attrParam,
          type: password,
        );

        expect(find.text('Send a file'), findsOneWidget);
        expect(find.textContaining('Choose files'), findsOneWidget);
        expect(find.byType(TextField), findsWidgets);
      });
    },
    skip: skipReason,
  );
}
