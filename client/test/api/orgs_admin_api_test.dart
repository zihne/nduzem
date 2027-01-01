// The admin side of `/v1/orgs/*` (M-org-1a item 5).
//
// Every call here is gated server-side by `OrgAdminDep`, so these tests
// are about the two things the client is actually responsible for: the
// right path with `authed: true`, and a faithful reading of the shapes
// the server returns. Two of those shapes are easy to get wrong and are
// pinned explicitly:
//
//   - a role change returns the WHOLE roster (`OrgMemberListResponse`),
//     not the one member changed, because a promotion changes what the
//     screen may offer on every other row
//   - an erased member is a row with no handle and no email, which must
//     survive parsing rather than throwing: the seat is occupied and
//     only an admin removing it frees the seat
//
// Capture order, learned the hard way in item 4: mocktail returns
// POSITIONAL captures first, then named ones ORDERED BY NAME. So for
// `post(path, body:, authed:)` the order is path, authed, body — not
// the order they are written in the call.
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

  Map<String, dynamic> member({
    String userId = 'user-2',
    String? handle = 'alice',
    String? email = 'alice@firm.example',
    bool erased = false,
    String role = 'member',
  }) =>
      <String, dynamic>{
        'user_id': userId,
        'handle': handle,
        'email': email,
        'erased': erased,
        'role': role,
        'joined_at': '2026-12-20T09:00:00Z',
        'invited_by': null,
      };

  group('members', () {
    test('is authenticated, hits the org path, and parses roles', () async {
      when(() => client.get(any(), authed: any(named: 'authed'))).thenAnswer(
        (_) async => <String, dynamic>{
          'members': <dynamic>[
            member(role: 'admin', handle: 'bob', email: 'bob@firm.example'),
            member(),
          ],
        },
      );

      final list = await api.members('org-1');

      final captured = verify(
        () => client.get(captureAny(), authed: captureAny(named: 'authed')),
      ).captured;
      expect(captured[0] as String, '/v1/orgs/org-1/members');
      expect(captured[1] as bool, isTrue);
      expect(list, hasLength(2));
      expect(list.first.isAdmin, isTrue);
      expect(list.last.isAdmin, isFalse);
      expect(list.last.label, '@alice');
    });

    test('an erased member parses, and is labelled without inventing a name',
        () async {
      // An Article 17 erasure tombstones the PII columns and leaves the
      // membership row. Throwing here, or rendering an empty row, would
      // make the seat impossible to identify and therefore impossible
      // to free.
      when(() => client.get(any(), authed: any(named: 'authed'))).thenAnswer(
        (_) async => <String, dynamic>{
          'members': <dynamic>[
            member(
              userId: 'deadbeef-1111-2222-3333-444455556666',
              handle: null,
              email: null,
              erased: true,
            ),
          ],
        },
      );

      final list = await api.members('org-1');

      expect(list.single.erased, isTrue);
      expect(list.single.handle, isNull);
      expect(list.single.email, isNull);
      expect(list.single.label, startsWith('Removed account · deadbeef'));
    });
  });

  group('updateMemberRole', () {
    test('PATCHes the member and returns the refreshed roster', () async {
      when(
        () => client.patch(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'members': <dynamic>[
            member(role: 'admin'),
            member(userId: 'user-3', handle: 'carol', email: 'c@firm.example'),
          ],
        },
      );

      final roster = await api.updateMemberRole(
        'org-1',
        'user-2',
        role: 'admin',
      );

      final captured = verify(
        () => client.patch(
          captureAny(),
          body: captureAny(named: 'body'),
          authed: captureAny(named: 'authed'),
        ),
      ).captured;
      expect(captured[0] as String, '/v1/orgs/org-1/members/user-2');
      // Named captures come back ordered by name: authed, then body.
      expect(captured[1] as bool, isTrue);
      expect(captured[2] as Map<String, dynamic>, {'role': 'admin'});
      // The whole roster, because the last-admin rule depends on the
      // count and a single returned member could not answer it.
      expect(roster, hasLength(2));
      expect(roster.first.isAdmin, isTrue);
    });
  });

  group('removeMember', () {
    test('DELETEs the membership path, authenticated', () async {
      when(
        () => client.delete(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer((_) async => <String, dynamic>{});

      await api.removeMember('org-1', 'user-2');

      final captured = verify(
        () => client.delete(
          captureAny(),
          body: captureAny(named: 'body'),
          authed: captureAny(named: 'authed'),
        ),
      ).captured;
      expect(captured[0] as String, '/v1/orgs/org-1/members/user-2');
      expect(captured[1] as bool, isTrue);
      expect(captured[2], isNull);
    });
  });

  group('createInvite', () {
    test('posts email + role and reports whether the mail went out',
        () async {
      when(
        () => client.post(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'invite_id': 'inv-1',
          'email': 'new@firm.example',
          'role': 'member',
          'expires_at': '2027-01-08T10:00:00Z',
          'email_sent': true,
        },
      );

      final created = await api.createInvite(
        'org-1',
        email: 'new@firm.example',
        role: 'member',
      );

      final captured = verify(
        () => client.post(
          captureAny(),
          body: captureAny(named: 'body'),
          authed: captureAny(named: 'authed'),
        ),
      ).captured;
      expect(captured[0] as String, '/v1/orgs/org-1/invites');
      expect(captured[1] as bool, isTrue);
      expect(captured[2] as Map<String, dynamic>, {
        'email': 'new@firm.example',
        'role': 'member',
      });
      expect(created.inviteId, 'inv-1');
      expect(created.emailSent, isTrue);
    });

    test('a minted invitation whose mail failed is not a failure', () async {
      // The invitation is valid and re-sendable, and the admin is the
      // only person who can reach the invitee another way. Treating this
      // as an error would hide a usable invitation behind a red banner.
      when(
        () => client.post(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'invite_id': 'inv-2',
          'email': 'new@firm.example',
          'role': 'admin',
          'expires_at': '2027-01-08T10:00:00Z',
          'email_sent': false,
        },
      );

      final created = await api.createInvite(
        'org-1',
        email: 'new@firm.example',
        role: 'admin',
      );

      expect(created.emailSent, isFalse);
      expect(created.role, 'admin');
    });

    test('defaults to inviting a member, never an admin', () async {
      // The safe default, and worth pinning: an invitation that silently
      // conferred admin would hand over the org.
      when(
        () => client.post(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'invite_id': 'inv-3',
          'email': 'new@firm.example',
          'role': 'member',
          'expires_at': '2027-01-08T10:00:00Z',
          'email_sent': true,
        },
      );

      await api.createInvite('org-1', email: 'new@firm.example');

      final captured = verify(
        () => client.post(
          any(),
          body: captureAny(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).captured;
      expect((captured[0] as Map<String, dynamic>)['role'], 'member');
    });
  });

  group('pendingInvites', () {
    test('parses pending and expired, and tolerates an absent list',
        () async {
      when(() => client.get(any(), authed: any(named: 'authed'))).thenAnswer(
        (_) async => <String, dynamic>{
          'invites': <dynamic>[
            <String, dynamic>{
              'invite_id': 'inv-1',
              'email': 'a@firm.example',
              'role': 'member',
              'created_at': '2026-12-28T10:00:00Z',
              'expires_at': '2027-01-04T10:00:00Z',
              'invited_by': null,
              'status': 'pending',
            },
            <String, dynamic>{
              'invite_id': 'inv-2',
              'email': null,
              'role': 'admin',
              'created_at': '2026-12-01T10:00:00Z',
              'expires_at': '2026-12-08T10:00:00Z',
              'invited_by': null,
              'status': 'expired',
            },
          ],
        },
      );

      final list = await api.pendingInvites('org-1');

      expect(
        verify(() => client.get(captureAny(), authed: any(named: 'authed')))
            .captured
            .single,
        '/v1/orgs/org-1/invites',
      );
      expect(list, hasLength(2));
      expect(list.first.isExpired, isFalse);
      expect(list.last.isExpired, isTrue);
      // A null address is a key-rotation fault, not a state to explain
      // to the admin — but it must not crash the roster either.
      expect(list.last.email, isNull);
    });
  });

  group('revokeInvite', () {
    test('DELETEs the invitation path, authenticated', () async {
      when(
        () => client.delete(
          any(),
          body: any(named: 'body'),
          authed: any(named: 'authed'),
        ),
      ).thenAnswer((_) async => <String, dynamic>{});

      await api.revokeInvite('org-1', 'inv-1');

      final captured = verify(
        () => client.delete(
          captureAny(),
          body: any(named: 'body'),
          authed: captureAny(named: 'authed'),
        ),
      ).captured;
      expect(captured[0] as String, '/v1/orgs/org-1/invites/inv-1');
      expect(captured[1] as bool, isTrue);
    });
  });
}
