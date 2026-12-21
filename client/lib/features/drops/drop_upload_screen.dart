import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/api_client.dart';
import '../../api/drop_uploads_api.dart';
import '../../core/external_launcher.dart';
import '../../crypto/drop_attribution.dart';
import '../../crypto/envelope.dart';
import '../../widgets/max_width_content.dart';
import '../../widgets/nduzem_mark.dart';
import '../auth/auth_providers.dart';
import '../transfers/mobile_file_picker.dart';
import '../transfers/picked_file.dart';
import '../transfers/web_file_picker.dart';
import 'drop_fields.dart';
import 'drop_link.dart';
import 'drop_upload_service.dart';

/// The page someone lands on from an upload link (ADR-0040 phase 4b).
///
/// No account, no sign-in. The router exempts `/drop/` from its auth
/// redirect for exactly this reason.
///
/// Web only, deliberately: a drop link is opened from an email on
/// whatever device the recipient happens to have, and that is a browser.
/// There is no mobile route to this screen.
///
/// WHAT THIS PAGE PROMISES, AND WHAT IT MUST NOT. The file is encrypted
/// here, in this browser, to a key taken from the URL fragment — so the
/// server cannot read it. But nothing here identifies the uploader to
/// the recipient, and the page must not imply otherwise: no "verified",
/// no "signed by". See the closing note in the success state.
class DropUploadScreen extends ConsumerStatefulWidget {
  const DropUploadScreen({
    super.key,
    required this.dropId,
    required this.dropKeyParam,
    required this.versionParam,
    this.attrParam,
    this.fieldsParam,
  });

  final String dropId;

  /// The `k` parameter of the client-side route — the per-drop X25519
  /// public key, base64url. It lives inside the URL fragment, which
  /// browsers never transmit, so the server never sees it.
  ///
  /// Per-drop, not the owner's identity key: two links from the same
  /// owner have nothing in common (ADR-0041 decision 1).
  final String? dropKeyParam;

  /// The `v` parameter — which fragment format this link was written
  /// in. Absent means v1, which this build refuses rather than
  /// honouring; see [DropLinkVersion.legacy].
  final String? versionParam;

  /// The `a` parameter — the owner's attribution block, encrypted under
  /// the drop password (ADR-0041 decision 2).
  ///
  /// Null on most links, because attribution is off by default. When
  /// present it is unreadable until the uploader types the password,
  /// which is the point: a link that names the firm in the clear would
  /// hand back the cross-link identifier decision 1 removed.
  final String? attrParam;

  /// The `f` parameter — the reference labels the owner asked to have
  /// filled in (ADR-0041 decision 3).
  ///
  /// Null on most links. Plaintext, unlike [attrParam], because the
  /// uploader has to be able to see the form before they have typed
  /// anything; it is still inside the fragment, so the server never
  /// learns the label set. See `drop_fields.dart`.
  final String? fieldsParam;

  @override
  ConsumerState<DropUploadScreen> createState() => _DropUploadScreenState();
}

class _DropUploadScreenState extends ConsumerState<DropUploadScreen> {
  final _password = TextEditingController();

  /// Chosen files, in the order they will be sent. One file is one
  /// transfer and one upload slot — there is no batch on the server and
  /// a drop is a capability, not a container.
  List<PickedFile> _files = const [];

  /// Per-file outcome, by index. Absent means not attempted yet.
  final Map<int, String?> _results = {};

  /// Upload slots already paid for, by file index.
  ///
  /// A slot is consumed at `/initiate` and never refunded, so pressing
  /// Send again after a failure used to buy a second one for the same
  /// file: ten attempts retired a ten-file link. Holding the id here
  /// lets the next attempt resume the reservation instead.
  ///
  /// Keyed by index, which is stable for as long as the selection is —
  /// and `_pick` clears this, because after a new selection an index
  /// means a different file.
  final Map<int, String> _reservations = {};

  int _current = 0;
  bool _busy = false;
  String? _error;
  bool _done = false;
  DropUploadPhase _phase = DropUploadPhase.encrypting;
  int _progressDone = 0;
  int _progressTotal = 0;

  bool? _open;
  int _maxBytes = 0;

  /// The owner's attribution, once a typed password has opened it.
  ///
  /// Null covers both "this link has no attribution" and "the password
  /// typed so far does not open it", and the page renders the same
  /// nothing for both. Separating them would turn the page into an
  /// oracle that tells a link-holder when a guess was right.
  DropAttributionClaim? _claim;

  /// The password [_claim] was computed from, so a rebuild does not
  /// redo the derivation for an unchanged field.
  String? _claimPassword;

  bool _resolvingClaim = false;

  /// The labels this link asks for, decoded once.
  ///
  /// Empty for a link that asks for nothing, which is the default, and
  /// also for a link whose `f` is malformed — `decodeDropFieldLabels`
  /// answers both the same way, because a mangled parameter must cost
  /// the form and not the upload.
  List<String> _labels = const [];

  /// One controller per label, in the same order. Built once in
  /// [initState] so that typing into the form does not rebuild it.
  List<TextEditingController> _fieldControllers = const [];

  @override
  void initState() {
    super.initState();
    _labels = decodeDropFieldLabels(widget.fieldsParam);
    _fieldControllers = [
      for (var i = 0; i < _labels.length; i++) TextEditingController(),
    ];
    // The Send button's enabled state is derived from `_password.text`,
    // and a TextEditingController rebuilds nothing on its own. Without
    // this, typing the password AFTER choosing the file left Send
    // disabled — choosing a file happens to call setState, so the other
    // order worked, which is what made it look intermittent.
    _password.addListener(_onPasswordChanged);
    // Only ask the server about a link this page might actually use.
    // A refused link — wrong fragment version, or no key at all — is
    // decided entirely from the URL, and `GET /v1/uploads/{id}` is
    // IP-rate-limited for anonymous callers. Asking anyway would spend
    // that budget on an answer that changes nothing, and would hand
    // the server a drop id it had no other way to learn, for a link
    // whose upload is never going to happen.
    if (_version == DropLinkVersion.supported && _dropKey != null) {
      _loadInfo();
    }
  }

  void _onPasswordChanged() {
    if (!mounted) return;
    setState(() {});
    _scheduleClaim();
  }

  /// Try the attribution block as the uploader types.
  ///
  /// Attempted on every change rather than debounced: the derivation is
  /// a single keyed BLAKE2b, microseconds, because the block's
  /// resistance to offline attack comes from the password's ~119 bits
  /// and not from a slow KDF (see `drop_attribution.dart`). The cache
  /// on [_claimPassword] is there to avoid redundant work on rebuilds,
  /// not to make the cost bearable.
  void _scheduleClaim() {
    if (widget.attrParam == null || widget.attrParam!.isEmpty) return;
    final typed = _password.text.trim();
    if (typed.isEmpty) {
      if (_claim != null || _claimPassword != null) {
        setState(() {
          _claim = null;
          _claimPassword = null;
        });
      }
      return;
    }
    if (typed == _claimPassword) return;
    _resolveClaim(typed);
  }

  Future<void> _resolveClaim(String typed) async {
    // Single-flight, but NOT fire-and-forget. Dropping an overlapping
    // attempt outright would lose the last keystroke of a fast typist
    // and leave the name permanently absent for a password that is
    // actually correct — the one failure mode that looks exactly like a
    // wrong password. Whoever is already running re-checks the field on
    // the way out instead.
    if (_resolvingClaim) return;
    final key = _dropKey;
    if (key == null) return;
    _resolvingClaim = true;
    try {
      final sodium = await ref.read(sodiumProvider.future);
      final claim = DropAttribution(sodium).open(
        encAttr: widget.attrParam,
        dropPublicKey: key,
        dropId: widget.dropId,
        password: typed,
      );
      if (!mounted) return;
      setState(() {
        _claim = claim;
        _claimPassword = typed;
      });
    } on Object {
      // Any failure in the attribution path must not take the upload
      // down with it: the page's actual job is to encrypt a file to
      // `k`, which needs none of this. Fall back to not naming the
      // owner, which is what a link without a block shows anyway.
      if (!mounted) return;
      setState(() {
        _claim = null;
        _claimPassword = typed;
      });
    } finally {
      _resolvingClaim = false;
      // The field may have moved on while this was in flight. Safe from
      // recursion because `_scheduleClaim` returns early once
      // `_claimPassword` matches the field, and every pass through here
      // sets it to the value it just resolved.
      if (mounted && _password.text.trim() != _claimPassword) {
        _scheduleClaim();
      }
    }
  }

  @override
  void dispose() {
    _password.removeListener(_onPasswordChanged);
    _password.dispose();
    for (final c in _fieldControllers) {
      c.dispose();
    }
    super.dispose();
  }

  /// What the uploader typed into the reference fields, ready for the
  /// envelope.
  ///
  /// Blanks are dropped rather than sent empty: nothing here is
  /// mandatory (see `drop_fields.dart`), and an empty value in the
  /// header would make the owner's screen show a label with nothing
  /// against it, which reads as a failure rather than as a blank.
  ///
  /// Sanitised on the way out as well as on the way in. The owner's
  /// screen sanitises what it renders too — this is the belt, that is
  /// the braces, and the cost of either being missing is text from a
  /// stranger laid out on somebody's screen.
  List<HeaderField> _collectFields() {
    final out = <HeaderField>[];
    for (var i = 0; i < _labels.length; i++) {
      final value = sanitiseFieldText(
        _fieldControllers[i].text,
        maxChars: dropFieldValueMaxChars,
      );
      if (value.isEmpty) continue;
      out.add(HeaderField(label: _labels[i], value: value));
    }
    return out;
  }

  /// The per-drop X25519 public key, lifted out of `?k=`.
  ///
  /// Parsing lives in `drop_link.dart` beside the builder that produced
  /// the link, so the two cannot drift, and so it can be tested without
  /// a widget.
  Uint8List? get _dropKey => decodeDropKeyParam(widget.dropKeyParam);

  /// Which fragment format this link claims to be.
  DropLinkVersion get _version => classifyDropLinkVersion(widget.versionParam);

  /// Whether this link carries an attribution block at all.
  ///
  /// Keyed on the parameter's presence and nothing else, which is why
  /// it is safe to tell the uploader about: whoever holds the link can
  /// already see `&a=` in it. What the block *says* still takes the
  /// password. See [_AttributionPendingNote].
  bool get _hasAttribution =>
      widget.attrParam != null && widget.attrParam!.isNotEmpty;

  Future<void> _loadInfo() async {
    try {
      final svc = await ref.read(dropUploadServiceProvider.future);
      final info = await svc.info(widget.dropId);
      if (!mounted) return;
      setState(() {
        _open = info.open;
        _maxBytes = info.maxBytes;
      });
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not reach the service.');
    }
  }

  Future<void> _pick() async {
    // Both platforms, which was not always true. This returned early on
    // anything but web, leaving an enabled button that did nothing on
    // iOS and Android — see `mobile_file_picker.dart` for what that
    // cost at App Review.
    final List<PickedFile> picked;
    try {
      picked = kIsWeb ? await pickFilesWeb() : await pickFilesMobile();
    } on PickFileError catch (exc) {
      if (mounted) setState(() => _error = exc.message);
      return;
    }
    if (picked.isEmpty || !mounted) return;
    setState(() {
      _files = picked;
      _results.clear();
      // Indexes now mean different files, so a reservation held against
      // one would resume the wrong upload.
      _reservations.clear();
      _error = null;
      // Reset, or a smaller second selection inherits an index into the
      // first. Two files then one file left `_current` at 1 against a
      // list of length 1.
      _current = 0;
    });
  }

  /// Both halves present. Named rather than inlined so the button and
  /// the hint beneath it cannot drift apart.
  /// Most files one submission may carry.
  ///
  /// Not a product rule but a consequence of one: each file is an
  /// `/initiate` and a `/commit`, both per-IP rate limited, so a large
  /// selection used to fail part-way through on a 429 that said nothing
  /// useful. Ten fits comfortably inside the window with room for
  /// retries, and a stated limit beats a discovered one.
  ///
  /// The drop's own `max_uploads` is the real bound and applies across
  /// every submission; this only bounds one pass.
  static const _maxPerSubmission = 10;

  bool get _tooMany => _files.length > _maxPerSubmission;

  bool get _canSend =>
      _files.isNotEmpty && !_tooMany && _password.text.trim().isNotEmpty;

  int get _sentCount => _results.values.where((e) => e == null).length;
  int get _failedCount => _results.values.where((e) => e != null).length;

  Future<void> _send() async {
    final key = _dropKey;
    if (_files.isEmpty || key == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _results.clear();
      // Before the awaits below, not inside the loop. `_busy` turns the
      // progress line on immediately, and the service lookup and the
      // info call both suspend before the loop makes its first
      // assignment — so a frame renders against whatever `_current`
      // was left at.
      _current = 0;
    });

    // Checked once, up front. Each file still fails individually if the
    // link fills part-way through — the server is authoritative — but
    // this stops ten files costing ten info calls against a bucket of
    // ten.
    // Collected once, before the run, and attached to every file. The
    // form describes the submission, not a file, and re-reading the
    // controllers per file would also pick up an edit made while an
    // upload was in flight.
    final fields = _collectFields();

    DropUploadInfo? batchInfo;
    try {
      final svc = await ref.read(dropUploadServiceProvider.future);
      batchInfo = await svc.info(widget.dropId);
      if (!batchInfo.open) {
        if (mounted) {
          setState(() {
            _busy = false;
            _open = false;
          });
        }
        return;
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Could not reach the service. Check your connection '
              'and try again.';
        });
      }
      return;
    }

    // Sequential, not parallel. Three reasons, in order of how much they
    // matter: the service buffers a whole ciphertext in memory before
    // PUTting it, so N at once is N files of RAM; the per-IP rate limit
    // is a fixed window and a burst of parallel initiates is the
    // easiest way to hit it; and a serial run gives the uploader a
    // truthful "3 of 4" rather than four spinners.
    for (var i = 0; i < _files.length; i++) {
      if (!mounted) return;
      setState(() {
        _current = i;
        _progressDone = 0;
        _progressTotal = _files[i].length;
      });
      try {
        final svc = await ref.read(dropUploadServiceProvider.future);
        await svc.upload(
          dropId: widget.dropId,
          password: _password.text.trim(),
          source: _files[i].source,
          dropKey: key,
          requestedFields: fields,
          // One info call for the whole submission. Fetched fresh at
          // the start of the run below, so it still reflects a link
          // that was open when the user pressed Send.
          knownInfo: batchInfo,
          // Resume a slot this file already paid for, if it has one.
          resumeTransferId: _reservations[i],
          onProgress: (phase, done, total) {
            if (!mounted) return;
            setState(() {
              _phase = phase;
              _progressDone = done;
              _progressTotal = total == 0 ? 1 : total;
            });
          },
        );
        if (mounted) {
          setState(() {
            _results[i] = null;
            // Delivered, so the reservation is spent for good. Leaving
            // it would let a later Send try to resume a committed
            // transfer, which the server refuses outright.
            _reservations.remove(i);
          });
        }
      } catch (raw) {
        // One catch rather than a chain, because the reservation has to
        // be recorded before the failure is classified — and the
        // classification is of the CAUSE, which may now arrive wrapped.
        var cause = raw;
        if (raw is DropUploadInterrupted) {
          // Keep the slot. This is what makes the next attempt free.
          _reservations[i] = raw.transferId;
          cause = raw.cause;
        }

        var stop = false;
        String message;
        if (cause is DropFileTooLargeException) {
          message = 'Too big — the limit is '
              '${(cause.maxBytes / (1024 * 1024)).toStringAsFixed(0)} MB';
        } else if (cause is DropClosedException) {
          // The link filled up or was closed part-way through. Stop:
          // every further attempt would fail the same way.
          message = 'The link stopped accepting files';
          stop = true;
        } else if (cause is ApiException && cause.statusCode == 507) {
          // The recipient being out of storage, detected at /initiate
          // before the bytes move. The one failure here the uploader
          // cannot fix by trying again, so it must not read as
          // transient.
          //
          // The cumulative case handles itself: uploads run in sequence
          // and each commit charges before the next initiate, so three
          // 1 GB files against 2 GB of headroom land two and refuse the
          // third BEFORE uploading it.
          message = 'The recipient is out of storage';
          stop = true;
        } else if (cause is ApiException && cause.statusCode == 429) {
          // Our own retry bucket. Says wait, not that the link is
          // unusable — and the slot is still held, so waiting costs
          // nothing.
          message = 'Too many attempts just now — wait a moment and '
              'send again';
        } else {
          message = 'Did not send';
        }

        if (mounted) {
          setState(() {
            _results[i] = message;
            if (cause is DropClosedException) _open = false;
          });
        }
        if (stop) break;
      }
    }

    if (!mounted) return;
    setState(() {
      _busy = false;
      // "Done" means at least one file is now the recipient's. Anything
      // that failed is listed alongside, because a partial success
      // reported as success is how someone believes they sent a document
      // they did not send.
      _done = _sentCount > 0 && _failedCount == 0;
      if (_sentCount == 0) {
        _error = 'Nothing was sent. Check the password you were given. If '
            'it is correct, the link may have expired or already been '
            'used.';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      // The brand identifies the page, not the task.
      //
      // Whoever opens this link was asked for a file by someone they
      // know, and has usually never heard of us. "Send a file" as the
      // only chrome tells them nothing about whose page they are
      // typing a password into — which is both a trust problem and a
      // wasted introduction, since this page and the receive page are
      // the only places a stranger meets the product. The task moves
      // into the body, where there is room to say it properly.
      appBar: AppBar(title: const NduzemWordmark()),
      body: MaxWidthContent(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _body(text)),
              // Outside `_body` so it also shows on the error and
              // success states. The success state is the better of the
              // two moments to introduce ourselves: they have just
              // watched it work.
              const _WhatIsThis(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(TextTheme text) {
    // Version before key: a v1 link has a perfectly well-formed `k`,
    // so the key check below would pass and the upload would succeed
    // and be permanently unopenable. Telling someone their document
    // was delivered when it was not is the worst outcome available
    // here, so this check comes first and refuses.
    switch (_version) {
      case DropLinkVersion.legacy:
        return _Message(
          title: 'This link is out of date',
          body: 'It was created by an older version of Nduzem and can no '
              'longer be used. Ask the person who sent it for a new '
              'link — anything uploaded through this one could not be '
              'opened by them.',
        );
      case DropLinkVersion.unsupported:
        return _Message(
          title: 'This link needs a newer version of this page',
          body: 'Reload the page to pick up the latest version. If you '
              'still see this, ask the person who sent the link to '
              'check it.',
        );
      case DropLinkVersion.supported:
        break;
    }
    if (_dropKey == null) {
      return _Message(
        title: 'This link is incomplete',
        body: 'Part of the link is missing, which can happen when a link is '
            'forwarded or copied by hand. Ask for it again, and open it '
            'directly rather than retyping it.',
      );
    }
    if (_open == false) {
      // No reason, because the server does not give one — and should
      // not: revoked, expired, used up and never-existed are one answer
      // so that a link cannot be used to probe.
      return _Message(
        title: 'This link is no longer accepting files',
        body: 'Ask the person who sent it for a new one.',
      );
    }
    if (_open == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_done) {
      final many = _sentCount > 1;
      return _Message(
        title: many ? '$_sentCount files sent' : 'Sent',
        body: '${many ? 'Your files were' : 'Your file was'} encrypted in '
            'this browser before being uploaded, so '
            '${many ? 'they' : 'it'} can only be opened by the person who '
            'gave you this link. We cannot read '
            '${many ? 'them' : 'it'}.\n\n'
            'You can close this page.',
      );
    }

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Send a file', style: text.headlineSmall),
          const SizedBox(height: 8),
          Text(
            'Your file is encrypted in this browser before it is uploaded. '
            'Only the person who gave you this link can open it.',
            style: text.bodyMedium,
          ),
          const SizedBox(height: 24),
          TextField(
            controller: _password,
            autofillHints: const <String>[],
            decoration: const InputDecoration(
              labelText: 'Password',
              helperText: 'Sent to you separately from the link.',
            ),
          ),
          // Either the name, or a line saying a name is waiting. The
          // two are mutually exclusive and swap at exactly the moment
          // the password opens the block, so the pair leaks nothing the
          // name's own appearance did not already leak.
          if (_claim != null) ...[
            const SizedBox(height: 16),
            _AttributionNote(label: _claim!.label),
          ] else if (_hasAttribution) ...[
            const SizedBox(height: 16),
            const _AttributionPendingNote(),
          ],
          if (_labels.isNotEmpty) ...[
            const SizedBox(height: 24),
            _ReferenceFields(
              labels: _labels,
              controllers: _fieldControllers,
              enabled: !_busy,
            ),
          ],
          const SizedBox(height: 20),
          OutlinedButton.icon(
            onPressed: _busy ? null : _pick,
            icon: const Icon(Icons.attach_file),
            label: Text(
              _files.isEmpty ? 'Choose files' : 'Choose different files',
            ),
          ),
          if (_files.isNotEmpty) ...[
            const SizedBox(height: 12),
            // One row per file, with its outcome once sent. A partial
            // success has to be legible: "3 sent, 1 failed" told as a
            // single status line is how someone believes they sent a
            // document they did not send.
            ...List.generate(_files.length, (i) {
              final outcome = _results[i];
              final attempted = _results.containsKey(i);
              final failed = attempted && outcome != null;
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    Icon(
                      !attempted
                          // Deliberately not a spinner or a clock: this
                          // row is not waiting on anything, it is just
                          // chosen.
                          ? Icons.insert_drive_file_outlined
                          : (failed ? Icons.error_outline : Icons.check),
                      size: 16,
                      color: failed
                          ? Theme.of(context).colorScheme.error
                          : Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${_files[i].name} · '
                        '${(_files[i].length / (1024 * 1024)).toStringAsFixed(1)} MB'
                        '${failed ? ' · $outcome' : ''}',
                        style: text.bodySmall,
                      ),
                    ),
                  ],
                ),
              );
            }),
            const SizedBox(height: 8),
            // Each file spends one of the link's allowance, so the cost
            // of pressing Send is stated before it is pressed.
            // Present tense here claimed the upload had started: the
            // list appears the moment files are chosen, and "Sending 3
            // files" next to it reads as a progress report. Nothing is
            // encrypted or sent until Send is pressed, and the copy has
            // to say which state it is describing — misreporting state
            // is worse than saying nothing.
            Text(
              _tooMany
                  ? 'Choose up to $_maxPerSubmission files at a time — you '
                      'chose ${_files.length}. Send them in two goes.'
                  : _files.length == 1
                      ? 'Ready to send. Nothing leaves this browser until '
                          'you press Send.'
                      : '${_files.length} files ready. They will be sent '
                          'one after another when you press Send.',
              style: text.bodySmall?.copyWith(
                color: _tooMany ? Theme.of(context).colorScheme.error : null,
              ),
            ),
          ],
          if (_maxBytes > 0) ...[
            const SizedBox(height: 8),
            Text(
              'Up to ${(_maxBytes / (1024 * 1024)).toStringAsFixed(0)} MB.',
              style: text.bodySmall,
            ),
          ],
          const SizedBox(height: 24),
          if (_busy) ...[
            LinearProgressIndicator(
              value: _progressTotal == 0
                  ? null
                  : (_progressDone / _progressTotal).clamp(0.0, 1.0),
            ),
            const SizedBox(height: 8),
            Text(
              dropProgressLabel(
                phase: _phase,
                current: _current,
                names: [for (final f in _files) f.name],
              ),
              style: text.bodySmall,
            ),
          ] else ...[
            FilledButton(
              onPressed: _canSend ? _send : null,
              child: const Text('Send'),
            ),
            // A dead button with no explanation reads as a broken page.
            // Say which of the two things is still missing.
            if (!_canSend) ...[
              const SizedBox(height: 8),
              Text(
                _files.isEmpty
                    ? 'Choose one or more files to send.'
                    : _tooMany
                        ? 'Too many files chosen.'
                        : 'Enter the password you were sent.',
                style: text.bodySmall,
              ),
            ],
          ],
          // Partial outcome: some landed, some did not. `_done` stays
          // false so the form remains usable for a retry, and this says
          // plainly where things stand — the per-file icons alone leave
          // the reader to count.
          if (!_busy && _failedCount > 0) ...[
            const SizedBox(height: 16),
            Text(
              _sentCount == 0
                  ? 'Nothing was sent.'
                  : '$_sentCount sent, $_failedCount did not. The ones that '
                      'arrived are already with the recipient — choose just '
                      'the failed files and try those again.',
              style: text.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 16),
            Text(
              _error!,
              style: text.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// The one acquisition line on this page.
///
/// A logo alone does not tell a stranger what this is, and this page
/// plus the receive page are the only surfaces where someone who is not
/// a user ever sees the product. Kept to a single sentence and a link:
/// the person is in the middle of doing a favour for somebody, and a
/// pitch competing with the Send button would be both rude and
/// counterproductive.
///
/// Opens in a new tab, so a half-finished upload is not navigated away
/// from.
class _WhatIsThis extends ConsumerWidget {
  const _WhatIsThis();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        children: [
          Divider(color: scheme.outlineVariant),
          const SizedBox(height: 8),
          Text(
            'Nduzem sends files end-to-end encrypted. We cannot read them.',
            textAlign: TextAlign.center,
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          TextButton(
            onPressed: () async {
              // shareUrlBase, NOT appUrlBase: this goes to the
              // marketing site on the bare host, not to the web app.
              // The three origins again.
              final uri = ref.read(appConfigProvider).shareUrlBase;
              final result = await launchExternalUri(uri);
              if (result == ExternalLaunchResult.noHandler && context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Open this in a browser: $uri')),
                );
              }
            },
            child: const Text('What is Nduzem?'),
          ),
        ],
      ),
    );
  }
}

/// A name is waiting behind the password (ADR-0041 decision 2).
///
/// **WHY SAY ANYTHING AT ALL.** The reference labels on this page come
/// out of the fragment in the clear and render immediately; the name
/// does not, because it is sealed under the drop password. So a page
/// built from a link that carries both looks fully drawn with the name
/// simply missing, and the uploader has no way to tell a feature that
/// is waiting on them from one that is broken. This line is the
/// difference, and it also gives the password a second, visible reason
/// to be typed.
///
/// **WHY IT IS NOT AN ORACLE.** It is keyed on the *presence* of the
/// `a` parameter and on nothing else — not on a derivation, not on a
/// typed password, not on whether a typed password worked. Anyone
/// holding the link can already see `&a=` in it, so this tells them
/// nothing they could not read off their own URL bar. It is replaced
/// by [_AttributionNote] at the moment the block opens, which is the
/// same signal the name's own appearance carries; a wrong password
/// leaves this line exactly as it was, indistinguishable from no
/// password typed at all.
///
/// The icon is a lock and not a shield or a tick. A lock is a statement
/// about this one string's state — encrypted, not yet opened — and not
/// a claim that we checked anything, which is the distinction
/// [_AttributionNote] exists to protect.
class _AttributionPendingNote extends StatelessWidget {
  const _AttributionPendingNote();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.lock_outline, size: 16, color: scheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'The person who created this link chose to show you their '
            'name, encrypted. Enter the password you were given and it '
            'appears here.',
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

/// Who made this link, when the link says so and the password opens it
/// (ADR-0041 decision 2).
///
/// **THE WORDING HERE IS THE FEATURE.** What the block proves is that
/// whoever created the drop also controls the channel that delivered
/// the password. It is not an identity check: the signing key came from
/// inside the block itself, with no independent root to check it
/// against. So this says "created by the party who gave you the
/// password" and never "verified".
///
/// That is not pedantry. An uploader who reads "verified" will hand
/// over a passport on the strength of it, and the page would have
/// earned none of that trust — the name is only as good as the password
/// channel, which the uploader is in a far better position to judge
/// than we are. Hence no tick, no shield, and no green: a neutral
/// surface and a plain sentence.
class _AttributionNote extends StatelessWidget {
  const _AttributionNote({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Not a tick and not a shield. Both read as "we checked this",
          // and we did not.
          Icon(Icons.info_outline, size: 20, color: scheme.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    style: text.bodyMedium,
                    children: [
                      const TextSpan(text: 'This link was created by '),
                      TextSpan(
                        text: label,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const TextSpan(text: '.'),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'That name was unlocked by the password you were given, '
                  'so it tells you the link came from whoever sent you '
                  'that password. It is not a check of who they are.',
                  style: text.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The progress line under the bar, built so that it cannot throw.
///
/// `_current` is state that outlives a single selection. It is reset in
/// both places that start a run now, but this exists because the cost
/// of being wrong is out of all proportion to the mistake: an index
/// error here is thrown during build, so one stale integer replaces the
/// whole page with a red screen. The page in question is shown to
/// someone who followed a link from an email, has never heard of us,
/// and is holding a document somebody is waiting for. They cannot tell
/// a crashed widget from a service that does not work, and the file
/// does not go.
///
/// So an index with no file behind it degrades to the phase on its own
/// rather than reporting a name it cannot look up.
///
/// Takes names rather than files so it can be tested directly: the
/// crash it exists to prevent was only reachable through a web-only
/// file picker, which a widget test cannot drive.
String dropProgressLabel({
  required DropUploadPhase phase,
  required int current,
  required List<String> names,
}) {
  final verb = switch (phase) {
    DropUploadPhase.encrypting => 'Encrypting',
    DropUploadPhase.uploading => 'Uploading',
    DropUploadPhase.done => 'Finishing',
  };
  if (current < 0 || current >= names.length) return verb;
  final counter = names.length > 1 ? '${current + 1} of ${names.length} ' : '';
  return '$verb $counter— ${names[current]}';
}

/// The references the owner asked for (ADR-0041 decision 3).
///
/// **THE CAPTION IS NOT DECORATION.** Every label on this card is text
/// an owner wrote, rendered on a page carrying our name, to someone who
/// arrived from an email and has usually never heard of us. Anyone can
/// register, create a drop and label a field "Confirm your email
/// password", and without the caption this page would be the most
/// convincing phishing form they could ask for. So the card says who
/// asked, and says plainly that a password is never one of the answers.
/// The labels themselves are capped and stripped of anything that
/// could restyle or reorder the line (`sanitiseFieldText`).
///
/// Nothing here is required, and the Send button does not wait for it.
/// A client who does not know their own matter number must still be
/// able to send the document — the alternative is that they go back to
/// attaching it to an email, which is the thing this product exists to
/// replace.
class _ReferenceFields extends StatelessWidget {
  const _ReferenceFields({
    required this.labels,
    required this.controllers,
    required this.enabled,
  });

  final List<String> labels;
  final List<TextEditingController> controllers;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('What is this for?', style: text.titleSmall),
        const SizedBox(height: 4),
        Text(
          'The person who asked you for this file would like these '
          'details, so they can tell which file is which. You can leave '
          'any of them blank. None of them is a password, and this page '
          'will never ask you for one of yours.',
          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        for (var i = 0; i < labels.length; i++)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: TextField(
              controller: controllers[i],
              enabled: enabled,
              maxLength: dropFieldValueMaxChars,
              // The counter under every field turns four short inputs
              // into a wall of "0/120". The cap still applies.
              buildCounter: (
                _, {
                required int currentLength,
                required bool isFocused,
                required int? maxLength,
              }) =>
                  null,
              decoration: InputDecoration(labelText: labels[i]),
            ),
          ),
      ],
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.title, required this.body});
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: text.titleMedium),
        const SizedBox(height: 12),
        Text(body, style: text.bodyMedium),
      ],
    );
  }
}
