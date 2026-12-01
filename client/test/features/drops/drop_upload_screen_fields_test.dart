// The reference form on the uploader's page (ADR-0041 decision 3).
//
// WHY THIS IS A WIDGET TEST AND NOT ONLY A FORMAT TEST. The encoding is
// covered in drop_fields_test.dart and the envelope in
// drop_upload_service_test.dart. What neither can see is that this page
// renders text somebody else wrote.
//
// Every label here comes out of a link. Anyone can register an account,
// create a drop and label a field whatever they like, and the page it
// appears on carries our name and is shown to someone who arrived from
// an email and has never heard of us. That makes an unguarded form here
// the most convincing phishing surface the product has. Two things keep
// it honest, and both are asserted below as properties rather than
// prose: the fixed caption saying who asked and that a password is never
// one of the answers, and the fact that no label can be made to render
// as anything but one short line.
//
// The other half is that none of it may stand between the uploader and
// sending the file. A form that gates the Send button would stop a
// client who does not know their own matter number, and they would go
// back to emailing the document.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:nduzem/api/drop_uploads_api.dart';
import 'package:nduzem/crypto/drop_key.dart';
import 'package:nduzem/crypto/keys.dart';
import 'package:nduzem/features/auth/auth_providers.dart';
import 'package:nduzem/features/drops/drop_fields.dart';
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
  late final KeypairGenerator keys;
  late final DropKeys dropKeys;
  if (maybeSodium != null) {
    sodium = maybeSodium;
    keys = KeypairGenerator(maybeSodium);
    dropKeys = DropKeys(maybeSodium);
  }

  const dropId = '11111111-2222-3333-4444-555555555555';

  String b64url(Uint8List b) => base64Encode(
        b,
      ).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');

  /// A usable `k` for this drop, so the page gets past its own checks
  /// and reaches the form.
  String keyParam() {
    final kp = keys.generate();
    return b64url(
      dropKeys
          .derive(identityPrivate: kp.identityPrivate, dropId: dropId)
          .publicKey,
    );
  }

  /// A raw `f` parameter, bypassing the encoder, for the links a
  /// hostile or buggy client would write.
  String rawFields(Object labels) =>
      base64Url.encode(utf8.encode(jsonEncode(labels))).replaceAll('=', '');

  Future<void> pump(WidgetTester tester, {required String? fieldsParam}) async {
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
            dropKeyParam: keyParam(),
            versionParam: '2',
            fieldsParam: fieldsParam,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group(
    'the reference form',
    () {
      testWidgets('shows what the owner asked for, in order', (tester) async {
        await pump(
          tester,
          fieldsParam: encodeDropFieldLabels(['Matter number', 'Client']),
        );

        expect(find.text('Matter number'), findsOneWidget);
        expect(find.text('Client'), findsOneWidget);
        // Three fields: the password, plus one per reference.
        expect(find.byType(TextField), findsNWidgets(3));
      });

      testWidgets('says who asked, and that none of them is a password', (
        tester,
      ) async {
        // THE PROPERTY, not the prose. The wording may change; what may
        // not is that the page tells a stranger where these questions
        // came from and that it will never want a password of theirs.
        // Without it, "Confirm your email password" as a label would be
        // indistinguishable from a legitimate question.
        await pump(tester, fieldsParam: encodeDropFieldLabels(['Matter']));

        expect(
          find.textContaining('The person who asked you for this file'),
          findsOneWidget,
        );
        expect(
          find.textContaining('never ask you for one of yours'),
          findsOneWidget,
        );
      });

      testWidgets('is absent when the link asks for nothing', (tester) async {
        // The default, and most links. The page is a password box and a
        // file picker, exactly as before this feature.
        await pump(tester, fieldsParam: null);

        expect(find.byType(TextField), findsOneWidget);
        expect(
          find.textContaining('The person who asked you for this file'),
          findsNothing,
        );
        expect(find.textContaining('Choose files'), findsOneWidget);
      });

      testWidgets('an attributed link still uploads like any other', (
        tester,
      ) async {
        // The negative control for the whole file. The form is an extra
        // card on the page and must not gate the page's actual job.
        await pump(
          tester,
          fieldsParam: encodeDropFieldLabels(['Matter number']),
        );

        expect(find.text('Send a file'), findsOneWidget);
        expect(find.textContaining('Choose files'), findsOneWidget);
        expect(find.text('Send'), findsOneWidget);
        // Nothing typed into the references, and the only thing the
        // page still wants is a file.
        expect(find.textContaining('Choose one or more files'), findsOneWidget);
      });

      group('a link written by something other than our own client', () {
        testWidgets('a mangled parameter costs the form, not the page', (
          tester,
        ) async {
          // Mail clients mangle URLs. The page's job is to encrypt a
          // file to `k`, which needs none of this, so a broken `f` must
          // degrade to the plain page rather than to an error.
          await pump(tester, fieldsParam: '!!!not base64!!!');

          expect(find.byType(TextField), findsOneWidget);
          expect(find.text('Send a file'), findsOneWidget);
          expect(find.textContaining('Choose files'), findsOneWidget);
        });

        testWidgets('a label cannot be made to span several lines', (
          tester,
        ) async {
          // A newline in a label turns one line into several and lets a
          // short string push the rest of the page around — including
          // the caption that says not to type a password.
          await pump(
            tester,
            fieldsParam: rawFields([
              'Confirm your email\n\npassword\nfor verification',
            ]),
          );

          // Asserted both ways round, because "nothing contains a
          // newline" would also pass on a page that rendered no label
          // at all.
          final field = tester.widget<TextField>(find.byType(TextField).last);
          expect(
            field.decoration!.labelText,
            'Confirm your email password for…',
          );
          expect(
            find.textContaining('\n', findRichText: true),
            findsNothing,
            reason: 'no label may render as more than one line',
          );
        });

        testWidgets('a label cannot be longer than the cap', (tester) async {
          // Length is the other way to push the caption off the screen.
          await pump(tester, fieldsParam: rawFields(['x' * 400]));

          final field = tester.widget<TextField>(find.byType(TextField).last);
          final label = field.decoration!.labelText!;
          expect(label.runes.length, dropFieldLabelMaxChars);
          expect(label, endsWith('…'));
        });

        testWidgets('more labels than allowed are cut to the limit', (
          tester,
        ) async {
          await pump(
            tester,
            fieldsParam: rawFields(['a', 'b', 'c', 'd', 'e', 'f', 'g']),
          );
          // One password field plus at most the cap.
          expect(find.byType(TextField), findsNWidgets(dropFieldsMax + 1));
        });

        testWidgets('a label that is not a string is skipped, not shown', (
          tester,
        ) async {
          await pump(tester, fieldsParam: rawFields(['Matter', 7, null]));
          expect(find.byType(TextField), findsNWidgets(2));
          expect(find.text('Matter'), findsOneWidget);
        });
      });
    },
    skip: skipReason,
  );
}
