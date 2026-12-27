import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sodium_libs/sodium_libs.dart';

import 'package:nduzem/api/api_client.dart';
import 'package:nduzem/api/drop_uploads_api.dart';
import 'package:nduzem/crypto/envelope.dart';
import 'package:nduzem/crypto/file_crypto.dart';
import 'package:nduzem/crypto/keys.dart';
import 'package:nduzem/crypto/plaintext_source.dart';
import 'package:nduzem/crypto/sealed_box.dart';
import 'package:nduzem/crypto/suite.dart';
import 'package:nduzem/crypto/suite_keys.dart';
import 'package:nduzem/features/drops/drop_upload_service.dart';

import '../../crypto/sodium_test_support.dart';

class _FakeApi extends Mock implements DropUploadsApi {}

/// A filename too long to fit in any header. Not a file anyone has;
/// it exists to prove the size check happens before an upload slot is
/// spent rather than after the bytes have moved.
class _LongNameSource implements PlaintextSource {
  _LongNameSource(this.bytes);
  final List<int> bytes;
  @override
  int get lengthBytes => bytes.length;
  @override
  String get filename => '${'x' * 5000}.pdf';
  @override
  String? get mimeType => 'application/pdf';
  @override
  Stream<List<int>> openRead() => Stream<List<int>>.value(bytes);
}

/// Bytes in memory. `openRead()` must be re-callable per ADR-0013, and
/// a list-backed stream is.
class _MemorySource implements PlaintextSource {
  _MemorySource(this.bytes);
  final List<int> bytes;
  @override
  int get lengthBytes => bytes.length;
  @override
  String get filename => 'passport.pdf';
  @override
  String? get mimeType => 'application/pdf';
  @override
  Stream<List<int>> openRead() => Stream<List<int>>.value(bytes);
}

void main() async {
  TestWidgetsFlutterBinding.ensureInitialized();

  final maybeSodium = await tryInitSodium();
  final skipReason = sodiumSkipReason(maybeSodium);

  // Non-nullable + late: a stray run fails loudly rather than passing
  // without executing an assertion.
  late final Sodium sodium;
  late final FileCrypto fc;
  late final Envelope envelope;
  late final KeypairGenerator keys;
  late final IdentityKeypair owner;
  if (maybeSodium != null) {
    sodium = maybeSodium;
    fc = FileCrypto(sodium);
    envelope = Envelope(sodium);
    keys = KeypairGenerator(sodium);
    owner = keys.generate(); // stands in for the drop's owner
  }

  setUpAll(() => registerFallbackValue(<String, dynamic>{}));

  DropUploadService build(
    _FakeApi api, {
    http.Client? client,
    List<http.Request>? captured,
  }) =>
      DropUploadService(
        api: api,
        sodium: sodium,
        fileCrypto: fc,
        envelope: envelope,
        keys: keys,
        httpClient: client ??
            MockClient((req) async {
              captured?.add(req);
              return http.Response('', 200);
            }),
      );

  void stubOpen(_FakeApi api, {int maxBytes = 10 * 1024 * 1024}) {
    when(() => api.info(any())).thenAnswer(
      (_) async => DropUploadInfo(
        open: true,
        maxBytes: maxBytes,
        passwordRequired: true,
      ),
    );
    when(
      () => api.initiate(
        dropId: any(named: 'dropId'),
        password: any(named: 'password'),
        byteCount: any(named: 'byteCount'),
      ),
    ).thenAnswer(
      (_) async => const DropUploadTicket(
        transferId: 't-1',
        storageKey: 'blobs/x',
        uploadUrl: 'https://storage.example/put',
      ),
    );
  }

  group(
    'DropUploadService.upload',
    () {
      test('seals K_file to the OWNER key from the fragment', () async {
        // The property the whole feature rests on: only the owner's
        // private key can recover K_file. If this ever seals to
        // anything else — a server-supplied key, say — the upload stops
        // being zero-knowledge while still appearing to work.
        final api = _FakeApi();
        stubOpen(api);
        String? wrappedB64;
        String? headerB64;
        String? sigB64;
        String? ephSignPub;
        when(
          () => api.commit(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            blobSha256Hex: any(named: 'blobSha256Hex'),
            encHeaderB64: any(named: 'encHeaderB64'),
            signatureB64: any(named: 'signatureB64'),
            wrappedKeyB64: any(named: 'wrappedKeyB64'),
            senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
            senderSigningPubB64: any(named: 'senderSigningPubB64'),
            cryptoSuite: any(named: 'cryptoSuite'),
          ),
        ).thenAnswer((inv) async {
          wrappedB64 = inv.namedArguments[const Symbol('wrappedKeyB64')] as String;
          headerB64 = inv.namedArguments[const Symbol('encHeaderB64')] as String;
          sigB64 = inv.namedArguments[const Symbol('signatureB64')] as String;
          ephSignPub =
              inv.namedArguments[const Symbol('senderSigningPubB64')] as String;
          return 1234;
        });

        final out = await build(api).upload(
          dropId: 'd-1',
          password: 'K7M2-PQRX-39TB',
          source: _MemorySource(List<int>.filled(4096, 7)),
          dropKey: owner.identityPublic,
        );
        expect(out.transferId, 't-1');
        expect(out.byteCount, 1234);

        // The owner — and only the owner — can unseal it.
        final fileKey = SealedBox(sodium).sealOpen(
          ciphertext: base64Decode(wrappedB64!),
          recipientIdentityPublic: owner.identityPublic,
          recipientIdentityPrivate: owner.identityPrivate,
        );
        expect(fileKey.length, greaterThan(0));

        // And that key opens the header, so the envelope is coherent
        // rather than merely well-formed.
        //
        // Via the suite's derived header key, not K_file itself. Passing
        // K_file straight in worked only while suite 1 handed the same
        // key to both primitives; under suite 2 the header and body keys
        // are separate, which is the whole point of the suite.
        final meta = envelope.openEncHeader(
          encHeader: base64Decode(headerB64!),
          fileKey: SuiteKeys.derive(
            sodium,
            fileKey,
            CryptoSuite.classicalSplitKeys,
          ).headerKey,
        );
        expect(meta.filename, 'passport.pdf');

        expect(base64Decode(sigB64!).length, 64);
        expect(base64Decode(ephSignPub!).length, 32);
      });

      test('a different key cannot unseal it', () async {
        final api = _FakeApi();
        stubOpen(api);
        String? wrappedB64;
        when(
          () => api.commit(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            blobSha256Hex: any(named: 'blobSha256Hex'),
            encHeaderB64: any(named: 'encHeaderB64'),
            signatureB64: any(named: 'signatureB64'),
            wrappedKeyB64: any(named: 'wrappedKeyB64'),
            senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
            senderSigningPubB64: any(named: 'senderSigningPubB64'),
            cryptoSuite: any(named: 'cryptoSuite'),
          ),
        ).thenAnswer((inv) async {
          wrappedB64 = inv.namedArguments[const Symbol('wrappedKeyB64')] as String;
          return 1;
        });

        await build(api).upload(
          dropId: 'd-1',
          password: 'pw',
          source: _MemorySource(List<int>.filled(64, 1)),
          dropKey: owner.identityPublic,
        );

        final stranger = keys.generate();
        expect(
          () => SealedBox(sodium).sealOpen(
            ciphertext: base64Decode(wrappedB64!),
            recipientIdentityPublic: stranger.identityPublic,
            recipientIdentityPrivate: stranger.identityPrivate,
          ),
          throwsA(isA<Object>()),
        );
      });

      test('generates a fresh sender keypair for every upload', () async {
        // Reuse would create a correlatable pseudonym across uploads,
        // which is the one thing an unattributable mode must not leak.
        final api = _FakeApi();
        stubOpen(api);
        final seen = <String>[];
        when(
          () => api.commit(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            blobSha256Hex: any(named: 'blobSha256Hex'),
            encHeaderB64: any(named: 'encHeaderB64'),
            signatureB64: any(named: 'signatureB64'),
            wrappedKeyB64: any(named: 'wrappedKeyB64'),
            senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
            senderSigningPubB64: any(named: 'senderSigningPubB64'),
            cryptoSuite: any(named: 'cryptoSuite'),
          ),
        ).thenAnswer((inv) async {
          seen.add(
            inv.namedArguments[const Symbol('senderSigningPubB64')] as String,
          );
          return 1;
        });

        final svc = build(api);
        for (var i = 0; i < 3; i++) {
          await svc.upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(List<int>.filled(32, i)),
            dropKey: owner.identityPublic,
          );
        }
        expect(seen.toSet().length, 3, reason: 'keys were reused');
      });

      test('PUTs the ciphertext, not the plaintext', () async {
        final api = _FakeApi();
        stubOpen(api);
        when(
          () => api.commit(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            blobSha256Hex: any(named: 'blobSha256Hex'),
            encHeaderB64: any(named: 'encHeaderB64'),
            signatureB64: any(named: 'signatureB64'),
            wrappedKeyB64: any(named: 'wrappedKeyB64'),
            senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
            senderSigningPubB64: any(named: 'senderSigningPubB64'),
            cryptoSuite: any(named: 'cryptoSuite'),
          ),
        ).thenAnswer((_) async => 1);

        final captured = <http.Request>[];
        final plaintext = Uint8List.fromList(
          utf8.encode('PASSPORT NUMBER 123456789' * 40),
        );
        await build(api, captured: captured).upload(
          dropId: 'd-1',
          password: 'pw',
          source: _MemorySource(plaintext),
          dropKey: owner.identityPublic,
        );

        expect(captured, hasLength(1));
        final body = captured.single.bodyBytes;

        // Positive check: it is a real OS4S container, not merely
        // "different bytes".
        expect(
          body.sublist(0, 4),
          equals(FileCrypto.magicPrefix),
          reason: 'not an OS4S ciphertext container',
        );
        // Negative check: the plaintext does not survive anywhere in
        // it. Checking for a single BYTE value would be meaningless —
        // random ciphertext contains any given byte with near
        // certainty — so this looks for the string.
        expect(body, isNot(equals(plaintext)));
        expect(
          utf8.decode(body, allowMalformed: true),
          isNot(contains('PASSPORT NUMBER')),
        );
      });

      test('a shared info call skips the per-file fetch', () async {
        // Ten files used to mean ten `info` calls against a bucket of
        // ten, so the eleventh failed on a rate limit and said nothing
        // useful about why. A batch passes one info for all of them.
        final api = _FakeApi();
        stubOpen(api);
        when(
          () => api.commit(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            blobSha256Hex: any(named: 'blobSha256Hex'),
            encHeaderB64: any(named: 'encHeaderB64'),
            signatureB64: any(named: 'signatureB64'),
            wrappedKeyB64: any(named: 'wrappedKeyB64'),
            senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
            senderSigningPubB64: any(named: 'senderSigningPubB64'),
            cryptoSuite: any(named: 'cryptoSuite'),
          ),
        ).thenAnswer((_) async => 1);

        final svc = build(api);
        const shared = DropUploadInfo(
          open: true,
          maxBytes: 10 * 1024 * 1024,
          passwordRequired: true,
        );
        for (var i = 0; i < 3; i++) {
          await svc.upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(List<int>.filled(32, i)),
            dropKey: owner.identityPublic,
            knownInfo: shared,
          );
        }
        verifyNever(() => api.info(any()));

        // Without it, each upload still checks for itself — a
        // single-file caller should not have to know to pass one.
        await svc.upload(
          dropId: 'd-1',
          password: 'pw',
          source: _MemorySource(const [1, 2, 3]),
          dropKey: owner.identityPublic,
        );
        verify(() => api.info(any())).called(1);
      });

      test('a shared info that says closed is still honoured', () async {
        // The caller must not be able to bypass the check by handing in
        // a stale or forged "open" — and equally, a closed one has to
        // stop the upload rather than be ignored.
        final api = _FakeApi();
        stubOpen(api);
        await expectLater(
          build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(const [1, 2, 3]),
            dropKey: owner.identityPublic,
            knownInfo: const DropUploadInfo(
              open: false,
              maxBytes: 1024,
              passwordRequired: true,
            ),
          ),
          throwsA(isA<DropClosedException>()),
        );
        verifyNever(
          () => api.initiate(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            byteCount: any(named: 'byteCount'),
          ),
        );
      });

      test('refuses a closed link without consuming a slot', () async {
        final api = _FakeApi();
        when(() => api.info(any())).thenAnswer(
          (_) async => const DropUploadInfo(
            open: false,
            maxBytes: 1024,
            passwordRequired: true,
          ),
        );
        await expectLater(
          build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(const [1, 2, 3]),
            dropKey: owner.identityPublic,
          ),
          throwsA(isA<DropClosedException>()),
        );
        // /initiate reserves a slot whether or not the upload finishes,
        // so it must not be reached.
        verifyNever(
          () => api.initiate(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            byteCount: any(named: 'byteCount'),
          ),
        );
      });

      test('refuses an oversized file before consuming a slot', () async {
        final api = _FakeApi();
        stubOpen(api, maxBytes: 100);
        await expectLater(
          build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(List<int>.filled(5000, 1)),
            dropKey: owner.identityPublic,
          ),
          throwsA(isA<DropFileTooLargeException>()),
        );
        verifyNever(
          () => api.initiate(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            byteCount: any(named: 'byteCount'),
          ),
        );
      });

      group('the references the link asked for (ADR-0041 decision 3)', () {
        /// Capture `enc_header` from a commit.
        void captureHeader(_FakeApi api, void Function(String) sink) {
          when(
            () => api.commit(
              dropId: any(named: 'dropId'),
              password: any(named: 'password'),
              transferId: any(named: 'transferId'),
              blobSha256Hex: any(named: 'blobSha256Hex'),
              encHeaderB64: any(named: 'encHeaderB64'),
              signatureB64: any(named: 'signatureB64'),
              wrappedKeyB64: any(named: 'wrappedKeyB64'),
              senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
              senderSigningPubB64: any(named: 'senderSigningPubB64'),
              cryptoSuite: any(named: 'cryptoSuite'),
            ),
          ).thenAnswer((inv) async {
            sink(
              inv.namedArguments[const Symbol('encHeaderB64')] as String,
            );
            return 1;
          });
        }

        test('reach the owner inside the envelope, and nobody else',
            () async {
          // End to end for the feature: what the uploader typed is
          // recoverable by the owner's private key and by nothing the
          // server holds. The reference names a real client, so it is
          // exactly as sensitive as the document it describes.
          final api = _FakeApi();
          stubOpen(api);
          String? headerB64;
          captureHeader(api, (v) => headerB64 = v);
          String? wrappedB64;
          when(
            () => api.commit(
              dropId: any(named: 'dropId'),
              password: any(named: 'password'),
              transferId: any(named: 'transferId'),
              blobSha256Hex: any(named: 'blobSha256Hex'),
              encHeaderB64: any(named: 'encHeaderB64'),
              signatureB64: any(named: 'signatureB64'),
              wrappedKeyB64: any(named: 'wrappedKeyB64'),
              senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
              senderSigningPubB64: any(named: 'senderSigningPubB64'),
              cryptoSuite: any(named: 'cryptoSuite'),
            ),
          ).thenAnswer((inv) async {
            headerB64 =
                inv.namedArguments[const Symbol('encHeaderB64')] as String;
            wrappedB64 =
                inv.namedArguments[const Symbol('wrappedKeyB64')] as String;
            return 1;
          });

          await build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(List<int>.filled(512, 3)),
            dropKey: owner.identityPublic,
            requestedFields: const [
              HeaderField(label: 'Matter number', value: 'WILSON-2231'),
              HeaderField(label: 'Client', value: 'Mrs A. Wilson'),
            ],
          );

          // The server's view: an opaque blob with no trace of either.
          expect(headerB64, isNotNull);
          expect(headerB64!, isNot(contains('WILSON')));
          expect(
            utf8.decode(base64Decode(headerB64!), allowMalformed: true),
            isNot(contains('Wilson')),
          );

          // The owner's view, through the key only they hold.
          final fileKey = SealedBox(sodium).sealOpen(
            ciphertext: base64Decode(wrappedB64!),
            recipientIdentityPublic: owner.identityPublic,
            recipientIdentityPrivate: owner.identityPrivate,
          );
          final meta = envelope.openEncHeader(
            encHeader: base64Decode(headerB64!),
            fileKey: SuiteKeys.derive(
              sodium,
              fileKey,
              CryptoSuite.classicalSplitKeys,
            ).headerKey,
          );
          expect(meta.filename, 'passport.pdf');
          expect(
            meta.fields.map((f) => '${f.label}=${f.value}'),
            ['Matter number=WILSON-2231', 'Client=Mrs A. Wilson'],
          );
        });

        test('do not change how many bytes the server sees', () async {
          // The padding, asserted where it actually matters: at the
          // commit, on the value the server stores. Two uploads of the
          // same file with different references are the same size.
          final api = _FakeApi();
          stubOpen(api);
          final headers = <String>[];
          captureHeader(api, headers.add);

          for (final fields in [
            const <HeaderField>[],
            const [HeaderField(label: 'Matter number', value: 'A-1')],
            const [
              HeaderField(
                label: 'Matter number',
                value: 'A very much longer reference indeed, 2026 edition',
              ),
              HeaderField(label: 'Client', value: 'Someone else entirely'),
            ],
          ]) {
            await build(api).upload(
              dropId: 'd-1',
              password: 'pw',
              source: _MemorySource(List<int>.filled(512, 3)),
              dropKey: owner.identityPublic,
              requestedFields: fields,
            );
          }

          expect(headers, hasLength(3));
          final lengths =
              headers.map((h) => base64Decode(h).length).toSet();
          expect(
            lengths,
            hasLength(1),
            reason: 'enc_header length must not depend on what was typed '
                'into it — the server stores it and can measure it',
          );
        });

        test('are absent by default, so no other path is affected',
            () async {
          // The negative control. Every other caller of `upload` passes
          // no fields, and must produce a header with none.
          final api = _FakeApi();
          stubOpen(api);
          String? headerB64;
          String? wrappedB64;
          when(
            () => api.commit(
              dropId: any(named: 'dropId'),
              password: any(named: 'password'),
              transferId: any(named: 'transferId'),
              blobSha256Hex: any(named: 'blobSha256Hex'),
              encHeaderB64: any(named: 'encHeaderB64'),
              signatureB64: any(named: 'signatureB64'),
              wrappedKeyB64: any(named: 'wrappedKeyB64'),
              senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
              senderSigningPubB64: any(named: 'senderSigningPubB64'),
              cryptoSuite: any(named: 'cryptoSuite'),
            ),
          ).thenAnswer((inv) async {
            headerB64 =
                inv.namedArguments[const Symbol('encHeaderB64')] as String;
            wrappedB64 =
                inv.namedArguments[const Symbol('wrappedKeyB64')] as String;
            return 1;
          });

          await build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(List<int>.filled(512, 3)),
            dropKey: owner.identityPublic,
          );

          final fileKey = SealedBox(sodium).sealOpen(
            ciphertext: base64Decode(wrappedB64!),
            recipientIdentityPublic: owner.identityPublic,
            recipientIdentityPrivate: owner.identityPrivate,
          );
          final meta = envelope.openEncHeader(
            encHeader: base64Decode(headerB64!),
            fileKey: SuiteKeys.derive(
              sodium,
              fileKey,
              CryptoSuite.classicalSplitKeys,
            ).headerKey,
          );
          expect(meta.filename, 'passport.pdf');
          expect(meta.fields, isEmpty);
        });
      });

      group('a header that will not fit', () {
        test('sends the file without the references rather than failing',
            () async {
          // The references are a convenience; the document is the job.
          // These values are past anything the UI permits — a
          // hand-built link, or a cap raised without re-checking the
          // budget — and the right outcome is a delivered file with no
          // references, not a refused upload.
          final api = _FakeApi();
          stubOpen(api);
          String? headerB64;
          String? wrappedB64;
          when(
            () => api.commit(
              dropId: any(named: 'dropId'),
              password: any(named: 'password'),
              transferId: any(named: 'transferId'),
              blobSha256Hex: any(named: 'blobSha256Hex'),
              encHeaderB64: any(named: 'encHeaderB64'),
              signatureB64: any(named: 'signatureB64'),
              wrappedKeyB64: any(named: 'wrappedKeyB64'),
              senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
              senderSigningPubB64: any(named: 'senderSigningPubB64'),
              cryptoSuite: any(named: 'cryptoSuite'),
            ),
          ).thenAnswer((inv) async {
            headerB64 =
                inv.namedArguments[const Symbol('encHeaderB64')] as String;
            wrappedB64 =
                inv.namedArguments[const Symbol('wrappedKeyB64')] as String;
            return 1;
          });

          final out = await build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(List<int>.filled(512, 3)),
            dropKey: owner.identityPublic,
            requestedFields: [
              for (var i = 0; i < 4; i++)
                HeaderField(label: 'Field $i', value: 'x' * 2000),
            ],
          );

          expect(out.transferId, 't-1');
          final fileKey = SealedBox(sodium).sealOpen(
            ciphertext: base64Decode(wrappedB64!),
            recipientIdentityPublic: owner.identityPublic,
            recipientIdentityPrivate: owner.identityPrivate,
          );
          final meta = envelope.openEncHeader(
            encHeader: base64Decode(headerB64!),
            fileKey: SuiteKeys.derive(
              sodium,
              fileKey,
              CryptoSuite.classicalSplitKeys,
            ).headerKey,
          );
          expect(meta.filename, 'passport.pdf');
          expect(
            meta.fields,
            isEmpty,
            reason: 'the references had to go; the file did not',
          );
        });

        test('an impossible filename fails before a slot is spent',
            () async {
          // The check is before `/initiate` on purpose. The header is
          // not built until the ciphertext has been streamed and
          // hashed, so without it this throws at the END of the
          // upload — one of the owner's slots consumed, the file
          // already in storage, and nothing the uploader can do.
          final api = _FakeApi();
          stubOpen(api);

          await expectLater(
            build(api).upload(
              dropId: 'd-1',
              password: 'pw',
              source: _LongNameSource(List<int>.filled(64, 1)),
              dropKey: owner.identityPublic,
            ),
            throwsA(isA<ArgumentError>()),
          );
          verifyNever(
            () => api.initiate(
              dropId: any(named: 'dropId'),
              password: any(named: 'password'),
              byteCount: any(named: 'byteCount'),
            ),
          );
        });
      });

      test('refuses to seal to an empty owner key', () async {
        // A link whose fragment was stripped. Sealing to nothing would
        // produce an upload nobody can open.
        final api = _FakeApi();
        stubOpen(api);
        await expectLater(
          build(api).upload(
            dropId: 'd-1',
            password: 'pw',
            source: _MemorySource(const [1]),
            dropKey: Uint8List(0),
          ),
          throwsA(isA<ArgumentError>()),
        );
        verifyNever(() => api.info(any()));
      });

      // --- resuming a reservation instead of buying another ---------

      test('a resumed upload calls /retry and never /initiate', () async {
        // The fix, stated as the server sees it. A slot is consumed at
        // initiate and never refunded, so retrying through initiate
        // charged the owner again for the same file — ten attempts
        // retired a ten-file link.
        final api = _FakeApi();
        stubOpen(api);
        when(
          () => api.retry(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            byteCount: any(named: 'byteCount'),
          ),
        ).thenAnswer(
          (_) async => const DropUploadTicket(
            transferId: 't-1',
            storageKey: 'blobs/x',
            uploadUrl: 'https://storage.example/put-again',
          ),
        );
        when(
          () => api.commit(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            transferId: any(named: 'transferId'),
            blobSha256Hex: any(named: 'blobSha256Hex'),
            encHeaderB64: any(named: 'encHeaderB64'),
            signatureB64: any(named: 'signatureB64'),
            wrappedKeyB64: any(named: 'wrappedKeyB64'),
            senderIdentityPubB64: any(named: 'senderIdentityPubB64'),
            senderSigningPubB64: any(named: 'senderSigningPubB64'),
            cryptoSuite: any(named: 'cryptoSuite'),
          ),
        ).thenAnswer((_) async => 1);

        final captured = <http.Request>[];
        await build(api, captured: captured).upload(
          dropId: 'd-1',
          password: 'pw',
          source: _MemorySource(const [1, 2, 3]),
          dropKey: owner.identityPublic,
          resumeTransferId: 't-1',
        );

        verify(
          () => api.retry(
            dropId: 'd-1',
            password: 'pw',
            transferId: 't-1',
            byteCount: any(named: 'byteCount'),
          ),
        ).called(1);
        verifyNever(
          () => api.initiate(
            dropId: any(named: 'dropId'),
            password: any(named: 'password'),
            byteCount: any(named: 'byteCount'),
          ),
        );
        // And it used the URL the retry handed back, not the first one.
        expect(captured.single.url.path, '/put-again');
      });

      test(
        'a failure after the reservation carries the transfer id back',
        () async {
          // Without this the slot is stranded: the caller has paid for
          // a reservation and has no way to name it, so its only route
          // forward is to buy another.
          final api = _FakeApi();
          stubOpen(api);
          final failing = MockClient(
            (_) async => http.Response('nope', 500),
          );

          try {
            await build(api, client: failing).upload(
              dropId: 'd-1',
              password: 'pw',
              source: _MemorySource(const [1, 2, 3]),
              dropKey: owner.identityPublic,
            );
            fail('expected the upload to fail');
          } on DropUploadInterrupted catch (e) {
            expect(e.transferId, 't-1');
            // The original failure is preserved, not replaced, so
            // existing handling still applies once unwrapped.
            expect(e.cause, isA<ApiException>());
            expect((e.cause as ApiException).statusCode, 500);
          }
        },
      );

      test(
        'a failure BEFORE the reservation is not wrapped',
        () async {
          // There is nothing to resume, and dressing it as resumable
          // would invite a retry that cannot work.
          final api = _FakeApi();
          when(() => api.info(any())).thenAnswer(
            (_) async => const DropUploadInfo(
              open: false,
              maxBytes: 10 * 1024 * 1024,
              passwordRequired: true,
            ),
          );

          await expectLater(
            build(api).upload(
              dropId: 'd-1',
              password: 'pw',
              source: _MemorySource(const [1, 2, 3]),
              dropKey: owner.identityPublic,
            ),
            throwsA(isA<DropClosedException>()),
          );
        },
      );
    },
    skip: skipReason,
  );
}
