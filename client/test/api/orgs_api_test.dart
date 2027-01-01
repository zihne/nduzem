import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:nduzem/api/api_client.dart';
import 'package:nduzem/api/orgs_api.dart';

class _FakeClient extends Mock implements ApiClient {}

void main() {
  setUpAll(() => registerFallbackValue(<String, dynamic>{}));

  late _FakeClient client;
  late OrgsApi api;

  setUp(() {
    client = _FakeClient();
    api = OrgsApi(client);
  });

  group('myOrgs', () {
    test('is authenticated and parses role + member count', () async {
      when(() => client.get(any(), authed: any(named: 'authed'))).thenAnswer(
        (_) async => <String, dynamic>{
          'orgs': <dynamic>[
            <String, dynamic>{
              'org_id': 'org-1',
              'name': 'Rickert LLP',
              'plan_tier': 'team',
              'region': 'eu',
              'created_at': '2026-12-31T10:00:00Z',
              'my_role': 'admin',
              'member_count': 4,
            },
          ],
        },
      );

      final orgs = await api.myOrgs();

      final captured =
          verify(() => client.get(captureAny(), authed: captureAny(named: 'authed')))
              .captured;
      expect(captured[0] as String, '/v1/orgs');
      expect(captured[1] as bool, isTrue);
      expect(orgs, hasLength(1));
      expect(orgs.single.orgId, 'org-1');
      expect(orgs.single.name, 'Rickert LLP');
      // `my_role` is org-scoped and must not be confused with the
      // platform-admin flag on `/v1/users/me` — an org admin is an
      // ordinary user everywhere else.
      expect(orgs.single.isAdmin, isTrue);
      expect(orgs.single.memberCount, 4);
    });

    test('an absent or empty list means personal mode, not an error',
        () async {
      // The server omits nothing today, but a client that threw on a
      // missing key would turn "you belong to no organisation" — the
      // ordinary state for almost every user — into a crash.
      when(() => client.get(any(), authed: any(named: 'authed')))
          .thenAnswer((_) async => <String, dynamic>{});

      expect(await api.myOrgs(), isEmpty);
    });
  });

  group('previewInvite', () {
    test('is UNAUTHENTICATED and puts the token in the path', () async {
      // The invitee usually has no account at all, which is the whole
      // reason this endpoint exists. Sending `authed: true` would make
      // the client attach an Authorization header it does not have and
      // would defeat the point.
      when(() => client.get(any())).thenAnswer(
        (_) async => <String, dynamic>{
          'org_name': 'Rickert LLP',
          'email': 'bob@example.com',
          'role': 'member',
          'expires_at': '2027-01-07T10:00:00Z',
        },
      );

      final preview = await api.previewInvite('tok-abc');

      final captured = verify(() => client.get(captureAny())).captured;
      expect(captured.single as String, '/v1/orgs/invites/tok-abc');
      expect(preview.orgName, 'Rickert LLP');
      expect(preview.email, 'bob@example.com');
      expect(preview.isForAdmin, isFalse);
    });
  });

  group('acceptInvite', () {
    test('posts the token authenticated and returns the joined org',
        () async {
      when(
        () => client.post(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'org_id': 'org-1',
          'name': 'Rickert LLP',
          'plan_tier': 'team',
          'region': 'eu',
          'created_at': '2026-12-31T10:00:00Z',
          'my_role': 'member',
          'member_count': 2,
        },
      );

      final org = await api.acceptInvite('tok-abc');

      final captured = verify(
        () => client.post(
          captureAny(),
          body: captureAny(named: 'body'),
          authed: captureAny(named: 'authed'),
        ),
      ).captured;
      // mocktail returns the positional captures first, then the named
      // ones ordered BY NAME — so `authed` precedes `body`, whatever
      // order they were written in above.
      expect(captured[0] as String, '/v1/orgs/invites/accept');
      // Verified account required server-side.
      expect(captured[1] as bool, isTrue);
      // The token travels in the body, not the URL, so it stays out of
      // access logs (ADR-0022).
      expect(captured[2] as Map<String, dynamic>, {'token': 'tok-abc'});
      expect(org.name, 'Rickert LLP');
      expect(org.isAdmin, isFalse);
    });
  });
}
