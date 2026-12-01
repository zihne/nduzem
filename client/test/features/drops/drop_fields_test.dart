// The reference labels a drop link carries (ADR-0041 decision 3).
//
// Two things are under test and only one of them is a format.
//
// The format half is ordinary: labels in, base64url out, same labels
// back, and nothing that throws on a link a mail client has mangled.
//
// The other half is that these strings cross a trust boundary in both
// directions. A label is written by a drop owner and rendered on the
// uploader's page — a page carrying our name, shown to someone who
// arrived from an email and has never heard of us. Anyone can register
// and create a drop, so "Confirm your email password" is a label
// somebody will try, and a newline or a bidi override in a label is how
// a form is made to read as something other than what it is. The value
// crosses the other way: the uploader's text, on the owner's screen.
// `sanitiseFieldText` is the floor under both, and most of what follows
// is about it.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/features/drops/drop_fields.dart';

void main() {
  group('encoding the labels into a link', () {
    test('round-trips what the owner typed, in order', () {
      final encoded = encodeDropFieldLabels(['Matter number', 'Client']);
      expect(encoded, isNotNull);
      expect(
        decodeDropFieldLabels(encoded),
        ['Matter number', 'Client'],
        reason: 'the owner chose the order the form appears in',
      );
    });

    test('is null when nothing was asked for', () {
      // Not an empty string: `buildDropUploadUrl` appends `&f=` for
      // anything non-empty, and a link claiming fields it does not
      // carry would render an empty form.
      expect(encodeDropFieldLabels(const []), isNull);
      expect(encodeDropFieldLabels(['', '   ']), isNull);
    });

    test('emits base64url with no padding, like the other parameters', () {
      // It rides in a URL beside `k` and `a`, both of which are
      // base64url without `=`. A `+`, `/` or `=` here would need
      // percent-encoding and the link builder does none.
      final encoded = encodeDropFieldLabels(['Matter number', 'Client ref'])!;
      expect(encoded, isNot(contains('=')));
      expect(encoded, isNot(contains('+')));
      expect(encoded, isNot(contains('/')));
    });

    test('drops blanks and keeps at most $dropFieldsMax', () {
      final encoded = encodeDropFieldLabels([
        'One',
        '  ',
        'Two',
        'Three',
        'Four',
        'Five',
      ]);
      expect(decodeDropFieldLabels(encoded), ['One', 'Two', 'Three', 'Four']);
    });

    test('normalises on the way in, so the owner sees what the uploader will',
        () {
      final encoded = encodeDropFieldLabels(['  Matter\n\nnumber  ']);
      expect(decodeDropFieldLabels(encoded), ['Matter number']);
    });
  });

  group('decoding a link that was tampered with or mangled', () {
    test('answers with no fields rather than throwing', () {
      // Every input here is reachable by whoever holds the link. A
      // malformed `f` has to cost the form and not the page: the
      // uploader's job is to encrypt a file to `k`, which needs none of
      // this.
      for (final bad in <String?>[
        null,
        '',
        '!!!not base64!!!',
        'QUJD', // valid base64, not JSON
        base64Url.encode(utf8.encode('{"not":"a list"}')),
        base64Url.encode(utf8.encode('[1,2,3]')),
        base64Url.encode(utf8.encode('["ok", 7, null]')).replaceAll('=', ''),
        base64Url.encode(const [0xff, 0xfe, 0xfd]), // not UTF-8
      ]) {
        expect(
          () => decodeDropFieldLabels(bad),
          returnsNormally,
          reason: '$bad',
        );
      }
      expect(decodeDropFieldLabels('!!!'), isEmpty);
      expect(
        decodeDropFieldLabels(base64Url.encode(utf8.encode('[1,2,3]'))),
        isEmpty,
      );
    });

    test('keeps the usable entries from a partly bad list', () {
      // A list with one non-string in it is more likely a bug in some
      // other client than an attack, and the usable labels are still
      // worth showing.
      final mixed =
          base64Url.encode(utf8.encode('["Matter", 7, null, "Client"]'));
      expect(decodeDropFieldLabels(mixed), ['Matter', 'Client']);
    });

    test('caps the count even when the link claims more', () {
      // The encoder caps at four; a hand-built link is not obliged to.
      final many = base64Url.encode(
        utf8.encode(jsonEncode(['a', 'b', 'c', 'd', 'e', 'f'])),
      );
      expect(decodeDropFieldLabels(many), hasLength(dropFieldsMax));
    });

    test('caps the length even when the link claims more', () {
      final long = base64Url.encode(utf8.encode(jsonEncode(['x' * 500])));
      final decoded = decodeDropFieldLabels(long);
      expect(decoded.single.runes.length, dropFieldLabelMaxChars);
      expect(decoded.single, endsWith('…'), reason: 'truncation must show');
    });
  });

  group('sanitising text the other party wrote', () {
    test('turns a multi-line label into one line', () {
      // A newline in a TextField label or a list row turns one line
      // into several, which is how a short string pushes the rest of a
      // page around.
      expect(
        sanitiseFieldText('Matter\nnumber\r\nplease', maxChars: 64),
        'Matter number please',
      );
    });

    test('removes bidi overrides and zero-width marks', () {
      // U+202E reorders what follows it visually, so a label can be
      // made to read as something other than what it contains. The
      // zero-width marks are how two different strings are made to
      // look identical.
      // Assembled from code points rather than written as escapes:
      // `text_direction_code_point_in_literal` rejects a literal
      // containing these even when escaped, and rightly — it is a
      // lint about source files being readable, and this test is about
      // the same characters in data.
      String ch(int c) => String.fromCharCode(c);
      final nasty =
          'Matter${ch(0x202e)}number${ch(0x200b)}${ch(0x2066)}x${ch(0x2069)}';
      final clean = sanitiseFieldText(nasty, maxChars: 64);
      for (final rune in clean.runes) {
        expect(
          rune == 0x202e || rune == 0x200b || rune == 0x2066 || rune == 0x2069,
          isFalse,
          reason: 'U+${rune.toRadixString(16)} survived',
        );
      }
      expect(clean, 'Matter number x');
    });

    test('collapses indentation, including non-breaking spaces', () {
      // Leading runs of space are the cheap way to push text out of a
      // row and make it look like separate content. A field that trims
      // ordinary spaces is indented with U+00A0 instead.
      expect(
        sanitiseFieldText('    Client   name ', maxChars: 64),
        'Client name',
      );
    });

    test('substitutes a space rather than deleting, so words stay apart', () {
      // Deleting the control character in "Matter\nnumber" would join
      // two words that were never one.
      expect(sanitiseFieldText('a\u0000b', maxChars: 64), 'a b');
    });

    test('marks a truncation instead of silently shortening', () {
      // A cut-off value that reads as a complete one is worse than a
      // visibly cut-off one: the owner would file the document under
      // half a reference without knowing.
      final out = sanitiseFieldText('x' * 50, maxChars: 10);
      expect(out.runes.length, 10);
      expect(out, endsWith('…'));
    });

    test('counts runes, not code units', () {
      // An emoji is two code units. Capped by code unit this could cut
      // one in half and produce a lone surrogate.
      final out = sanitiseFieldText('😀' * 10, maxChars: 4);
      expect(out.runes.length, 4);
      expect(out, '😀😀😀…');
    });

    test('leaves ordinary text completely alone', () {
      // The negative control. Everything above removes something, so a
      // sanitiser that returned '' would pass most of it.
      for (final ordinary in [
        'Matter number',
        'Client reference (2024)',
        'Dossier n° 12-B',
        '案件番号',
        'ACME-2231/A',
      ]) {
        expect(sanitiseFieldText(ordinary, maxChars: 64), ordinary);
      }
    });
  });
}
