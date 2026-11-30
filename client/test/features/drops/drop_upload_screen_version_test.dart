// The uploader page's handling of the drop fragment version
// (ADR-0041 decision 1).
//
// WHY THIS FILE EXISTS. `classifyDropLinkVersion` is unit-tested beside
// the link builder, but a correct classifier wired up in the wrong
// order would still ship the bug it exists to prevent. A v1 link's `k`
// parameter is a perfectly well-formed X25519 public key, so every
// other check on this page passes: the key decodes, the drop is open,
// the file encrypts, `/commit` succeeds, and the uploader is told their
// document was delivered. The owner then holds ciphertext sealed to a
// key their client no longer derives.
//
// Telling someone a document arrived when it cannot be opened is the
// worst outcome this page can produce — worse than refusing a link that
// would have worked, because the uploader acts on it and stops. So the
// version check has to come first, and that ordering is what these
// tests pin down.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/features/auth/auth_providers.dart';
import 'package:nduzem/features/drops/drop_upload_screen.dart';

void main() {
  // A real 32-byte key, base64url without padding, exactly as
  // `buildDropUploadUrl` writes it. The point of using a valid one is
  // that the key check must NOT be what rejects these links.
  final validKey = base64Encode(List<int>.filled(32, 7))
      .replaceAll('+', '-')
      .replaceAll('/', '_')
      .replaceAll('=', '');

  /// Pump the page and report whether it asked the server about the drop.
  ///
  /// The service provider is overridden with one that records being
  /// read and then fails. Recording is the assertion; failing keeps the
  /// test off the network and is swallowed by the screen's own error
  /// handling, which is what a real unreachable service does too.
  Future<bool> pump(
    WidgetTester tester, {
    required String? versionParam,
    required String? dropKeyParam,
  }) async {
    var askedServer = false;
    tester.view.physicalSize = const Size(1200, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dropUploadServiceProvider.overrideWith((ref) async {
            askedServer = true;
            throw StateError('no service in this test');
          }),
        ],
        child: MaterialApp(
          home: DropUploadScreen(
            dropId: 'd-1',
            dropKeyParam: dropKeyParam,
            versionParam: versionParam,
          ),
        ),
      ),
    );
    await tester.pump();
    return askedServer;
  }

  final outOfDate = find.textContaining('out of date');
  final needsNewer = find.textContaining('needs a newer version');
  final incomplete = find.textContaining('incomplete');

  testWidgets('a v1 link is refused, not honoured', (tester) async {
    // No `v` at all is the signature of a v1 link.
    await pump(tester, versionParam: null, dropKeyParam: validKey);

    expect(outOfDate, findsOneWidget);
    // It must say what to do next. "Ask for a new link" is actionable;
    // an error code is not.
    expect(find.textContaining('the person who sent it'), findsOneWidget);
    // And it must not claim anything was delivered.
    expect(find.textContaining('Sent'), findsNothing);
  });

  testWidgets('the version refusal wins over the key check', (tester) async {
    // The ordering property. Both conditions hold at once: the version
    // is v1 AND the key is absent. If the key check ran first the page
    // would say "incomplete", sending the uploader to re-copy a link
    // that is not going to work however carefully they copy it.
    await pump(tester, versionParam: null, dropKeyParam: null);

    expect(outOfDate, findsOneWidget);
    expect(incomplete, findsNothing);
  });

  testWidgets('an unknown version is refused rather than guessed',
      (tester) async {
    await pump(tester, versionParam: '3', dropKeyParam: validKey);

    expect(needsNewer, findsOneWidget);
    expect(outOfDate, findsNothing);
  });

  testWidgets('a current link reaches neither refusal', (tester) async {
    // The negative control. Without it every assertion above could pass
    // against a page that refuses everything.
    await pump(tester, versionParam: '2', dropKeyParam: validKey);

    expect(outOfDate, findsNothing);
    expect(needsNewer, findsNothing);
    expect(incomplete, findsNothing);
  });

  testWidgets('a current link with a stripped key still says incomplete',
      (tester) async {
    // Mail clients and chat apps do strip fragments. This path must
    // survive the version check being added in front of it.
    await pump(tester, versionParam: '2', dropKeyParam: null);

    expect(incomplete, findsOneWidget);
    expect(outOfDate, findsNothing);
  });

  group('a refused link does not touch the server', () {
    // `GET /v1/uploads/{id}` is IP-rate-limited for anonymous callers,
    // and the refusal is decided entirely from the URL. Asking anyway
    // spends that budget on an answer that changes nothing, and hands
    // the server a drop id it had no other way to learn — for an upload
    // that is never going to happen.
    testWidgets('not for a v1 link', (tester) async {
      final asked =
          await pump(tester, versionParam: null, dropKeyParam: validKey);
      expect(asked, isFalse);
    });

    testWidgets('not for an unknown version', (tester) async {
      final asked =
          await pump(tester, versionParam: '9', dropKeyParam: validKey);
      expect(asked, isFalse);
    });

    testWidgets('not for a link with no key', (tester) async {
      final asked = await pump(tester, versionParam: '2', dropKeyParam: null);
      expect(asked, isFalse);
    });

    testWidgets('but does for a link it can use', (tester) async {
      // The control again: if this were also false the three above
      // would be measuring a page that never calls the server at all.
      final asked =
          await pump(tester, versionParam: '2', dropKeyParam: validKey);
      expect(asked, isTrue);
    });
  });
}
