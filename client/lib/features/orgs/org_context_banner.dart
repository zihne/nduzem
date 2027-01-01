import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/orgs_api.dart';
import '../auth/auth_providers.dart';

/// Which account a send is being made for, shown where the send is
/// being made (M-org-1a item 5).
///
/// **Why this is on the send screen and not only on the home screen.**
/// Item 4 enrolled a member of exactly one org automatically and said so
/// on the home card, which was the right call for billing but not
/// sufficient once an admin can read the org's activity: the
/// consequence of the context is felt at the moment of sending, and a
/// card two screens back is not where anyone checks it. A member who
/// sends something personal from a work account needs the attribution
/// in front of them, in the same viewport as the Send button.
///
/// **Why it states the consequence rather than the state.** "Rickert
/// LLP" alone is a label. What the sender needs to know is that this
/// send will appear in the firm's activity record and be billed to it,
/// because that is the thing they might want to avoid. The wording is
/// deliberately plain about what the org can and cannot see: an org
/// admin sees that a transfer happened, never its contents, and saying
/// only the first half would be alarming and saying only the second
/// would be misleading.
///
/// Renders NOTHING when the account belongs to no org. A personal
/// account with no memberships has no context to be confused about, and
/// an empty "Sending as yourself" banner on every send would be noise
/// that teaches people to stop reading banners.
class OrgContextBanner extends ConsumerWidget {
  const OrgContextBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(authSessionProvider).valueOrNull;
    final orgs = ref.watch(myOrgsProvider).valueOrNull ?? const <OrgSummary>[];
    if (session == null || orgs.isEmpty) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final orgName = session.orgName;
    final isOrg = session.orgId != null;

    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      color: isOrg ? scheme.secondaryContainer : scheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 8, 12),
        child: Row(
          children: [
            Icon(
              isOrg ? Icons.business_outlined : Icons.person_outline,
              color: isOrg ? scheme.onSecondaryContainer : scheme.onSurface,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isOrg
                        ? 'Sending as ${orgName ?? 'your organisation'}'
                        : 'Sending as yourself',
                    style: text.titleSmall?.copyWith(
                      color: isOrg
                          ? scheme.onSecondaryContainer
                          : scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isOrg
                        ? 'Appears in the organisation’s activity record and '
                            'is billed to it. It still cannot read the file.'
                        : 'Billed to you, and kept only on this device.',
                    style: text.bodySmall?.copyWith(
                      color: isOrg
                          ? scheme.onSecondaryContainer
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: () => showOrgContextSwitcher(context),
              child: const Text('Change'),
            ),
          ],
        ),
      ),
    );
  }
}

/// The switcher itself, as a bottom sheet.
///
/// One sheet shared by the send screen and the home card rather than two
/// implementations, because the two would drift and the one that drifted
/// would be the one nobody tested.
///
/// Switching is applied immediately and persisted as a PREFERENCE, which
/// is what stops the next `refreshMe` from undoing it — see
/// `AuthRepository.syncOrgContext`.
Future<void> showOrgContextSwitcher(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (sheetContext) => const _OrgContextSheet(),
  );
}

class _OrgContextSheet extends ConsumerWidget {
  const _OrgContextSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(authSessionProvider).valueOrNull;
    final orgsAsync = ref.watch(myOrgsProvider);
    final current = session?.orgId;

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Text(
              'Send as',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Text(
              'This decides which account the transfer is billed to and '
              'whose activity record it appears in. It does not change who '
              'can open the file.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          // Flexible + a shrink-wrapped ListView, not a bare Column.
          // The list is as long as the number of memberships, and a
          // Column overflows a short viewport — caught by the widget
          // test at three choices, which is a plausible number for
          // somebody who works with two firms.
          Flexible(
            child: ListView(
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              children: [
                // Plain tiles with a check rather than RadioListTile:
                // the radio group API is deprecated in the pinned SDK in
                // favour of a RadioGroup ancestor, and this repo
                // analyzes clean.
                _ContextTile(
                  title: 'Yourself',
                  subtitle: 'Personal — kept on this device only',
                  icon: Icons.person_outline,
                  selected: current == null,
                  onTap: () => _switch(context, ref, null),
                ),
                ...orgsAsync.when(
                  data: (orgs) => orgs
                      .map(
                        (org) => _ContextTile(
                          title: org.name,
                          subtitle: org.isAdmin ? 'Administrator' : 'Member',
                          icon: Icons.business_outlined,
                          selected: current == org.orgId,
                          onTap: () => _switch(context, ref, org),
                        ),
                      )
                      .toList(growable: false),
                  // A failed membership lookup must NOT silently offer
                  // only "Yourself": that reads as "you are in no
                  // organisation", which is a different and wrong
                  // answer. Say what happened.
                  error: (_, __) => [
                    const ListTile(
                      leading: Icon(Icons.error_outline),
                      title: Text('Could not load your organisations'),
                      subtitle: Text('Check your connection and try again.'),
                    ),
                  ],
                  loading: () => const [
                    ListTile(
                      title: LinearProgressIndicator(),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Future<void> _switch(
    BuildContext context,
    WidgetRef ref,
    OrgSummary? org,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      await ref.read(authSessionProvider.notifier).switchOrgContext(org);
      navigator.pop();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            org == null
                ? 'Now sending as yourself.'
                : 'Now sending as ${org.name}.',
          ),
        ),
      );
    } on Object catch (exc) {
      // Deliberately NOT silent. A switch that failed leaves the user
      // looking at one context and sending under another, which is the
      // single thing this control exists to prevent.
      navigator.pop();
      messenger.showSnackBar(
        SnackBar(content: Text('Could not switch: $exc')),
      );
    }
  }
}

/// One choice in the switcher.
class _ContextTile extends StatelessWidget {
  const _ContextTile({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(icon, color: selected ? scheme.primary : null),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: selected ? Icon(Icons.check, color: scheme.primary) : null,
      selected: selected,
      // Tapping the current context is a no-op rather than disabled: a
      // disabled row in a list of two reads as an error, and re-choosing
      // what you already have should do nothing surprising.
      onTap: selected ? () => Navigator.of(context).pop() : onTap,
    );
  }
}
