import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/core/config.dart';
import 'package:nduzem/features/drops/drop_link.dart';

final _api = Uri.parse('https://api.nduzem.com');
final _marketing = Uri.parse('https://nduzem.com');
final _app = Uri.parse('https://app.nduzem.com');

void main() {
  const pub = 'jud4aI0FPjlg4ehcRMdjQLQwQwsf2YrCVSLSIFoSHFA=';

  test('route and key both live inside the fragment', () {
    final url = buildDropUploadUrl(
      appUrlBase: Uri.parse('https://nduzem.com'),
      dropId: 'abc-123',
      dropKeyB64: pub,
    );
    final parsed = Uri.parse(url);

    // The HTTP request is for the origin only. Everything the client
    // needs is after the '#', which go_router reads as the route
    // (default hash strategy — the app sets no path URL strategy).
    // '/' — the server sees `GET /` and learns nothing else.
    expect(parsed.path, '/');
    expect(parsed.query, isEmpty);
    expect(
      parsed.fragment,
      '/drop/abc-123?v=2&k=${pub.replaceAll('=', '')}',
    );

    // The whole point: the key must not appear anywhere the browser
    // would transmit. A regression here silently breaks the security
    // property while the link still works.
    final beforeFragment = url.split('#').first;
    expect(beforeFragment, isNot(contains('jud4')));
    expect(beforeFragment, 'https://nduzem.com/');
  });

  test('base64url-encodes without padding, matching link mode', () {
    final url = buildDropUploadUrl(
      appUrlBase: Uri.parse('https://nduzem.com'),
      dropId: 'd',
      dropKeyB64: 'ab+cd/ef==',
    );
    expect(url.split('&k=').last, 'ab-cd_ef');
  });

  test('normalises a base with or without a trailing slash', () {
    for (final base in ['https://nduzem.com', 'https://nduzem.com/']) {
      final url = buildDropUploadUrl(
        appUrlBase: Uri.parse(base),
        dropId: 'x',
        dropKeyB64: pub,
      );
      expect(
        Uri.parse(url).fragment,
        startsWith('/drop/x?v=2&k='),
        reason: base,
      );
      expect(url, isNot(contains('//#')));
    }
  });

  test('refuses to build a link with no owner key', () {
    // Producing `#k=` would look like a working link and would be
    // unusable — fail where the mistake is, not at the uploader.
    expect(
      () => buildDropUploadUrl(
        appUrlBase: Uri.parse('https://nduzem.com'),
        dropId: 'x',
        dropKeyB64: '',
      ),
      throwsArgumentError,
    );
    expect(
      () => buildDropUploadUrl(
        appUrlBase: Uri.parse('https://nduzem.com'),
        dropId: '',
        dropKeyB64: pub,
      ),
      throwsArgumentError,
    );
  });

  group('the origin a drop link points at', () {
    test('uses the app origin, not the marketing host', () {
      // The bug this exists for: drop links were built from
      // AppConfig.shareUrlBase, which is the bare marketing domain by
      // design. In production that produced
      // https://nduzem.com/#/drop/... which resolves to the marketing
      // site and does nothing. It survived local testing because in
      // development the web app and the share host are the same origin.
      final config = AppConfig(
        apiBaseUrl: _api,
        shareUrlBase: _marketing,
        appUrlBase: _app,
      );
      final url = buildDropUploadUrl(
        appUrlBase: config.appUrlBase,
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      expect(url, startsWith('https://app.nduzem.com/#/drop/d-1'));
      expect(url, isNot(contains('//nduzem.com')));
    });

    test('falls back to the share host when no app origin is given', () {
      // Keeps every existing AppConfig construction working, and keeps
      // local development (one host for everything) unchanged.
      final config = AppConfig(apiBaseUrl: _api, shareUrlBase: _marketing);
      expect(config.appUrlBase, _marketing);
    });
  });

  group('the version parameter', () {
    test('is written into every link this build produces', () {
      // Without it an older link is indistinguishable from a current
      // one, and the uploader page cannot refuse what it cannot
      // recognise.
      final url = buildDropUploadUrl(
        appUrlBase: Uri.parse('https://nduzem.com'),
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      final route = Uri.parse(Uri.parse(url).fragment);
      expect(route.queryParameters['v'], '2');
      expect(dropFragmentVersion, 2);
    });

    test('a link this build wrote is classified as supported', () {
      final url = buildDropUploadUrl(
        appUrlBase: Uri.parse('https://nduzem.com'),
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      final route = Uri.parse(Uri.parse(url).fragment);
      expect(
        classifyDropLinkVersion(route.queryParameters['v']),
        DropLinkVersion.supported,
      );
    });

    test('a v1 link — no `v` at all — is legacy, not supported', () {
      // This is the case that matters. A v1 link's `k` is a perfectly
      // well-formed X25519 key, so every other check passes and the
      // upload would succeed sealed to a key the owner's client never
      // derives. The uploader would be told their document was
      // delivered when it cannot be opened.
      final v1 = 'https://nduzem.com/#/drop/d-1?k=${pub.replaceAll('=', '')}';
      final route = Uri.parse(Uri.parse(v1).fragment);

      expect(route.queryParameters['v'], isNull);
      expect(
        classifyDropLinkVersion(route.queryParameters['v']),
        DropLinkVersion.legacy,
      );
      // The key itself still parses — which is exactly why the version
      // check cannot be skipped.
      expect(decodeDropKeyParam(route.queryParameters['k']), isNotNull);
    });

    test('an unknown version is refused rather than guessed', () {
      for (final v in ['3', '1', '0', '99', 'two', '', '2.0', ' 2']) {
        expect(
          classifyDropLinkVersion(v),
          v.isEmpty ? DropLinkVersion.legacy : DropLinkVersion.unsupported,
          reason: 'v=$v',
        );
      }
    });
  });

  group('the attribution parameter', () {
    // ADR-0041 decision 2. The block itself is tested in
    // test/crypto/drop_attribution_test.dart; what matters here is
    // only that the link carries it, and carries it where the browser
    // will not transmit it.
    test('is absent by default, because attribution is off by default', () {
      final url = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      expect(url, isNot(contains('&a=')));
      // And the link is still a complete, usable v2 link. An anonymous
      // link is the normal case, not a degraded one.
      expect(
        Uri.parse(url).fragment,
        '/drop/d-1?v=2&k=${pub.replaceAll('=', '')}',
      );
    });

    test('rides in the fragment, so the server never receives it', () {
      const block = 'c29tZS1vcGFxdWUtYmxvY2s';
      final url = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
        attrB64: block,
      );
      final parsed = Uri.parse(url);

      expect(parsed.fragment, endsWith('&a=$block'));
      // The same property the key relies on, asserted separately
      // because the block is the thing that names the owner: if it
      // ever moved ahead of the '#', the server would learn which firm
      // created the drop and decision 1 would be undone by decision 2.
      expect(url.split('#').first, isNot(contains(block)));
      expect(parsed.query, isEmpty);
    });

    test('an empty block is treated as no block, not as `a=`', () {
      // A trailing `&a=` would make a link that claims attribution and
      // carries none, which the uploader page would then keep trying
      // and failing to open on every keystroke.
      final url = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
        attrB64: '',
      );
      expect(url, isNot(contains('a=')));
    });

    test('leaves the key parameter where it was', () {
      // Appended last on purpose: an owner comparing two of their links
      // should see the same prefix.
      final without = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      final with_ = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
        attrB64: 'QUJD',
      );
      expect(with_, startsWith(without));
    });
  });

  group('the reference-fields parameter', () {
    // ADR-0041 decision 3. The labels themselves are covered in
    // drop_fields_test.dart; what matters here is that the link carries
    // them where the browser will not transmit them, and that it still
    // works alongside everything else already in the fragment.
    test('is absent by default', () {
      final url = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      expect(url, isNot(contains('&f=')));
    });

    test('rides in the fragment, so the server never receives it', () {
      // Weaker than the key or the attribution block — a label set is
      // not a secret — but it describes the firm's workflow, and the
      // whole reason it is not served from `GET /v1/uploads/{id}` is
      // that we would then hold it in plaintext.
      const labels = 'WyJNYXR0ZXIiXQ';
      final url = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
        fieldsB64: labels,
      );
      final parsed = Uri.parse(url);
      expect(parsed.fragment, endsWith('&f=$labels'));
      expect(url.split('#').first, isNot(contains(labels)));
      expect(parsed.query, isEmpty);
    });

    test('an empty list is treated as no parameter', () {
      // `encodeDropFieldLabels` returns null for nothing to ask for,
      // and an empty string must behave the same: a trailing `&f=`
      // would render an empty form on the uploader's page.
      for (final empty in <String?>[null, '']) {
        final url = buildDropUploadUrl(
          appUrlBase: _app,
          dropId: 'd-1',
          dropKeyB64: pub,
          fieldsB64: empty,
        );
        expect(url, isNot(contains('f=')), reason: '$empty');
      }
    });

    test('coexists with attribution, and neither moves the key', () {
      // Both are optional and independent. Appending each after what
      // was there before keeps two of an owner's links comparable by
      // eye, which is what makes a mangled one obvious.
      final plain = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      final both = buildDropUploadUrl(
        appUrlBase: _app,
        dropId: 'd-1',
        dropKeyB64: pub,
        attrB64: 'QUJD',
        fieldsB64: 'WyJNYXR0ZXIiXQ',
      );
      expect(both, startsWith(plain));
      final route = Uri.parse(Uri.parse(both).fragment);
      expect(route.queryParameters['k'], pub.replaceAll('=', ''));
      expect(route.queryParameters['a'], 'QUJD');
      expect(route.queryParameters['f'], 'WyJNYXR0ZXIiXQ');
    });
  });

  group('decodeDropKeyParam', () {
    test('round-trips with the builder', () {
      // The property that matters: whatever the owner's client puts in
      // a link, the uploader's page recovers byte for byte. A parser
      // that disagrees with the builder encrypts to the wrong key.
      final url = buildDropUploadUrl(
        appUrlBase: Uri.parse('https://nduzem.com'),
        dropId: 'd-1',
        dropKeyB64: pub,
      );
      // Parse the in-fragment route the way go_router does, then take
      // its `k` parameter — exactly the path the router follows.
      final route = Uri.parse(Uri.parse(url).fragment);
      final recovered = decodeDropKeyParam(route.queryParameters['k']);
      expect(recovered, isNotNull);
      expect(recovered, equals(base64Decode(pub)));
    });

    test('handles base64url without padding', () {
      final recovered = decodeDropKeyParam('ab-cd_ef');
      expect(recovered, equals(base64Decode('ab+cd/ef')));
    });

    test('adds padding when the length needs it', () {
      // 32 bytes base64-encodes to 44 chars with one '=' of padding,
      // which the builder strips. This is the real shape of a key.
      final key = base64Encode(List<int>.filled(32, 9));
      final stripped =
          key.replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
      expect(stripped.length % 4, isNot(0), reason: 'needs padding back');
      expect(decodeDropKeyParam(stripped), hasLength(32));
    });

    test('decodes a value taken from the route query', () {
      final recovered = decodeDropKeyParam('ab-cd_ef');
      expect(recovered, equals(base64Decode('ab+cd/ef')));
    });

    test('returns null for a stripped or malformed fragment', () {
      // Mail clients and chat apps do strip fragments, and a retyped
      // link loses everything after the `#`. Null makes the page say
      // the link is incomplete; a guess would encrypt a document to
      // nothing and report success.
      for (final bad in <String?>[
        null,
        '',
        '!!!not base64!!!',
      ]) {
        expect(decodeDropKeyParam(bad), isNull, reason: '$bad');
      }
    });
  });
}
