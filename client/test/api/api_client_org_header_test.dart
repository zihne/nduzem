import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:nduzem/api/api_client.dart';
import 'package:nduzem/core/config.dart';

/// `X-Org-Id` injection — the one choke point for org billing
/// (M-org-1a item 4).
///
/// Every authenticated request in the app goes through `ApiClient._send`,
/// which is why the header is attached there and nowhere else: a
/// per-call-site parameter would need every future endpoint to remember
/// it, and the one that forgot would silently bill a firm's transfer to
/// an employee.
///
/// The tests below pin the three things that can go wrong: the header
/// missing when it should be there, the header PRESENT when it should
/// not be (on unauthenticated routes that are deliberately open to
/// people with no account), and the header lost on the 401 retry.

class _Token implements TokenSource {
  final String? token = 'tok';
  final String? refreshed = 'tok2';
  int refreshCalls = 0;

  @override
  Future<String?> readAccessToken() async => token;

  @override
  Future<String?> refreshAccessToken() async {
    refreshCalls++;
    return refreshed;
  }
}

class _Org implements OrgContext {
  _Org(this.orgId);
  final String? orgId;
  int reads = 0;

  @override
  Future<String?> readActiveOrgId() async {
    reads++;
    return orgId;
  }
}

ApiClient _client(
  MockClient mock, {
  TokenSource? tokens,
  OrgContext? org,
}) =>
    ApiClient(
      config: AppConfig(
        apiBaseUrl: Uri.parse('http://test/'),
        shareUrlBase: Uri.parse('http://test/'),
      ),
      tokenSource: tokens ?? _Token(),
      orgContext: org,
      httpClient: mock,
    );

void main() {
  group('X-Org-Id', () {
    test('rides on an authenticated request when an org is active',
        () async {
      late http.Request seen;
      final client = _client(
        MockClient((req) async {
          seen = req;
          return http.Response(jsonEncode(<String, dynamic>{}), 200);
        }),
        org: _Org('org-7'),
      );

      await client.get('/v1/transfers', authed: true);

      expect(seen.headers['x-org-id'], 'org-7');
      expect(seen.headers['authorization'], 'Bearer tok');
    });

    test('is absent on an UNAUTHENTICATED request even with an active org',
        () async {
      // Not tidiness. The server resolves this header through
      // `CurrentUserDep` and 403s a non-member, so attaching it to a
      // route that is deliberately open to people with no account —
      // a drop upload, a link receive, an invitation preview — could
      // only ever break the one thing those routes exist to do.
      late http.Request seen;
      final org = _Org('org-7');
      final client = _client(
        MockClient((req) async {
          seen = req;
          return http.Response(jsonEncode(<String, dynamic>{}), 200);
        }),
        org: org,
      );

      await client.get('/v1/orgs/invites/some-token');

      expect(seen.headers.containsKey('x-org-id'), isFalse);
      // And the context was never even consulted — no keystore read on
      // a path that could not use the answer.
      expect(org.reads, 0);
    });

    test('is absent in personal mode', () async {
      late http.Request seen;
      final client = _client(
        MockClient((req) async {
          seen = req;
          return http.Response(jsonEncode(<String, dynamic>{}), 200);
        }),
        org: _Org(null),
      );

      await client.get('/v1/transfers', authed: true);

      expect(seen.headers.containsKey('x-org-id'), isFalse);
    });

    test('is absent when no OrgContext is wired at all', () async {
      // The default everywhere org mode has not reached, including most
      // tests. A client built without an OrgContext must behave exactly
      // as it did before the header existed.
      late http.Request seen;
      final client = _client(
        MockClient((req) async {
          seen = req;
          return http.Response(jsonEncode(<String, dynamic>{}), 200);
        }),
      );

      await client.get('/v1/transfers', authed: true);

      expect(seen.headers.containsKey('x-org-id'), isFalse);
    });

    test('survives the one-shot 401 retry', () async {
      // The retry sends a CLONE of the original request. If the clone
      // dropped the header, every request that happened to arrive on an
      // expired access token would silently fall back to personal
      // billing — intermittently, and only under token expiry, which is
      // the hardest kind of bug to see in the wild.
      final seen = <http.Request>[];
      final tokens = _Token();
      final client = _client(
        MockClient((req) async {
          seen.add(req);
          if (seen.length == 1) {
            return http.Response(jsonEncode(<String, dynamic>{}), 401);
          }
          return http.Response(jsonEncode(<String, dynamic>{'ok': true}), 200);
        }),
        tokens: tokens,
        org: _Org('org-7'),
      );

      await client.get('/v1/transfers', authed: true);

      expect(seen.length, 2);
      expect(tokens.refreshCalls, 1);
      expect(seen[1].headers['x-org-id'], 'org-7');
      expect(seen[1].headers['authorization'], 'Bearer tok2');
    });
  });
}
