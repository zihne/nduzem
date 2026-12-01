import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../api/drops_api.dart';
import '../../crypto/envelope.dart';
import '../../widgets/max_width_content.dart';
import 'drop_fields.dart';
import '../auth/auth_providers.dart';

/// What has arrived through one upload link (ADR-0040 phase 4c).
///
/// **Deliberately not presented as a folder.** A drop is a capability,
/// not a container: every item here is an independent transfer with its
/// own expiry that burns when collected. A folder would promise that
/// the contents are still there next month, and they are not — so each
/// row states when it goes, and the header says it in words.
///
/// Arrivals also stay in the inbox. Two places to check is how a
/// document gets missed, and for a firm that is the failure that costs
/// something; this view answers a different question — "did anything
/// come in through the link I set up for this client?"
class DropArrivalsScreen extends ConsumerStatefulWidget {
  const DropArrivalsScreen({super.key, required this.dropId});
  final String dropId;

  @override
  ConsumerState<DropArrivalsScreen> createState() =>
      _DropArrivalsScreenState();
}

class _DropArrivalsScreenState extends ConsumerState<DropArrivalsScreen> {
  DropArrivals? _data;
  String? _error;

  /// transfer_id -> the envelope opened on this device. Absent means we
  /// could not open it (keys from another device, say), and the row
  /// falls back to showing its size.
  ///
  /// The whole header rather than just the filename, because since
  /// ADR-0041 decision 3 it also carries the references the uploader
  /// filled in — which is the answer to "which client is this?" and
  /// the reason the feature exists.
  final Map<String, DecryptedHeader> _headers = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final api = await ref.read(dropsApiProvider.future);
      final data = await api.arrivals(widget.dropId);
      if (mounted) setState(() => _data = data);
      await _resolveNames(data);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  /// Open each envelope locally to recover the filename.
  ///
  /// This is on-device work with this account's own keys — the server
  /// cannot do it and is not asked to. It happens after the list is
  /// already on screen so a slow keystore never delays the view.
  Future<void> _resolveNames(DropArrivals data) async {
    // Awaited rather than read for its current value. `.valueOrNull` is
    // null while the session is still resolving, and this runs
    // immediately after the list request returns — so on any cold open
    // that loses the race, every row would fall back to "File" with no
    // error anywhere. The router happens to resolve the session before
    // this route builds, which is why it has not been seen; that is a
    // property of the redirect, not of this screen.
    final session = await ref.read(authSessionProvider.future);
    if (session == null) return;
    final peek = await ref.read(envelopePeekProvider.future);
    for (final a in data.items) {
      final header = await peek.peek(
        userId: session.userId,
        wrappedKeyB64: a.wrappedKeyB64,
        encHeaderB64: a.encHeaderB64,
        cryptoSuite: a.cryptoSuite,
        // Every arrival on this screen came through this drop, so its
        // K_file is sealed to the drop's derived key, not to the
        // account identity key (ADR-0041). Omitting this would show
        // every filename as unopenable.
        dropId: widget.dropId,
      );
      if (header != null && mounted) {
        setState(() => _headers[a.transferId] = header);
      }
    }
  }

  /// Close the link to further files.
  ///
  /// The create dialog promises "you can close it sooner at any time",
  /// and until now the only way to act on that was an unlabelled icon
  /// on the list row — invisible on a touch device, where a tooltip
  /// needs a long press. A promise in the UI has to be reachable from
  /// where the UI makes it.
  Future<void> _revoke() async {
    final data = _data;
    if (data == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Close this upload link?'),
        content: Text(
          'Nobody will be able to send you files through "${data.label}" '
          'after this. Files already sent are not affected, and an upload '
          'already in progress will still arrive.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep it open'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Close it'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final api = await ref.read(dropsApiProvider.future);
      await api.revoke(data.dropId);
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  static String _bytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(0)} KB';
    return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// Plain, and rounded down: "in 6 days" is better than a timestamp
  /// nobody converts, and over-stating the remaining time on a file
  /// someone needs would be the wrong direction to round.
  static String _expiry(DateTime at) {
    final left = at.difference(DateTime.now());
    if (left.isNegative) return 'Gone';
    if (left.inHours < 1) return 'Goes in under an hour';
    if (left.inHours < 24) return 'Goes in ${left.inHours} hours';
    return 'Goes in ${left.inDays} days';
  }

  /// The references the uploader filled in, as rendered lines.
  ///
  /// **Sanitised, because this is a stranger's text on the owner's
  /// screen.** The uploader's page caps and strips what it sends, but
  /// nothing stops someone POSTing a header built by hand, and the
  /// header is authenticated under `K_file` rather than vouched for by
  /// anyone — it proves the sender knew the key, not that they used our
  /// client. So the value is cleaned again here, where it is displayed.
  ///
  /// Labels are shown as the uploader returned them rather than looked
  /// up locally: this device may never have seen the link, and the
  /// label is in the envelope precisely so that it does not have to
  /// have.
  List<Widget> _references(String transferId, TextTheme text) {
    final fields = _headers[transferId]?.fields ?? const <HeaderField>[];
    if (fields.isEmpty) return const [];
    return [
      // Bounded, because the count is not. A link can only ask for
      // `dropFieldsMax` references, but `enc_header` is written by the
      // uploader, and a hand-built one carrying fifty of them would
      // make a single row fill the screen and push every other arrival
      // out of view. Whoever held the password is someone the owner
      // chose, so this is untidiness rather than an attack — but the
      // list has to stay readable either way.
      for (final f in fields.take(dropFieldsMax))
        Text(
          '${sanitiseFieldText(f.label, maxChars: dropFieldLabelMaxChars)}: '
          '${sanitiseFieldText(f.value, maxChars: dropFieldValueMaxChars)}',
          style: text.bodySmall?.copyWith(fontWeight: FontWeight.w600),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(data?.label ?? 'Upload link')),
      body: MaxWidthContent(
        child: RefreshIndicator(
          onRefresh: _load,
          child: _error != null
              ? ListView(
                  children: [
                    const SizedBox(height: 80),
                    Center(child: Text(_error!)),
                  ],
                )
              : data == null
                  ? const Center(child: CircularProgressIndicator())
                  : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        Text(
                          '${data.uploadsUsed} of ${data.maxUploads} files '
                          'used.',
                          style: text.bodyMedium,
                        ),
                        const SizedBox(height: 4),
                        // The sentence that stops this reading as
                        // storage.
                        Text(
                          'Files sent here are not stored. Each one is '
                          'deleted once you open it, or after 7 days, '
                          'whichever comes first.',
                          style: text.bodySmall,
                        ),
                        const SizedBox(height: 8),
                        // Said once, here, rather than as a warning on
                        // every row. "We can't confirm who sent it" is
                        // true and reads as a failure; this is equally
                        // true and actually informative — the sender is
                        // someone the owner chose to give the link to,
                        // not a stranger.
                        Text(
                          'Only people you gave this link and its password '
                          'to can send files here. We cannot tell you which '
                          'of them sent which file.',
                          style: text.bodySmall,
                        ),
                        const SizedBox(height: 16),
                        if (data.state == DropState.open)
                          OutlinedButton.icon(
                            onPressed: _revoke,
                            icon: const Icon(Icons.link_off),
                            label: const Text('Close this link'),
                          )
                        else
                          Row(
                            children: [
                              Icon(
                                Icons.lock_outline,
                                size: 16,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                switch (data.state) {
                                  DropState.revoked => 'Closed by you. '
                                      'Nothing more can be sent here.',
                                  DropState.expired => 'Expired. Nothing '
                                      'more can be sent here.',
                                  DropState.full => 'Full. Nothing more '
                                      'can be sent here.',
                                  _ => 'Closed.',
                                },
                                style: text.bodySmall,
                              ),
                            ],
                          ),
                        const Divider(height: 32),
                        if (data.items.isEmpty)
                          Text(
                            data.uploadsUsed > 0
                                // A reserved-but-abandoned slot: the
                                // allowance is spent and no file came.
                                // Saying "nothing yet" alone would make
                                // the counter above look wrong.
                                ? 'Nothing has arrived. A file was '
                                    'started but never finished, which '
                                    'still uses one of the allowance.'
                                : 'Nothing has arrived yet.',
                            style: text.bodyMedium,
                          )
                        else
                          ...data.items.map(
                            (a) => ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                a.collectable
                                    ? Icons.insert_drive_file_outlined
                                    : Icons.history,
                              ),
                              // The filename, decrypted on this device.
                              // Falls back to "File" only when the
                              // envelope cannot be opened here — keys
                              // from another device, typically — rather
                              // than inventing a name.
                              title: Text(
                                [
                                  _headers[a.transferId]?.filename ?? 'File',
                                  _bytes(a.byteCount),
                                  if (!a.collectable) 'no longer available',
                                ].join(' · '),
                              ),
                              subtitle: Column(
                                crossAxisAlignment:
                                    CrossAxisAlignment.start,
                                children: [
                                  // Above the expiry, not below it: the
                                  // reference is what this row is
                                  // identified BY, and the expiry is a
                                  // fact about it.
                                  ..._references(a.transferId, text),
                                  Text(
                                    a.collectable
                                        ? _expiry(a.expiresAt)
                                        : 'Arrived '
                                            '${a.createdAt.toLocal()}',
                                  ),
                                ],
                              ),
                              trailing: a.collectable
                                  ? const Icon(Icons.chevron_right)
                                  : null,
                              onTap: a.collectable
                                  ? () => context
                                      .push('/receive/${a.transferId}')
                                  : null,
                            ),
                          ),
                      ],
                    ),
        ),
      ),
    );
  }
}
