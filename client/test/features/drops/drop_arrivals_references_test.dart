// The owner's side of the reference fields (ADR-0041 decision 3).
//
// This is the view the whole feature exists for. A firm collecting ten
// files for one matter sees ten filenames and nothing else; the first
// question about every one of them is "which client is this?", and the
// answer is supposed to be on this row.
//
// Two things are checked here that nothing else can check.
//
// The row has to LAY OUT. The references go inside a `ListTile`'s
// subtitle, which is a constrained slot, and four of them plus the
// expiry line is more than that slot was built for. A Flutter overflow
// is a test failure, so pumping the populated screen is the assertion.
//
// And the values are A STRANGER'S TEXT ON THE OWNER'S SCREEN. The
// uploader's page caps and strips what it sends, but `enc_header` only
// proves whoever wrote it held K_file, not that they used our client.
// So the owner's screen sanitises again, and the test for that is a
// header built by hand with the things a hand-built header would carry.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/api/drops_api.dart';
import 'package:nduzem/crypto/envelope.dart';
import 'package:nduzem/features/auth/auth_providers.dart';
import 'package:nduzem/features/auth/auth_repository.dart';
import 'package:nduzem/features/drops/drop_arrivals_screen.dart';
import 'package:nduzem/features/drops/drop_fields.dart';
import 'package:nduzem/features/transfers/envelope_peek.dart';

class _StubSession extends AuthNotifier {
  @override
  Future<AuthSession?> build() async => const AuthSession(
        userId: 'u-1',
        email: 'owner@example.com',
        handle: 'owner',
        fingerprint: 'ff',
        mfaEnabled: false,
      );
}

class _FakeApi implements DropsApi {
  _FakeApi(this._arrivals);
  final DropArrivals _arrivals;

  @override
  Future<DropArrivals> arrivals(String dropId) async => _arrivals;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

/// Returns one fixed header for every arrival, standing in for the
/// on-device decryption the real screen does.
class _FakePeek implements EnvelopePeek {
  _FakePeek(this._header);
  final DecryptedHeader? _header;

  @override
  Future<DecryptedHeader?> peek({
    required String userId,
    required String? wrappedKeyB64,
    required String encHeaderB64,
    required int cryptoSuite,
    String? dropId,
  }) async =>
      _header;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

void main() {
  DropArrivals arrivals({int items = 1}) => DropArrivals(
        dropId: 'd-1',
        label: 'Smith matter',
        uploadsUsed: items,
        maxUploads: 10,
        state: DropState.open,
        items: [
          for (var i = 0; i < items; i++)
            DropArrival(
              transferId: 't-$i',
              encHeaderB64: 'irrelevant',
              wrappedKeyB64: 'irrelevant',
              cryptoSuite: 1,
              byteCount: 1024 * 1024,
              status: 'uploaded',
              createdAt: DateTime.now(),
              expiresAt: DateTime.now().add(const Duration(days: 6)),
            ),
        ],
      );

  DecryptedHeader header(List<HeaderField> fields) => DecryptedHeader(
        filename: 'passport.pdf',
        mime: 'application/pdf',
        plaintextLength: 1024,
        blobSha256Hex: 'a' * 64,
        fields: fields,
      );

  Future<void> pump(
    WidgetTester tester, {
    required DecryptedHeader? opened,
    int items = 1,
  }) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authSessionProvider.overrideWith(_StubSession.new),
          dropsApiProvider.overrideWith(
            (ref) async => _FakeApi(arrivals(items: items)),
          ),
          envelopePeekProvider.overrideWith((ref) async => _FakePeek(opened)),
        ],
        child: const MaterialApp(home: DropArrivalsScreen(dropId: 'd-1')),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('references on an arrival', () {
    testWidgets('are shown beside the file they arrived with', (tester) async {
      await pump(
        tester,
        opened: header(const [
          HeaderField(label: 'Matter number', value: 'ACME-2231'),
          HeaderField(label: 'Client', value: 'Mrs A. Smith'),
        ]),
      );

      expect(find.textContaining('passport.pdf'), findsOneWidget);
      expect(find.text('Matter number: ACME-2231'), findsOneWidget);
      expect(find.text('Client: Mrs A. Smith'), findsOneWidget);
    });

    testWidgets('a full set of references still lays out', (tester) async {
      // The layout assertion. Four references plus the expiry line go
      // into a ListTile subtitle, which is a constrained slot; an
      // overflow here is a Flutter error and therefore a failure.
      await pump(
        tester,
        items: 3,
        opened: header(const [
          HeaderField(label: 'Matter number', value: 'ACME-2231-B'),
          HeaderField(label: 'Client reference', value: 'Mrs A. Smith'),
          HeaderField(label: 'Document type', value: 'Signed contract'),
          HeaderField(label: 'Notes', value: 'Pages 4 and 5 are initialled'),
        ]),
      );

      expect(
        find.text('Notes: Pages 4 and 5 are initialled'),
        findsNWidgets(3),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('a row with no references looks as it always did', (
      tester,
    ) async {
      // The negative control. Every arrival from before this change,
      // and every link that asked for nothing, lands here.
      await pump(tester, opened: header(const []));

      expect(find.textContaining('passport.pdf'), findsOneWidget);
      expect(find.textContaining(':'), findsNothing);
    });

    testWidgets('an unopenable envelope still shows a usable row', (
      tester,
    ) async {
      // Keys from another device. The screen has always fallen back to
      // size-only here, and adding references must not turn that into a
      // broken row.
      await pump(tester, opened: null);

      expect(find.textContaining('File'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a hand-built header cannot flood the row', (tester) async {
      // The count is bounded on display, not in the envelope. A link
      // can only ask for four, but the header is written by the
      // uploader, and fifty lines on one row would push every other
      // arrival off the screen.
      await pump(
        tester,
        opened: header([
          for (var i = 0; i < 50; i++)
            HeaderField(label: 'Ref $i', value: 'value $i'),
        ]),
      );

      expect(find.text('Ref 0: value 0'), findsOneWidget);
      expect(
        find.text('Ref $dropFieldsMax: value $dropFieldsMax'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('a hand-built header cannot restyle the row', (tester) async {
      // `enc_header` proves knowledge of K_file and nothing about which
      // client wrote it, so the value is sanitised where it is
      // displayed rather than trusted. A newline would otherwise turn
      // one row into several and push the expiry out of view.
      String ch(int c) => String.fromCharCode(c);
      await pump(
        tester,
        opened: header([
          HeaderField(
            label: 'Matter',
            value: 'ACME\n\n${ch(0x202e)}0001${ch(0x200b)}',
          ),
        ]),
      );

      expect(find.text('Matter: ACME 0001'), findsOneWidget);
      expect(find.textContaining('\n', findRichText: true), findsNothing);
    });
  });
}
