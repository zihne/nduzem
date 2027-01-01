import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/api_client.dart';
import '../../api/orgs_api.dart';
import '../../widgets/max_width_content.dart';
import '../auth/auth_providers.dart';
import 'org_context_banner.dart';
import 'team_providers.dart';

/// Manage an organisation's people (M-org-1a item 5).
///
/// **It acts on the ACTIVE org context, not on a separate selector.**
/// A second way to choose an org would be a second source of truth, and
/// the two would disagree — an admin managing org A while sending as
/// org B is a state nobody can hold in their head. Personal mode
/// therefore shows the switcher rather than a roster.
///
/// **Admin-only, and the hiding is a courtesy.** Every route behind this
/// screen is gated by `OrgAdminDep` server-side; a member who reaches
/// the screen anyway sees the 403 as an error rather than a partial
/// roster. The UI check exists so they do not get there, not to make
/// them safe.
class TeamScreen extends ConsumerWidget {
  const TeamScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(authSessionProvider).valueOrNull;
    final orgs = ref.watch(myOrgsProvider).valueOrNull ?? const <OrgSummary>[];
    final orgId = session?.orgId;

    OrgSummary? active;
    for (final org in orgs) {
      if (org.orgId == orgId) active = org;
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Team')),
      body: MaxWidthContent(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: _body(context, ref, active),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, WidgetRef ref, OrgSummary? active) {
    if (active == null) {
      // Either personal mode, or an org context whose membership the
      // list has not caught up with. Both are fixed the same way.
      return ListView(
        children: [
          const OrgContextBanner(),
          const SizedBox(height: 8),
          Text(
            'Switch to an organisation to manage its people.',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () => showOrgContextSwitcher(context),
            icon: const Icon(Icons.swap_horiz),
            label: const Text('Choose an organisation'),
          ),
        ],
      );
    }

    if (!active.isAdmin) {
      return _Notice(
        icon: Icons.lock_outline,
        title: 'Administrators only',
        detail: 'Ask an administrator of ${active.name} to change members '
            'or send invitations.',
      );
    }

    return _AdminBody(org: active);
  }
}

class _AdminBody extends ConsumerWidget {
  const _AdminBody({required this.org});

  final OrgSummary org;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final members = ref.watch(orgMembersProvider(org.orgId));
    final invites = ref.watch(orgInvitesProvider(org.orgId));
    final text = Theme.of(context).textTheme;

    return RefreshIndicator(
      onRefresh: () async {
        ref.invalidate(orgMembersProvider(org.orgId));
        ref.invalidate(orgInvitesProvider(org.orgId));
        await ref.read(orgMembersProvider(org.orgId).future);
      },
      child: ListView(
        children: [
          Text(org.name, style: text.titleLarge),
          const SizedBox(height: 4),
          Text(
            'You administer this organisation. Members send under its '
            'name and its activity record; nobody here can read what is '
            'sent.',
            style: text.bodySmall,
          ),
          const SizedBox(height: 20),
          _InviteForm(org: org),
          const SizedBox(height: 24),
          Text('Invitations', style: text.titleMedium),
          const SizedBox(height: 8),
          invites.when(
            data: (list) => list.isEmpty
                ? Text('None outstanding.', style: text.bodySmall)
                : Column(
                    children: list
                        .map((i) => _InviteRow(org: org, invite: i))
                        .toList(growable: false),
                  ),
            loading: () => const LinearProgressIndicator(),
            error: (exc, __) => _ErrorLine(exc: exc),
          ),
          const SizedBox(height: 24),
          Text('Members', style: text.titleMedium),
          const SizedBox(height: 8),
          members.when(
            data: (list) => Column(
              children: list
                  .map(
                    (m) => _MemberRow(
                      org: org,
                      member: m,
                      adminCount: list.where((x) => x.isAdmin).length,
                      isSelf: m.userId ==
                          ref.watch(authSessionProvider).valueOrNull?.userId,
                    ),
                  )
                  .toList(growable: false),
            ),
            loading: () => const LinearProgressIndicator(),
            error: (exc, __) => _ErrorLine(exc: exc),
          ),
          const SizedBox(height: 32),
        ],
      ),
    );
  }
}

/// Invite an address. Deliberately the first thing on the screen: it is
/// the reason an admin opens it.
class _InviteForm extends ConsumerStatefulWidget {
  const _InviteForm({required this.org});

  final OrgSummary org;

  @override
  ConsumerState<_InviteForm> createState() => _InviteFormState();
}

class _InviteFormState extends ConsumerState<_InviteForm> {
  final _email = TextEditingController();
  String _role = 'member';
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final email = _email.text.trim();
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _error = 'Enter an email address.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final messenger = ScaffoldMessenger.of(context);
    try {
      final api = await ref.read(orgsApiProvider.future);
      final created = await api.createInvite(
        widget.org.orgId,
        email: email,
        role: _role,
      );
      _email.clear();
      ref.invalidate(orgInvitesProvider(widget.org.orgId));
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            created.emailSent
                // Note what this does NOT say: whether they already had
                // an account. The server will not tell us, because an
                // answer would make every admin an account-existence
                // oracle over the whole user base.
                ? 'Invitation sent to ${created.email}.'
                : 'Invitation created, but the email did not go out. '
                    'Send them the link another way, or revoke and retry.',
          ),
        ),
      );
    } on ApiException catch (exc) {
      // The server distinguishes these, so the UI does too. "Invalid"
      // for all of them would send an admin hunting for a typo that is
      // not there.
      setState(() {
        _error = switch (exc.statusCode) {
          409 => 'They are already a member of ${widget.org.name}.',
          429 => 'That address was invited in the last few minutes. '
              'Revoke the outstanding invitation to send another.',
          400 => exc.message,
          403 => 'Only an administrator can invite people.',
          _ => exc.message,
        };
      });
    } on Object catch (exc) {
      setState(() => _error = 'Could not invite: $exc');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Invite someone',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _email,
          enabled: !_busy,
          keyboardType: TextInputType.emailAddress,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Email address',
            hintText: 'name@firm.example',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _busy ? null : _submit(),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'member', label: Text('Member')),
                  ButtonSegment(value: 'admin', label: Text('Admin')),
                ],
                selected: {_role},
                onSelectionChanged: _busy
                    ? null
                    : (s) => setState(() => _role = s.first),
              ),
            ),
            const SizedBox(width: 12),
            FilledButton(
              onPressed: _busy ? null : _submit,
              child: _busy
                  ? const SizedBox(
                      height: 16,
                      width: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Invite'),
            ),
          ],
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
      ],
    );
  }
}

class _InviteRow extends ConsumerWidget {
  const _InviteRow({required this.org, required this.invite});

  final OrgSummary org;
  final OrgInviteSummary invite;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        invite.isExpired ? Icons.schedule : Icons.mail_outline,
        color: invite.isExpired ? scheme.outline : null,
      ),
      title: Text(invite.email ?? 'Address unavailable'),
      subtitle: Text(
        invite.isExpired
            ? 'Expired — invite again to send a new link'
            : 'Invited as ${invite.role} · expires '
                '${_days(invite.expiresAt)}',
      ),
      trailing: TextButton(
        onPressed: () async {
          final messenger = ScaffoldMessenger.of(context);
          try {
            final api = await ref.read(orgsApiProvider.future);
            await api.revokeInvite(org.orgId, invite.inviteId);
            ref.invalidate(orgInvitesProvider(org.orgId));
            messenger.showSnackBar(
              const SnackBar(content: Text('Invitation revoked.')),
            );
          } on Object catch (exc) {
            messenger.showSnackBar(
              SnackBar(content: Text('Could not revoke: $exc')),
            );
          }
        },
        child: const Text('Revoke'),
      ),
    );
  }

  String _days(DateTime when) {
    final left = when.difference(DateTime.now().toUtc());
    if (left.isNegative) return 'now';
    if (left.inDays >= 1) return 'in ${left.inDays} day(s)';
    return 'in ${left.inHours} hour(s)';
  }
}

class _MemberRow extends ConsumerWidget {
  const _MemberRow({
    required this.org,
    required this.member,
    required this.adminCount,
    required this.isSelf,
  });

  final OrgSummary org;
  final OrgMember member;
  final int adminCount;
  final bool isSelf;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    // The server refuses to demote or remove the last admin. Reflecting
    // that here is not a duplicate control, it is the difference between
    // a greyed-out action with a reason and a 409 the admin has to read.
    final lastAdmin = member.isAdmin && adminCount <= 1;

    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: CircleAvatar(
        backgroundColor:
            member.erased ? scheme.surfaceContainerHighest : null,
        child: Icon(
          member.erased
              ? Icons.person_off_outlined
              : (member.isAdmin
                  ? Icons.shield_outlined
                  : Icons.person_outline),
        ),
      ),
      title: Text(member.label),
      subtitle: Text(
        [
          member.isAdmin ? 'Administrator' : 'Member',
          if (isSelf) 'you',
          if (member.erased) 'account erased',
          if (member.email != null && !member.erased) member.email!,
        ].join(' · '),
      ),
      trailing: PopupMenuButton<String>(
        onSelected: (choice) => _act(context, ref, choice),
        itemBuilder: (_) => [
          if (!member.erased)
            PopupMenuItem(
              value: member.isAdmin ? 'demote' : 'promote',
              enabled: !lastAdmin,
              child: Text(
                member.isAdmin
                    ? (lastAdmin
                        ? 'Cannot demote the only admin'
                        : 'Make a member')
                    : 'Make an administrator',
              ),
            ),
          PopupMenuItem(
            value: 'remove',
            enabled: !lastAdmin,
            child: Text(
              lastAdmin ? 'Cannot remove the only admin' : 'Remove from org',
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _act(
    BuildContext context,
    WidgetRef ref,
    String choice,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    if (choice == 'remove') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('Remove ${member.label}?'),
          content: Text(
            isSelf
                ? 'You will leave ${org.name} and lose access to its '
                    'activity. Transfers you already sent for it stay in '
                    'its record.'
                : 'They keep their account and their own history. '
                    'Transfers they already sent for ${org.name} stay in '
                    'its record — removal is not retroactive.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Remove'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    try {
      final api = await ref.read(orgsApiProvider.future);
      if (choice == 'remove') {
        await api.removeMember(org.orgId, member.userId);
      } else {
        await api.updateMemberRole(
          org.orgId,
          member.userId,
          role: choice == 'promote' ? 'admin' : 'member',
        );
      }
      ref.invalidate(orgMembersProvider(org.orgId));
      // Removing yourself, or demoting yourself, changes what this
      // device may do — including whether this screen should still be
      // open. Re-derive the session's context rather than guessing.
      if (isSelf) {
        ref.invalidate(myOrgsProvider);
        await ref.read(authSessionProvider.notifier).refreshMe();
      }
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            choice == 'remove' ? 'Removed.' : 'Role updated.',
          ),
        ),
      );
    } on ApiException catch (exc) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            exc.statusCode == 409
                ? 'An organisation must keep at least one administrator. '
                    'Promote somebody first.'
                : exc.message,
          ),
        ),
      );
    } on Object catch (exc) {
      messenger.showSnackBar(SnackBar(content: Text('Failed: $exc')));
    }
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    required this.icon,
    required this.title,
    required this.detail,
  });

  final IconData icon;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 40),
          const SizedBox(height: 12),
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(detail, textAlign: TextAlign.center),
        ],
      ),
    );
  }
}

class _ErrorLine extends StatelessWidget {
  const _ErrorLine({required this.exc});

  final Object exc;

  @override
  Widget build(BuildContext context) {
    // Copied to a local because promotion does not apply to fields.
    final error = exc;
    final message = error is ApiException && error.statusCode == 403
        ? 'Only an administrator can see this.'
        : 'Could not load. Pull to retry.';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Text(
        message,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    );
  }
}
