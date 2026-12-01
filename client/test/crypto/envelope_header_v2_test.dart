// `enc_header` v2 — custom fields, and a padded plaintext (ADR-0041
// decision 3).
//
// Two properties are being defended here and they pull in opposite
// directions, which is why they are tested together.
//
// 1. THE HEADER NOW CARRIES WHAT SOMEONE TYPED. Before v2 it held a
//    filename and three derived values, so its length was near-
//    constant and said nothing. Custom fields put free-ish text into a
//    blob the server stores and can measure, so its length would start
//    correlating with the content — in the release that adds the
//    feature, on a product whose claim is metadata minimisation. The
//    padding is what stops that, and the test for it is that two very
//    different submissions produce ciphertext of exactly the same
//    length.
//
// 2. EVERY EXISTING READER MUST KEEP WORKING. An installed app, a web
//    build nobody has reloaded, and `backend/app/static/decrypt.js` all
//    do the equivalent of `JSON.parse(plaintext)`. That is why the
//    padding is a JSON string field rather than `sodium.pad`, and the
//    test for it is that the padded plaintext is still parseable JSON
//    with the v1 keys in their old places.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/crypto/envelope.dart';
import 'package:nduzem/features/drops/drop_fields.dart';
import 'package:sodium_libs/sodium_libs.dart';

import 'sodium_test_support.dart';

Future<void> main() async {
  final maybeSodium = await tryInitSodium();
  final skipReason = sodiumSkipReason(maybeSodium);
  late final Sodium sodium;
  late final Envelope env;
  if (maybeSodium != null) {
    sodium = maybeSodium;
    env = Envelope(maybeSodium);
  }

  /// A fresh 32-byte header key.
  Uint8List key(int fill) => Uint8List.fromList(List.filled(32, fill));

  /// The plaintext inside a built header, opened the long way round so
  /// the test sees the actual bytes rather than this file's own idea of
  /// them.
  String plaintextOf(Uint8List encHeader, Uint8List headerKey) {
    final nonceLen = sodium.crypto.secretBox.nonceBytes;
    final secret = SecureKey.fromList(sodium, headerKey);
    try {
      final opened = sodium.crypto.secretBox.openEasy(
        cipherText: encHeader.sublist(nonceLen),
        nonce: encHeader.sublist(0, nonceLen),
        key: secret,
      );
      return utf8.decode(opened);
    } finally {
      secret.dispose();
    }
  }

  Uint8List build({
    String filename = 'contract.pdf',
    List<HeaderField> fields = const [],
    int fill = 7,
  }) =>
      env.buildEncHeader(
        filename: filename,
        mime: 'application/pdf',
        plaintextLength: 1234,
        blobSha256Hex: 'a' * 64,
        fileKey: key(fill),
        fields: fields,
      );

  group(
    'enc_header v2',
    () {
      group('the fields the owner asked for', () {
        test('survive the round trip in order', () {
          final enc = build(
            fields: const [
              HeaderField(label: 'Matter number', value: 'ACME-2231'),
              HeaderField(label: 'Client', value: 'A. Smith'),
            ],
          );
          final header = env.openEncHeader(encHeader: enc, fileKey: key(7));

          expect(header.headerVersion, 2);
          expect(header.filename, 'contract.pdf');
          expect(
            header.fields.map((f) => '${f.label}=${f.value}'),
            ['Matter number=ACME-2231', 'Client=A. Smith'],
            reason: 'the owner defined an order and the form showed it in '
                'that order; a map would not preserve it',
          );
        });

        test('are absent, not empty, when nothing was asked for', () {
          // A header from a link with no fields must look exactly like
          // one from a client that has never heard of them. An empty
          // `fields: []` would tell the holder of K_file that this
          // build supports the feature and the owner declined it.
          final json =
              jsonDecode(plaintextOf(build(), key(7))) as Map<String, dynamic>;
          expect(json.containsKey('fields'), isFalse);
          expect(
            env.openEncHeader(encHeader: build(), fileKey: key(7)).fields,
            isEmpty,
          );
        });

        test('are sealed under K_file, not merely tagged', () {
          // The point of the feature being in the envelope at all. The
          // reference is as unreadable to us as the filename is, so it
          // must not appear anywhere in the ciphertext.
          final enc = build(
            fields: const [
              HeaderField(label: 'Matter number', value: 'WILSON-DIVORCE-1'),
            ],
          );
          expect(
            utf8.decode(enc, allowMalformed: true),
            isNot(contains('WILSON')),
          );
          expect(
            utf8.decode(enc, allowMalformed: true),
            isNot(contains('Matter')),
          );
        });
      });

      group('the padding', () {
        test('makes the ciphertext length independent of the content', () {
          // THE PROPERTY. Two submissions that differ in every readable
          // way produce the same number of bytes on the server.
          final bare = build(filename: 'a.pdf');
          final loaded = build(
            filename: 'Smith v Jones - bundle - final signed version.pdf',
            fields: const [
              HeaderField(label: 'Matter number', value: 'ACME-2231-B'),
              HeaderField(label: 'Client reference', value: 'Mrs A. Smith'),
              HeaderField(label: 'Document type', value: 'Signed contract'),
              HeaderField(
                  label: 'Notes', value: 'Pages 4 and 5 are initialled',),
            ],
          );
          expect(bare.length, loaded.length);
          expect(
            bare.length,
            Envelope.headerPadBlockBytes +
                sodium.crypto.secretBox.nonceBytes +
                sodium.crypto.secretBox.macBytes,
          );
        });

        test('holds for non-Latin text, which is longer in bytes', () {
          // The arithmetic has to be done on encoded bytes: jsonEncode
          // emits non-ASCII raw, so these labels are three bytes per
          // character. Done on string length the padding would overrun
          // the block and the length would leak the script.
          final ascii = build(
            fields: const [
              HeaderField(label: 'Reference', value: 'ACME-1'),
            ],
          );
          final cjk = build(
            fields: const [
              HeaderField(label: '案件番号', value: '東京地方裁判所平成二十三年'),
            ],
          );
          expect(cjk.length, ascii.length);
        });

        test('is a JSON field, so every existing reader still works', () {
          // The compatibility property, asserted the way the old
          // readers see it: parse the plaintext and find the v1 keys
          // where they always were. ISO padding would have made this
          // throw, silently breaking an installed app and the
          // server-hosted decrypt page.
          final enc = build(
            fields: const [HeaderField(label: 'Matter', value: 'ACME-1')],
          );
          final text = plaintextOf(enc, key(7));
          final json = jsonDecode(text) as Map<String, dynamic>;

          expect(json['filename'], 'contract.pdf');
          expect(json['mime'], 'application/pdf');
          expect(json['plaintext_length'], 1234);
          expect(json['blob_sha256'], 'a' * 64);
          expect(json['header_version'], 2);
          // And the filler is inert: one key, one run of one character.
          expect(json['pad'], matches(r'^\.*$'));
          expect(utf8.encode(text).length, Envelope.headerPadBlockBytes);
        });

        test('fits the worst case the UI itself allows', () {
          // THE REGRESSION. The first implementation capped the padded
          // plaintext at 3072 bytes and this case measures 3372, so the
          // shipped caps could produce a header the builder refused to
          // build — and `buildEncHeader` runs after the ciphertext has
          // been streamed and hashed, so it would have thrown with one
          // of the owner's upload slots already spent and the file
          // already in storage.
          //
          // Built from the caps rather than from literals, so raising
          // a cap without re-checking the budget fails here.
          final fields = [
            for (var i = 0; i < dropFieldsMax; i++)
              HeaderField(
                // 4-byte characters: the worst bytes-per-character a
                // text field can produce.
                label: '𝔘' * dropFieldLabelMaxChars,
                value: '𝔘' * dropFieldValueMaxChars,
              ),
          ];
          final enc = build(
            // A long non-Latin filename, three bytes a character.
            filename: '${'書' * 250}.pdf',
            fields: fields,
          );

          expect(
            env.openEncHeader(encHeader: enc, fileKey: key(7)).fields,
            hasLength(dropFieldsMax),
          );
          // And it is still inside what the server will accept.
          expect(enc.length, lessThanOrEqualTo(4096));
        });

        test('the top bucket is exactly what the server accepts', () {
          // Pinned, because the two numbers live in different repos.
          // `drop_uploads.py` and `transfers.py` both cap `enc_header`
          // at 4096 decoded bytes; the nonce and tag are 40 of them.
          expect(
            Envelope.headerPadMaxBytes +
                sodium.crypto.secretBox.nonceBytes +
                sodium.crypto.secretBox.macBytes,
            4096,
          );
        });

        test('a header that cannot be built says so before it is built', () {
          // `headerFits` is exact rather than an estimate: the only
          // input it does not have is `blob_sha256`, which is always 64
          // hex characters. That is what lets the upload path ask
          // before spending a slot.
          bool fits(String filename, List<HeaderField> fields) => env
              .headerFits(
                filename: filename,
                mime: 'application/pdf',
                plaintextLength: 1234,
                fields: fields,
              );

          expect(fits('contract.pdf', const []), isTrue);
          expect(
            fits('contract.pdf', [
              for (var i = 0; i < dropFieldsMax; i++)
                HeaderField(
                  label: '𝔘' * dropFieldLabelMaxChars,
                  value: '𝔘' * dropFieldValueMaxChars,
                ),
            ]),
            isTrue,
          );
          expect(fits('x' * 5000, const []), isFalse);

          // And it agrees with the builder, in both directions — a
          // predicate that said yes where the builder throws would be
          // worse than no predicate at all.
          expect(() => build(filename: 'x' * 5000), throwsArgumentError);
        });

        test('refuses a header too large to pad rather than leaking', () {
          // The overflow direction. Past the cap the only honest
          // options are to fail or to emit an unpadded header whose
          // length tells the server what it contains, so it fails —
          // and it takes a filename of thousands of bytes to get here,
          // which no UI allows.
          expect(() => build(filename: 'x' * 5000), throwsArgumentError);
        });
      });

      group('reading what earlier versions wrote', () {
        test('a v1 header still opens, and reports version 1', () {
          // Transfers created before this change are still collectable,
          // so the reader cannot require the new keys. Built by hand
          // because the builder can no longer produce a v1 header.
          final nonce =
              sodium.randombytes.buf(sodium.crypto.secretBox.nonceBytes);
          final secret = SecureKey.fromList(sodium, key(9));
          final Uint8List enc;
          try {
            final body = utf8.encode(
              jsonEncode({
                'filename': 'old.pdf',
                'mime': null,
                'plaintext_length': 10,
                'blob_sha256': 'b' * 64,
              }),
            );
            final ct = sodium.crypto.secretBox.easy(
              message: Uint8List.fromList(body),
              nonce: nonce,
              key: secret,
            );
            enc = Uint8List.fromList([...nonce, ...ct]);
          } finally {
            secret.dispose();
          }

          final header = env.openEncHeader(encHeader: enc, fileKey: key(9));
          expect(header.headerVersion, 1);
          expect(header.filename, 'old.pdf');
          expect(header.fields, isEmpty);
        });

        test('a malformed field costs that field and not the arrival', () {
          // The other party wrote this, and they may be running
          // anything. One bad entry must not take the filename with it,
          // because the filename is what the owner needs to collect the
          // document.
          final nonce =
              sodium.randombytes.buf(sodium.crypto.secretBox.nonceBytes);
          final secret = SecureKey.fromList(sodium, key(11));
          final Uint8List enc;
          try {
            final body = utf8.encode(
              jsonEncode({
                'header_version': 2,
                'filename': 'ok.pdf',
                'mime': null,
                'plaintext_length': 10,
                'blob_sha256': 'c' * 64,
                'fields': [
                  {'label': 'Good', 'value': 'kept'},
                  {'label': 'NoValue'},
                  {'value': 'no label'},
                  {'label': '', 'value': 'blank label'},
                  'not an object',
                  {'label': 'Numeric', 'value': 7},
                ],
              }),
            );
            final ct = sodium.crypto.secretBox.easy(
              message: Uint8List.fromList(body),
              nonce: nonce,
              key: secret,
            );
            enc = Uint8List.fromList([...nonce, ...ct]);
          } finally {
            secret.dispose();
          }

          final header = env.openEncHeader(encHeader: enc, fileKey: key(11));
          expect(header.filename, 'ok.pdf');
          expect(header.fields.map((f) => f.label), ['Good']);
        });
      });

      test('the transfer path gets the padding too, and still opens', () {
        // The negative control. Nothing outside drops passes `fields`,
        // and the whole app-mode and link-mode send path goes through
        // the same builder — so if padding had broken the plain case,
        // every transfer would break and only this test would say so.
        final enc = build(filename: 'plain.txt');
        final header = env.openEncHeader(encHeader: enc, fileKey: key(7));
        expect(header.filename, 'plain.txt');
        expect(header.plaintextLength, 1234);
        expect(header.blobSha256Hex, 'a' * 64);
      });
    },
    skip: skipReason,
  );
}
