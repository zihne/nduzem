// Switching between org and personal context (M-org-1a item 5).
//
// Item 4 derived the acting context purely from the membership list, on
// every `refreshMe`. That was shippable only while there was no way to
// choose: the moment a switcher exists, a derived-every-time context
// silently overrides the choice, and the user's next send is billed to
// the firm with the banner cheerfully confirming it. The preference key
// exists to stop that, so these tests pin the precedence rather than the
// happy path.
//
//   preference = personal          → personal, whatever the memberships
//   preference = an org we are in  → that org, even among several
//   preference = an org we LEFT    → dropped, default applies SAME pass
//   no preference, one membership  → adopt (item 4's rule, preserved)
//
// The storage assertions carry as much weight as the returned session:
// the preference is what the NEXT refresh reads, so a switch that
// updated only the session would be undone within seconds and look like
// a flickering bug rather than a missing write.
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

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

  group('setOrgContext', () {
    test('switching to personal records the choice, not just the state',
        () async {
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);
      final inOrg = await repo.syncOrgContext(base);
      expect(inOrg.orgId, 'org-1');

      final personal = await repo.setOrgContext(inOrg, null);

      expect(personal.orgId, isNull);
      expect(personal.orgName, isNull);
      expect(personal.isActingForOrg, isFalse);
      // The context is gone...
      expect(disk.containsKey(SecureStore.kActiveOrgId), isFalse);
      expect(disk.containsKey(SecureStore.kActiveOrgName), isFalse);
      // ...and the CHOICE is recorded, which is the part that survives
      // the next refresh. Without this key the line above is undone
      // within seconds.
      expect(disk[SecureStore.kOrgContextPref], SecureStore.orgContextPersonal);
      // And the header is no longer attached at all.
      expect(await repo.readActiveOrgId(), isNull);
    });

    test('switching to an org records both the context and the choice',
        () async {
      final session = await repo.setOrgContext(
        base,
        _org('org-2', 'Hale & Co'),
      );

      expect(session.orgId, 'org-2');
      expect(session.orgName, 'Hale & Co');
      expect(disk[SecureStore.kActiveOrgId], 'org-2');
      expect(disk[SecureStore.kActiveOrgName], 'Hale & Co');
      expect(disk[SecureStore.kOrgContextPref], 'org-2');
      expect(await repo.readActiveOrgId(), 'org-2');
    });
  });

  group('syncOrgContext honours a stored preference', () {
    test(
        'a deliberate personal choice survives a refresh with one membership',
        () async {
      // THE REGRESSION THIS KEY EXISTS FOR. Before item 5 this case put
      // the member straight back into org mode, and the next file they
      // sent was billed to the firm and written into its activity
      // record — a personal send attributed to an employer, with no
      // step the user could have taken to prevent it.
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);
      final personal = await repo.setOrgContext(base, null);

      final after = await repo.syncOrgContext(personal);

      expect(after.orgId, isNull);
      expect(after.isActingForOrg, isFalse);
      expect(disk.containsKey(SecureStore.kActiveOrgId), isFalse);
      expect(disk[SecureStore.kOrgContextPref], SecureStore.orgContextPersonal);
    });

    test('a chosen org wins over the one already in the session', () async {
      when(() => orgsApi.myOrgs()).thenAnswer(
        (_) async => [_org('org-1', 'Rickert LLP'), _org('org-2', 'Hale & Co')],
      );
      // Acting for org-1, but the user has since chosen org-2.
      final chosen = await repo.setOrgContext(
        base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        _org('org-2', 'Hale & Co'),
      );

      final after = await repo.syncOrgContext(chosen);

      expect(after.orgId, 'org-2');
      expect(after.orgName, 'Hale & Co');
    });

    test('a preference for an org we have left is dropped, and the default '
        'applies in the same pass', () async {
      // Removed from org-2 while still a member of org-1. Deferring the
      // fallback to the next refresh would land the user in personal
      // mode now and in org-1 a moment later, which is not a sequence
      // any user could follow.
      await repo.setOrgContext(base, _org('org-2', 'Hale & Co'));
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);

      final after = await repo.syncOrgContext(base);

      expect(after.orgId, 'org-1');
      expect(after.orgName, 'Rickert LLP');
      // The stale preference is gone rather than left to mislead the
      // next pass.
      expect(disk.containsKey(SecureStore.kOrgContextPref), isFalse);
    });

    test('losing the last membership clears a stale org preference and the '
        'header with it', () async {
      await repo.setOrgContext(base, _org('org-1', 'Rickert LLP'));
      when(() => orgsApi.myOrgs()).thenAnswer((_) async => []);

      final after = await repo.syncOrgContext(
        base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
      );

      expect(after.orgId, isNull);
      expect(disk.containsKey(SecureStore.kOrgContextPref), isFalse);
      expect(disk.containsKey(SecureStore.kActiveOrgId), isFalse);
      // The point of clearing: a stale X-Org-Id 403s EVERY authenticated
      // request, so this is the difference between a working app and one
      // that appears broken everywhere at once.
      expect(await repo.readActiveOrgId(), isNull);
    });

    test('with no preference, one membership is still adopted', () async {
      // Item 4's rule, preserved. A firm's staff belong to one org, and
      // the send screen now states the consequence — which is what makes
      // an automatic default defensible rather than a trap.
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);

      final after = await repo.syncOrgContext(base);

      expect(after.orgId, 'org-1');
      // Note what is NOT written: adoption is a default, not a choice,
      // so it leaves no preference behind. Recording one here would make
      // the automatic case indistinguishable from a deliberate one, and
      // a later "personal" default could never be introduced.
      expect(disk.containsKey(SecureStore.kOrgContextPref), isFalse);
    });

    test('an unreadable preference falls back to the default, not to '
        'personal', () async {
      // Corrupt storage, or a sentinel written by a future build this
      // one does not understand. Mutation testing found that the
      // explicit personal branch was a no-op before this case existed:
      // an unrecognised preference matched no org and produced personal
      // mode by accident, which made "the user chose personal" and "we
      // could not read the byte" indistinguishable. Inferring consent to
      // a billing change from an unparseable value is the wrong
      // direction, so it falls back to the ordinary default.
      disk[SecureStore.kOrgContextPref] = 'not-a-uuid-and-not-personal';
      when(() => orgsApi.myOrgs())
          .thenAnswer((_) async => [_org('org-1', 'Rickert LLP')]);

      final after = await repo.syncOrgContext(base);

      expect(after.orgId, 'org-1');
    });

    test('a personal preference is kept even with several memberships',
        () async {
      when(() => orgsApi.myOrgs()).thenAnswer(
        (_) async => [_org('org-1', 'Rickert LLP'), _org('org-2', 'Hale & Co')],
      );
      final personal = await repo.setOrgContext(base, null);

      final after = await repo.syncOrgContext(personal);

      expect(after.orgId, isNull);
      expect(disk[SecureStore.kOrgContextPref], SecureStore.orgContextPersonal);
    });
  });
}
