// Which organisation this device acts for, and when it stops
// (M-org-1a item 4).
//
// `syncOrgContext` is the only thing that decides whether a send is
// billed to a firm or to the person who made it, and there is no
// switcher UI in this slice — a member of exactly one org is enrolled
// automatically. That makes each branch of the adoption rule worth
// pinning directly rather than inferring from a happy path:
//
//   - no memberships    → personal mode. This is also the REMOVAL path:
//                         a stale `X-Org-Id` 403s every authenticated
//                         request, so failing to clear it is the
//                         difference between a working app and a broken
//                         one.
//   - exactly one       → adopt it. A firm's staff belong to one org,
//                         and making each of them pick it from a list of
//                         one is not a design.
//   - more than one     → keep the current choice if it is still a
//                         membership, otherwise personal mode. Guessing
//                         which of two firms to bill is worse than
//                         billing the person and letting them say.
//
// The persistence assertions matter as much as the returned session: the
// id is read back out of storage on the NEXT cold start, before any
// network call, so the first request after a restart already carries the
// right header.
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import 'package:nduzem/api/api_client.dart';
import 'package:nduzem/api/auth_api.dart';
import 'package:nduzem/api/orgs_api.dart';
import 'package:nduzem/api/users_api.dart';
import 'package:nduzem/crypto/keys.dart';
import 'package:nduzem/features/auth/auth_repository.dart';
import 'package:nduzem/storage/secure_storage.dart';

class _FakeApi extends Mock implements AuthApi {}

class _FakeUsersApi extends Mock implements UsersApi {}

class _FakeOrgsApi extends Mock implements OrgsApi {}

class _FakeKeys extends Mock implements KeypairGenerator {}

class _FakeStore extends Mock implements SecureStore {}

OrgSummary _org(String id, String name, {String role = 'member'}) =>
    OrgSummary(orgId: id, name: name, myRole: role, memberCount: 3);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeOrgsApi orgsApi;
  late _FakeStore store;
  late AuthRepository repo;
  late Map<String, String?> disk;

  const base = AuthSession(
    userId: 'user-1',
    email: 'bob@example.com',
    handle: 'bob',
    fingerprint: '',
    mfaEnabled: false,
    emailVerified: true,
  );

  setUp(() {
    orgsApi = _FakeOrgsApi();
    store = _FakeStore();
    disk = <String, String?>{};

    when(() => store.write(any(), any())).thenAnswer((invocation) async {
      disk[invocation.positionalArguments[0] as String] =
          invocation.positionalArguments[1] as String?;
    });
    when(() => store.delete(any())).thenAnswer((invocation) async {
      disk.remove(invocation.positionalArguments[0] as String);
    });
    when(() => store.read(any())).thenAnswer(
      (invocation) async => disk[invocation.positionalArguments[0] as String],
    );

    repo = AuthRepository(
      api: _FakeApi(),
      usersApi: _FakeUsersApi(),
      orgsApi: orgsApi,
      storage: store,
      keys: _FakeKeys(),
    );
  });

  group('syncOrgContext', () {
    test('adopts the single membership and persists it', () async {
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);

      final session = await repo.syncOrgContext(base);

      expect(session.orgId, 'org-1');
      expect(session.orgName, 'Rickert LLP');
      expect(session.isActingForOrg, isTrue);
      expect(disk[SecureStore.kActiveOrgId], 'org-1');
      // The name is cached so the home screen can say which account a
      // send is billed to on cold start, without a round trip. If
      // nothing said so, the first a new member learned of it would be
      // an invoice.
      expect(disk[SecureStore.kActiveOrgName], 'Rickert LLP');
      // And it is readable through the OrgContext the ApiClient uses,
      // which is the only path that actually sets the header.
      expect(await repo.readActiveOrgId(), 'org-1');
    });

    test('clears everything when the account has no memberships', () async {
      // The removal path. A member taken off a firm's roster keeps a
      // stale id otherwise, and the server 403s every authenticated
      // request carrying it — so the app breaks entirely, not subtly.
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);
      final joined = await repo.syncOrgContext(base);
      expect(joined.orgId, 'org-1');

      when(() => orgsApi.myOrgs()).thenAnswer((_) async => const []);
      final left = await repo.syncOrgContext(joined);

      expect(left.orgId, isNull);
      expect(left.orgName, isNull);
      expect(left.isActingForOrg, isFalse);
      expect(disk.containsKey(SecureStore.kActiveOrgId), isFalse);
      expect(disk.containsKey(SecureStore.kActiveOrgName), isFalse);
      expect(await repo.readActiveOrgId(), isNull);
    });

    test('keeps an existing choice when there are several memberships',
        () async {
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-2', 'Second Firm')]);
      final joined = await repo.syncOrgContext(base);
      expect(joined.orgId, 'org-2');

      // A second membership arrives. With no switcher in this slice, the
      // standing choice is the only non-arbitrary answer.
      when(() => orgsApi.myOrgs()).thenAnswer(
        (_) async => [_org('org-1', 'Rickert LLP'), _org('org-2', 'Second Firm')],
      );
      final after = await repo.syncOrgContext(joined);

      expect(after.orgId, 'org-2');
      expect(after.orgName, 'Second Firm');
    });

    test(
        'falls back to personal mode with several memberships and no '
        'standing choice', () async {
      when(() => orgsApi.myOrgs()).thenAnswer(
        (_) async => [_org('org-1', 'Rickert LLP'), _org('org-3', 'Third')],
      );

      final session = await repo.syncOrgContext(base);

      // Deliberately NOT org-1. Picking the first would bill one firm
      // for another firm's work on nothing better than list order.
      expect(session.orgId, isNull);
      expect(await repo.readActiveOrgId(), isNull);
    });

    test('drops a standing choice that is no longer a membership',
        () async {
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-2', 'Second Firm')]);
      final joined = await repo.syncOrgContext(base);

      // Removed from org-2, added to two others. The old id must not
      // survive just because something is still in the list.
      when(() => orgsApi.myOrgs()).thenAnswer(
        (_) async => [_org('org-1', 'Rickert LLP'), _org('org-3', 'Third')],
      );
      final after = await repo.syncOrgContext(joined);

      expect(after.orgId, isNull);
      expect(disk.containsKey(SecureStore.kActiveOrgId), isFalse);
    });

    test('renames in place when the org is renamed server-side', () async {
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);
      final first = await repo.syncOrgContext(base);
      expect(first.orgName, 'Rickert LLP');

      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert & Co')]);
      final second = await repo.syncOrgContext(first);

      expect(second.orgId, 'org-1');
      expect(second.orgName, 'Rickert & Co');
      expect(disk[SecureStore.kActiveOrgName], 'Rickert & Co');
    });
  });

  group('refreshMe and org context', () {
    late _FakeUsersApi usersApi;

    AuthRepository build() {
      usersApi = _FakeUsersApi();
      return AuthRepository(
        api: _FakeApi(),
        usersApi: usersApi,
        orgsApi: orgsApi,
        storage: store,
        keys: _FakeKeys(),
      );
    }

    void stubMe({required bool verified, DateTime? erasedAt}) {
      when(() => usersApi.me()).thenAnswer(
        (_) async => UserMe(
          userId: 'user-1',
          email: 'bob@example.com',
          handle: 'bob',
          emailVerified: verified,
          mfaEnabled: false,
          isAdmin: false,
          createdAt: DateTime.utc(2026, 12, 31),
          erasedAt: erasedAt,
        ),
      );
    }

    test('does not call /v1/orgs for an unverified account', () async {
      // `GET /v1/orgs` sits behind the server's VerifiedUserDep, so it
      // would 403 — and that 403 means "not verified yet", not "no
      // orgs". Reading it as the latter would silently drop org mode
      // for anyone who refreshes before confirming their address.
      final r = build();
      stubMe(verified: false);
      when(() => store.readBytes(any())).thenAnswer((_) async => null);

      await r.refreshMe(base);

      verifyNever(() => orgsApi.myOrgs());
    });

    test('does not call /v1/orgs for an erased account', () async {
      final r = build();
      stubMe(verified: true, erasedAt: DateTime.utc(2026, 12, 30));
      when(() => store.readBytes(any())).thenAnswer((_) async => null);

      await r.refreshMe(base);

      verifyNever(() => orgsApi.myOrgs());
    });

    test('keeps the existing org context when the lookup fails', () async {
      // A failed lookup is not evidence that the membership ended — the
      // network is the likelier explanation — and clearing on a
      // transient error would move a firm's sends onto an employee's
      // personal balance without anyone asking for it.
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);
      final joined = await repo.syncOrgContext(base);

      final r = build();
      stubMe(verified: true);
      when(() => store.readBytes(any())).thenAnswer((_) async => null);
      when(() => orgsApi.myOrgs()).thenThrow(
        ApiException(statusCode: 503, message: 'upstream down'),
      );

      final after = await r.refreshMe(joined);

      expect(after.orgId, 'org-1');
      expect(after.orgName, 'Rickert LLP');
      expect(disk[SecureStore.kActiveOrgId], 'org-1');
    });
  });
}
