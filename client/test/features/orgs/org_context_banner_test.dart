// What the sender is told about which account they are sending for
// (M-org-1a item 5).
//
// The banner is the thing that makes an automatic org default
// defensible. Item 4 enrolled a member of exactly one org with nothing
// on the send screen to say so, which was tolerable only while no admin
// could read the org's activity; item 6 removes that excuse. So these
// tests pin what it SAYS, not merely that it renders — the wording is
// the control.
//
// Three behaviours, each with a failure that matters:
//
//   - an account in no org sees nothing. An always-on "sending as
//     yourself" banner is noise, and noise is how people learn to stop
//     reading banners.
//   - org context names the org AND the consequence. A label alone does
//     not tell anyone what they might want to avoid.
//   - personal context is stated explicitly when the account DOES belong
//     to an org. That state was unreachable before the switcher and
//     invisible if left unrendered, which is how somebody ends up unsure
//     which account they are on.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:nduzem/api/orgs_api.dart';
import 'package:nduzem/features/auth/auth_providers.dart';
import 'package:nduzem/features/auth/auth_repository.dart';
import 'package:nduzem/features/orgs/org_context_banner.dart';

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

OrgSummary _org({String role = 'member'}) => OrgSummary(
      orgId: 'org-1',
      name: 'Rickert LLP',
      myRole: role,
      memberCount: 4,
    );

Widget _wrap({
  required AuthSession session,
  required List<OrgSummary> orgs,
}) =>
    ProviderScope(
      overrides: [
        authSessionProvider.overrideWith(() => _StubSession(session)),
        myOrgsProvider.overrideWith((ref) async => orgs),
      ],
      child: const MaterialApp(
        home: Scaffold(body: OrgContextBanner()),
      ),
    );

void main() {
  testWidgets('an account in no organisation sees no banner at all',
      (tester) async {
    await tester.pumpWidget(_wrap(session: _base, orgs: const []));
    await tester.pumpAndSettle();

    expect(find.byType(Card), findsNothing);
    expect(find.textContaining('Sending as'), findsNothing);
  });

  testWidgets('org context names the organisation and what follows from it',
      (tester) async {
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [_org()],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sending as Rickert LLP'), findsOneWidget);
    // The consequence, not just the state. Both halves matter: that the
    // firm sees the transfer, and that it cannot read the file.
    expect(find.textContaining('activity record'), findsOneWidget);
    expect(find.textContaining('cannot read the file'), findsOneWidget);
    expect(find.text('Change'), findsOneWidget);
  });

  testWidgets('a member sending personally is told so explicitly',
      (tester) async {
    await tester.pumpWidget(_wrap(session: _base, orgs: [_org()]));
    await tester.pumpAndSettle();

    expect(find.text('Sending as yourself'), findsOneWidget);
    expect(find.textContaining('kept only on this device'), findsOneWidget);
    // Still switchable — this is the state a switcher exists to reach.
    expect(find.text('Change'), findsOneWidget);
  });

  testWidgets('the switcher offers personal plus every membership, with the '
      'current one marked', (tester) async {
    await tester.pumpWidget(
      _wrap(
        session: _base.copyWith(orgId: 'org-1', orgName: 'Rickert LLP'),
        orgs: [
          _org(role: 'admin'),
          const OrgSummary(
            orgId: 'org-2',
            name: 'Hale & Co',
            myRole: 'member',
            memberCount: 2,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();

    expect(find.text('Send as'), findsOneWidget);
    expect(find.text('Yourself'), findsOneWidget);
    expect(find.text('Rickert LLP'), findsWidgets);
    expect(find.text('Hale & Co'), findsOneWidget);
    // The sheet says what the choice does and, as importantly, what it
    // does not do — changing context never changes who can open a file.
    expect(
      find.textContaining('does not change who can open the file'),
      findsOneWidget,
    );
    // Role is shown per org: an admin of one firm is an ordinary member
    // of another, and the switcher is where that becomes visible.
    expect(find.text('Administrator'), findsOneWidget);
    expect(find.text('Member'), findsOneWidget);
    // The active context carries the check.
    expect(find.byIcon(Icons.check), findsOneWidget);
  });
}
