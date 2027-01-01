// Who may manage an organisation's people, and what they are shown
// (M-org-1a item 5).
//
// The screen acts on the ACTIVE org context rather than offering its own
// org picker, because a second way to choose an org is a second source
// of truth and the two would disagree — managing org A while sending as
// org B is a state nobody can hold in their head. That design choice is
// what these tests mostly pin.
//
// The admin check here is a COURTESY, not the control: every route
// behind this screen is gated server-side by `OrgAdminDep`. The test for
// it exists so a member does not arrive at a screen full of actions that
// will 403, not to make a member safe.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:nduzem/api/orgs_api.dart';
import 'package:nduzem/features/auth/auth_providers.dart';
import 'package:nduzem/features/auth/auth_repository.dart';
import 'package:nduzem/features/orgs/team_providers.dart';
import 'package:nduzem/features/orgs/team_screen.dart';

class _StubSession extends AuthNotifier {
  _StubSession(this._session);
  final AuthSession? _session;

  @override
  Future<AuthSession?> build() async => _session;
}

const _base = AuthSession(
  userId: 'u1',
  email: 'bob@firm.example',
  handle: 'bob',
  fingerprint: '',
  mfaEnabled: false,
  emailVerified: true,
);

OrgSummary _org({String role = 'admin'}) => OrgSummary(
      orgId: 'org-1',
      name: 'Rickert LLP',
      myRole: role,
      memberCount: 2,
    );

OrgMember _member({
  String userId = 'u2',
  String? handle = 'alice',
  String role = 'member',
  bool erased = false,
}) =>
    OrgMember(
      userId: userId,
      handle: handle,
      email: erased ? null : '$handle@firm.example',
      erased: erased,
      role: role,
      joinedAt: DateTime.utc(2026, 12, 20),
    );

OrgInviteSummary _invite({String status = 'pending'}) => OrgInviteSummary(
      inviteId: 'inv-1',
      email: 'new@firm.example',
      role: 'member',
      createdAt: DateTime.utc(2026, 12, 28),
      expiresAt: DateTime.utc(2027, 1, 20),
      status: status,
    );

Widget _wrap({
  required AuthSession session,
  required List<OrgSummary> orgs,
  List<OrgMember> members = const [],
  List<OrgInviteSummary> invites = const [],
}) =>
    ProviderScope(
      overrides: [
        authSessionProvider.overrideWith(() => _StubSession(session)),
        myOrgsProvider.overrideWith((ref) async => orgs),
        orgMembersProvider('org-1').overrideWith((ref) async => members),
        orgInvitesProvider('org-1').overrideWith((ref) async => invites),
      ],
      child: const MaterialApp(home: TeamScreen()),
    );

void main() {
  testWidgets('personal mode offers the switcher instead of a roster',
      (tester) async {
    // Not an error state. The screen needs an org to act on, and the
    // way to get one is the switcher — so say that rather than showing
    // an empty team.
    await tester.pumpWidget(_wrap(session: _base, orgs: [_org()]));
    await tester.pumpAndSettle();

    expect(find.text('Choose an organisation'), findsOneWidget);
    expect(find.text('Invite someone'), findsNothing);
    expect(find.text('Members'), findsNothing);
  });

  testWidgets('a member acting for the org is told it is admins only',
      (tester) async {
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [_org(role: 'member')],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Administrators only'), findsOneWidget);
    // And is told what to do about it, naming the org, rather than being
    // left at a dead end.
    expect(find.textContaining('Rickert LLP'), findsOneWidget);
    expect(find.text('Invite someone'), findsNothing);
  });

  testWidgets('an admin gets the invite form, the invitations and the roster',
      (tester) async {
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [_org()],
        members: [_member(handle: 'bob', userId: 'u1', role: 'admin'), _member()],
        invites: [_invite()],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Invite someone'), findsOneWidget);
    expect(find.text('Invitations'), findsOneWidget);
    expect(find.text('new@firm.example'), findsOneWidget);
    expect(find.text('Members'), findsOneWidget);
    expect(find.text('@alice'), findsOneWidget);
    // Invitations default to member, never admin: an invitation that
    // silently conferred admin would hand over the org.
    expect(find.text('Member'), findsWidgets);
    expect(find.text('Revoke'), findsOneWidget);
  });

  testWidgets('the only admin cannot be demoted or removed from the menu',
      (tester) async {
    // The server refuses this with a 409. Reflecting it here is not a
    // duplicate control: it is the difference between a greyed item with
    // a reason and an error the admin has to interpret after the fact.
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [_org()],
        members: [_member(handle: 'bob', userId: 'u1', role: 'admin')],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>).first);
    await tester.pumpAndSettle();

    expect(find.text('Cannot demote the only admin'), findsOneWidget);
    expect(find.text('Cannot remove the only admin'), findsOneWidget);
  });

  testWidgets('an erased member still occupies a seat and can be removed',
      (tester) async {
    // Erasure tombstones the PII columns and leaves the membership. The
    // row has to stay visible and removable, or the seat cannot be
    // freed and the count stays wrong forever.
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [_org()],
        members: [
          _member(handle: 'bob', userId: 'u1', role: 'admin'),
          _member(userId: 'deadbeef-aaaa', handle: null, erased: true),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Removed account'), findsOneWidget);
    expect(find.textContaining('account erased'), findsOneWidget);
    // No promote/demote for a tombstone — there is nobody to promote —
    // but removal must be offered.
    await tester.tap(find.byType(PopupMenuButton<String>).last);
    await tester.pumpAndSettle();
    expect(find.text('Remove from org'), findsOneWidget);
    expect(find.text('Make an administrator'), findsNothing);
  });

  testWidgets('removal is announced as not retroactive', (tester) async {
    // The firm's activity record is a record of what happened, not of
    // who currently works there. An admin who expects removal to erase
    // the history would be wrong in a way that matters.
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [_org()],
        members: [
          _member(handle: 'bob', userId: 'u1', role: 'admin'),
          _member(),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from org'));
    await tester.pumpAndSettle();

    expect(find.textContaining('not retroactive'), findsOneWidget);
    expect(find.textContaining('keep their account'), findsOneWidget);
  });
}
