import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../api/api_client.dart';
import '../../api/orgs_api.dart';
import '../../widgets/max_width_content.dart';
import '../auth/auth_providers.dart';
import '../auth/auth_repository.dart';

/// Where an invitation link lands (M-org-1a item 4).
///
/// The server mails `<user_facing_base_url>/org-invite?token=…`, and
/// until this screen existed that URL went nowhere: a signed-out
/// invitee was redirected to `/login` by the router, and a signed-in one
/// hit GoRouter's error page. The whole invitation feature was
/// unreachable by a human.
///
/// **Reachable while signed out, by necessity.** The common invitee has
/// no account — that is the point of the feature for a firm onboarding
/// its staff — so this screen has to be able to say what the invitation
/// is before asking anyone to create anything. See the `/org-invite`
/// entry in the router's `atAuthSurface` list.
///
/// Five states, each with a different thing to ask of the user:
///
///   1. loading the preview;
///   2. the token is dead — one generic message, because the server
///      gives one generic 400 and will not say which of absent / used /
///      revoked / expired it was;
///   3. signed out — show what it is, then register or sign in;
///   4. signed in but unverified — confirm the address first, because
///      accepting requires a verified account;
///   5. signed in and verified — one button, and the 403 branch for
///      "you are signed in as somebody else".
class OrgInviteScreen extends ConsumerStatefulWidget {
  const OrgInviteScreen({super.key, required this.token});

  final String token;

  @override
  ConsumerState<OrgInviteScreen> createState() => _OrgInviteScreenState();
}

class _OrgInviteScreenState extends ConsumerState<OrgInviteScreen> {
  InvitePreview? _preview;
  bool _loading = true;
  String? _deadReason;
  String? _error;
  bool _wrongAddress = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final api = await ref.read(orgsApiProvider.future);
      final preview = await api.previewInvite(widget.token);
      // Only remember a token the server has just confirmed is live.
      // Parking an unvalidated one would have the home screen offering
      // to finish an invitation that never existed.
      final pending = ref.read(pendingInviteStoreProvider);
      await pending.remember(widget.token);
      // The home screen's "invitation waiting" card reads a
      // FutureProvider that caches its first answer. Without this, a
      // signed-in user who opens an invitation and taps "Not now" would
      // find nothing offering to finish it.
      ref.invalidate(pendingInviteTokenProvider);
      if (!mounted) return;
      setState(() {
        _preview = preview;
        _loading = false;
      });
    } on ApiException catch (exc) {
      // Every dead token is the same 400. Do not try to tell them
      // apart — the server deliberately will not say, so that a caller
      // cannot learn whether a given token ever existed.
      final pending = ref.read(pendingInviteStoreProvider);
      await pending.clear();
      ref.invalidate(pendingInviteTokenProvider);
      if (!mounted) return;
      setState(() {
        _deadReason = exc.statusCode == 400
            ? 'This invitation is no longer valid. It may have been used '
                'already, withdrawn, or expired. Ask whoever invited you '
                'to send a new one.'
            : exc.message;
        _loading = false;
      });
    }
  }

  Future<void> _accept() async {
    setState(() {
      _busy = true;
      _error = null;
      _wrongAddress = false;
    });
    try {
      final api = await ref.read(orgsApiProvider.future);
      final org = await api.acceptInvite(widget.token);
      await ref.read(pendingInviteStoreProvider).clear();
      // Without the invalidate the card survives its own token: the
      // user joins, lands back on the home screen, and is still invited
      // to finish an invitation that has just been spent — which, when
      // tapped, previews as "no longer valid". Storage was right and
      // only the cached read was stale.
      ref.invalidate(pendingInviteTokenProvider);
      // The membership list is now wrong in every cached copy of it.
      ref.invalidate(myOrgsProvider);
      // ACCEPTING OUTRANKS AN EARLIER "PERSONAL" CHOICE (M-org-1a item
      // 5). Once a switcher exists, a user can be sitting on a stored
      // preference for personal mode — and that preference now survives
      // `refreshMe`, by design. Accepting an invitation to a firm is as
      // plain a statement of intent about that firm as exists, so the
      // accept path switches the context to it rather than leaving the
      // new member's work sends billed to themselves. This is the one
      // place a choice is made on the user's behalf, and it is made in
      // the direction they just asked for.
      await ref.read(authSessionProvider.notifier).switchOrgContext(org);
      // Still refresh: `/v1/users/me` carries more than org context, and
      // the screen the user lands on reads all of it.
      await ref.read(authSessionProvider.notifier).refreshMe();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('You have joined ${org.name}.')),
      );
      context.go('/');
    } on ApiException catch (exc) {
      if (exc.statusCode == 403) {
        // Two different 403s arrive here and the user can act on both,
        // so neither is shown as a bare error:
        //   - signed in as the wrong person (the server checks the
        //     invited address, not just the token);
        //   - account not verified yet.
        // The pending token is deliberately NOT cleared — the remedy
        // for the first is to come back as the invited address.
        setState(() => _wrongAddress = true);
      } else {
        setState(() => _error = exc.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(authSessionProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('Invitation')),
      body: MaxWidthContent(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: _body(context, session.valueOrNull),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, AuthSession? signedIn) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_deadReason != null) {
      return _Message(
        icon: Icons.link_off,
        title: 'Invitation unavailable',
        body: _deadReason!,
        action: FilledButton(
          onPressed: () => context.go('/'),
          child: const Text('Continue'),
        ),
      );
    }

    final preview = _preview!;
    final role = preview.isForAdmin ? 'an administrator' : 'a member';

    // Signed out: say what this is, then offer the two ways in. The
    // invited address is shown prominently because registering with a
    // different one is the single most common way an invitation goes
    // wrong, and the server will refuse it.
    if (signedIn == null) {
      return ListView(
        children: [
          _InviteHeader(preview: preview, role: role),
          const SizedBox(height: 24),
          const Text(
            'Create an account with this exact address, or sign in if you '
            'already have one. The invitation can only be accepted by the '
            'address it was sent to.',
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => context.push('/register'),
            child: const Text('Create an account'),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => context.push('/login'),
            child: const Text('I already have an account'),
          ),
          const SizedBox(height: 24),
          Text(
            'We will bring you back to this invitation once your address '
            'is confirmed.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
    }

    if (_wrongAddress) {
      return ListView(
        children: [
          _InviteHeader(preview: preview, role: role),
          const SizedBox(height: 24),
          Card(
            color: Theme.of(context).colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'This invitation is for ${preview.email}, and either you are '
                'signed in as someone else or your address is not confirmed '
                'yet. Sign in as ${preview.email} — with its address '
                'confirmed — and open this invitation again.',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onErrorContainer,
                ),
              ),
            ),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => context.go('/'),
            child: const Text('Back'),
          ),
        ],
      );
    }

    return ListView(
      children: [
        _InviteHeader(preview: preview, role: role),
        const SizedBox(height: 24),
        Text(
          'Files you send on the organisation\u2019s account are billed to '
          'it and appear in its activity record. The organisation still '
          'cannot read them, and neither can we.',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        if (_error != null) ...[
          const SizedBox(height: 16),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _busy ? null : _accept,
          child: _busy
              ? const SizedBox(
                  height: 20,
                  width: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text('Join ${preview.orgName}'),
        ),
        const SizedBox(height: 12),
        TextButton(
          onPressed: _busy ? null : () => context.go('/'),
          child: const Text('Not now'),
        ),
      ],
    );
  }
}

class _InviteHeader extends StatelessWidget {
  const _InviteHeader({required this.preview, required this.role});

  final InvitePreview preview;
  final String role;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'You have been invited to join',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 4),
        SelectableText(
          preview.orgName,
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        const SizedBox(height: 8),
        Text('as $role', style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: 16),
        Row(
          children: [
            const Icon(Icons.alternate_email, size: 18),
            const SizedBox(width: 8),
            Expanded(child: SelectableText(preview.email)),
          ],
        ),
      ],
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.title,
    required this.body,
    required this.action,
  });

  final IconData icon;
  final String title;
  final String body;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 48),
          const SizedBox(height: 16),
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(body, textAlign: TextAlign.center),
          const SizedBox(height: 24),
          action,
        ],
      ),
    );
  }
}
