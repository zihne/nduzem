import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';

/// Envelope-level primitives for the M2 send/receive path.
///
/// **`enc_header`** — a small AEAD-encrypted JSON blob describing the
/// plaintext file. Same layout as [FileCrypto]:
///     `nonce (24 bytes) || crypto_secretbox_easy(header_json, nonce, K_file)`
/// Only someone holding K_file can decrypt it. That's the recipient
/// (via `wrapped_key`) — the server sees an opaque blob and stores it
/// as-is.
///
/// The header fields the receiver expects:
///   - header_version    (int, 2 since ADR-0041 decision 3; absent in
///                        headers written before it, which means 1)
///   - filename          (string, best-effort — sanitised for display)
///   - mime              (string or null)
///   - plaintext_length  (int, so the recipient can pre-allocate)
///   - blob_sha256       (redundant with the request, but lets the
///                        recipient re-verify locally without trusting
///                        the download response)
///   - fields            (optional list of `{label, value}`, the
///                        references a drop owner asked the uploader
///                        for — ADR-0041 decision 3)
///   - pad               (a run of '.' with no meaning; see below)
///
/// **WHY THE PLAINTEXT IS PADDED.** Until v2 this header's length was
/// near-constant — a filename and three fixed fields — so the
/// ciphertext length said nothing much. Custom fields change that: the
/// server stores `enc_header` and can measure it, so its length would
/// start correlating with what the uploader typed into a field the
/// owner named. On a product whose claim is metadata minimisation that
/// is the kind of finding an audit quotes, and it would arrive in the
/// same release as the feature. ADR-0003 already pads the *blob* into
/// buckets for this reason; v2 extends the same treatment to the
/// header, rounding the plaintext up to a multiple of
/// [Envelope.headerPadBlockBytes].
///
/// **WHY THE PADDING IS A JSON FIELD AND NOT `sodium.pad`.** ISO/IEC
/// 7816-4 padding would be the obvious choice and would break every
/// reader that exists: an installed app, a web build a user has not
/// reloaded, and `backend/app/static/decrypt.js` all do
/// `JSON.parse(plaintext)` and would choke on the trailing `0x80 0x00
/// ...`. A padded *string field* keeps the plaintext valid JSON, so
/// every one of those readers ignores `pad` as an unknown key and keeps
/// working, and the length property is identical. The whole v2 header
/// is therefore backwards compatible: an old reader sees the filename
/// it always saw.
///
/// **`signature`** — Ed25519 detached signature over the raw bytes of
/// `blob_sha256` (the hex string is decoded to bytes). Verifiable by
/// anyone who knows the sender's `signing_pub`. Used for anti-
/// repudiation + man-in-the-middle detection.
class Envelope {
  const Envelope(this._sodium);
  final Sodium _sodium;

  /// The header format this client writes.
  ///
  /// Written into every header, including ones with no custom fields,
  /// so a reader never has to infer the version from which keys happen
  /// to be present. Absent means 1.
  static const int headerVersion = 2;

  /// Padded plaintext lengths are multiples of this.
  ///
  /// 1 KiB because every realistic header fits in one block: the fixed
  /// fields run to roughly 200 bytes with a short filename and over 400
  /// with a long one, and the custom fields are capped by the UI at
  /// four of 32-character label and 120-character value. A second block
  /// is reached only by a pathological filename or heavily escaped
  /// non-Latin text, and a bucket is what ADR-0003 settles for on the
  /// blob as well.
  static const int headerPadBlockBytes = 1024;

  /// The largest padded plaintext this will build, and therefore the
  /// last rung of the ladder.
  ///
  /// **Not a round number, on purpose.** 4056 + 24 nonce + 16 tag =
  /// exactly the 4096-byte `enc_header` cap that
  /// `/v1/transfers/commit` and `/v1/uploads/{id}/commit` both enforce.
  /// The bucket ladder is 1024, 2048, 3072, 4056: three regular rungs
  /// and then whatever the server will actually accept, because
  /// reserving headroom nobody can use is how a legitimate header ends
  /// up refused.
  ///
  /// It was 3072 in the first implementation, which left 984 bytes of
  /// the server's allowance unusable — and the worst case the UI itself
  /// permits (four fields at the value cap in 4-byte characters, plus a
  /// long non-Latin filename) measures 3372 bytes. So the shipped caps
  /// could produce a header this builder refused to build. See
  /// `envelope_header_v2_test.dart`, which now pins that case.
  static const int headerPadMaxBytes = 4056;

  /// ASCII, so one filler character is exactly one byte and needs no
  /// JSON escaping. That is what makes the length arithmetic exact in
  /// a single pass.
  static const String _padFiller = '.';

  /// Build the `enc_header` blob for a fresh transfer.
  ///
  /// [fields] are the owner-named references the uploader filled in
  /// (ADR-0041 decision 3), empty for every path except a drop upload
  /// through a link that asked for them. They are sealed under
  /// `K_file` like everything else here, so the server holds them and
  /// cannot read them, and they are deliberately **not** searchable
  /// anywhere: nothing can index what it cannot decrypt.
  Uint8List buildEncHeader({
    required String filename,
    required String? mime,
    required int plaintextLength,
    required String blobSha256Hex,
    required Uint8List fileKey,
    List<HeaderField> fields = const [],
  }) {
    final json = _paddedHeaderJson(
      filename: filename,
      mime: mime,
      plaintextLength: plaintextLength,
      blobSha256Hex: blobSha256Hex,
      fields: fields,
    );
    final nonce = _sodium.randombytes.buf(_sodium.crypto.secretBox.nonceBytes);
    final secret = SecureKey.fromList(_sodium, fileKey);
    try {
      final ct = _sodium.crypto.secretBox.easy(
        message: json,
        nonce: nonce,
        key: secret,
      );
      final blob = BytesBuilder(copy: false)
        ..add(nonce)
        ..add(ct);
      return blob.toBytes();
    } finally {
      secret.dispose();
    }
  }

  /// Whether a header for this transfer can be built at all.
  ///
  /// Exact, not an estimate: the only input not known before the file
  /// is encrypted is `blob_sha256`, and that is always 64 hex
  /// characters. So a caller can ask this **before** spending an upload
  /// slot, rather than discovering it after the bytes have moved.
  ///
  /// That ordering is the point. `buildEncHeader` runs after the
  /// ciphertext has been streamed and hashed, so a header that cannot
  /// be built throws at the very end of the upload — one of the
  /// owner's slots already consumed, the file already in storage, and
  /// nothing for the uploader to do about it.
  bool headerFits({
    required String filename,
    required String? mime,
    required int plaintextLength,
    List<HeaderField> fields = const [],
  }) {
    final probe = utf8.encode(
      jsonEncode(
        _headerPayload(
          filename: filename,
          mime: mime,
          plaintextLength: plaintextLength,
          // Any 64-character hex string: only its length matters here,
          // and that length is fixed by SHA-256.
          blobSha256Hex: 'a' * 64,
          fields: fields,
        ),
      ),
    );
    return _padTarget(probe.length) != null;
  }

  /// The bucket this many bytes pads up into, or null if there is none.
  int? _padTarget(int length) {
    final rungs = <int>[
      for (var n = headerPadBlockBytes; n < headerPadMaxBytes;
          n += headerPadBlockBytes)
        n,
      headerPadMaxBytes,
    ];
    for (final rung in rungs) {
      if (length <= rung) return rung;
    }
    return null;
  }

  Map<String, dynamic> _headerPayload({
    required String filename,
    required String? mime,
    required int plaintextLength,
    required String blobSha256Hex,
    required List<HeaderField> fields,
    String pad = '',
  }) =>
      <String, dynamic>{
        'header_version': headerVersion,
        'filename': filename,
        'mime': mime,
        'plaintext_length': plaintextLength,
        'blob_sha256': blobSha256Hex,
        // Omitted rather than sent empty: a header with no fields
        // should look exactly like one from a client that has never
        // heard of them.
        if (fields.isNotEmpty)
          'fields': [
            for (final f in fields) {'label': f.label, 'value': f.value},
          ],
        'pad': pad,
      };

  /// The header JSON, padded to a block boundary.
  ///
  /// One measure-then-fill pass, and it is exact rather than
  /// approximate: `jsonEncode` emits non-ASCII characters raw, so a
  /// CJK filename is longer in bytes than in characters and the
  /// arithmetic has to be done on the encoded bytes — but the filler is
  /// ASCII, so adding n filler characters adds exactly n bytes.
  ///
  /// `pad` is present from the start, empty, so that filling it changes
  /// the length by exactly the filler and not by the key as well.
  Uint8List _paddedHeaderJson({
    required String filename,
    required String? mime,
    required int plaintextLength,
    required String blobSha256Hex,
    required List<HeaderField> fields,
  }) {
    final payload = _headerPayload(
      filename: filename,
      mime: mime,
      plaintextLength: plaintextLength,
      blobSha256Hex: blobSha256Hex,
      fields: fields,
    );

    var encoded = utf8.encode(jsonEncode(payload));
    final target = _padTarget(encoded.length);
    if (target == null) {
      throw ArgumentError(
        'header is ${encoded.length} bytes before padding, over the '
        '$headerPadMaxBytes-byte limit, which is what the server will '
        'accept once the nonce and tag are added. Ask `headerFits` '
        'before spending an upload slot',
      );
    }
    if (encoded.length < target) {
      payload['pad'] = _padFiller * (target - encoded.length);
      encoded = utf8.encode(jsonEncode(payload));
    }
    if (encoded.length != target) {
      // Unreachable: the filler is ASCII and `jsonEncode` does not
      // escape it, so the second encode lands exactly on the target.
      // Loud rather than silent, because a header whose length depends
      // on its contents is precisely the leak the padding exists to
      // close, and it would leak silently.
      throw StateError(
        'header padding did not converge: ${encoded.length} != $target',
      );
    }
    return Uint8List.fromList(encoded);
  }

  /// Decode a downloaded `enc_header` blob. Throws `SodiumException` on
  /// integrity failure; throws [FormatException] on malformed JSON.
  ///
  /// Tolerant about the v2 additions in both directions: a v1 header
  /// has no `header_version`, no `fields` and no `pad`, and must still
  /// open, because transfers created before this change are still
  /// collectable.
  DecryptedHeader openEncHeader({
    required Uint8List encHeader,
    required Uint8List fileKey,
  }) {
    final nonceLen = _sodium.crypto.secretBox.nonceBytes;
    if (encHeader.length < nonceLen) {
      throw ArgumentError('enc_header too short to contain a nonce');
    }
    final nonce = encHeader.sublist(0, nonceLen);
    final ct = encHeader.sublist(nonceLen);
    final secret = SecureKey.fromList(_sodium, fileKey);
    try {
      final json = _sodium.crypto.secretBox.openEasy(
        cipherText: ct,
        nonce: nonce,
        key: secret,
      );
      final map = jsonDecode(utf8.decode(json)) as Map<String, dynamic>;
      return DecryptedHeader(
        // Absent means a header written before ADR-0041 decision 3.
        headerVersion: (map['header_version'] as num?)?.toInt() ?? 1,
        filename: map['filename'] as String? ?? '',
        mime: map['mime'] as String?,
        plaintextLength: (map['plaintext_length'] as num).toInt(),
        blobSha256Hex: map['blob_sha256'] as String? ?? '',
        fields: _fieldsFrom(map['fields']),
      );
    } finally {
      secret.dispose();
    }
  }

  /// Ed25519 detached signature over the raw bytes of `blob_sha256`.
  Uint8List signBlobSha256({
    required String blobSha256Hex,
    required Uint8List signingPrivate,
  }) {
    final message = _hexDecode(blobSha256Hex);
    final secret = SecureKey.fromList(_sodium, signingPrivate);
    try {
      return _sodium.crypto.sign.detached(message: message, secretKey: secret);
    } finally {
      secret.dispose();
    }
  }

  /// Verify a signature against the sender's `signing_pub`. Returns
  /// `true` on success, `false` on any authentication failure.
  bool verifyBlobSha256Signature({
    required String blobSha256Hex,
    required Uint8List signature,
    required Uint8List senderSigningPublic,
  }) {
    final message = _hexDecode(blobSha256Hex);
    try {
      return _sodium.crypto.sign.verifyDetached(
        signature: signature,
        message: message,
        publicKey: senderSigningPublic,
      );
    } on SodiumException {
      return false;
    }
  }

  /// Strict hex → bytes.
  ///
  /// `blob_sha256` arrives from the server and is therefore untrusted,
  /// and `int.parse(radix: 16)` is lenient in ways that matter here — it
  /// accepts signs and surrounding whitespace, so `"+1"`, `" 1"` and
  /// `"1 "` all yield 1 (colliding with `"01"`), and `"-2"` yields -2,
  /// which lands in a `Uint8List` as 254. Distinct strings would then
  /// decode to identical bytes and verify under the same signature.
  ///
  /// Not exploitable as things stand: the ciphertext check compares
  /// against canonical lowercase hex from `package:crypto`, so a
  /// doctored string fails there. But the signature check and the
  /// content check would be applying different notions of equality to
  /// the same attacker-controlled field, and that divergence only has to
  /// survive one refactor to become a real bug. Reject anything that is
  /// not exactly `[0-9a-fA-F]` instead.
  Uint8List _hexDecode(String hex) {
    if (hex.length.isOdd) throw FormatException('odd-length hex: $hex');
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final hi = _hexDigit(hex.codeUnitAt(i * 2), hex);
      final lo = _hexDigit(hex.codeUnitAt(i * 2 + 1), hex);
      out[i] = (hi << 4) | lo;
    }
    return out;
  }

  int _hexDigit(int codeUnit, String whole) {
    if (codeUnit >= 0x30 && codeUnit <= 0x39) return codeUnit - 0x30; // 0-9
    if (codeUnit >= 0x61 && codeUnit <= 0x66) return codeUnit - 0x57; // a-f
    if (codeUnit >= 0x41 && codeUnit <= 0x46) return codeUnit - 0x37; // A-F
    throw FormatException('non-hex character in: $whole');
  }
}

/// One owner-named reference and what the uploader typed into it
/// (ADR-0041 decision 3).
///
/// The label travels to the uploader in the link fragment and comes
/// back here, inside the header, rather than being looked up by the
/// owner's client: the owner may well be reading the arrival on a
/// device that never saw the link, and `/drop_info` is anonymous, so
/// keeping labels server-side would hand us the firm's workflow in
/// plaintext for no gain. Echoing the label back costs a few dozen
/// bytes inside a blob we cannot read.
///
/// **Both halves are text the other party wrote.** The label is the
/// owner's, rendered on the uploader's page; the value is the
/// uploader's, rendered on the owner's. Neither end may render the
/// other's string raw — see `sanitiseFieldText` in
/// `features/drops/drop_fields.dart`.
class HeaderField {
  const HeaderField({required this.label, required this.value});
  final String label;
  final String value;

  @override
  String toString() => 'HeaderField($label)';
}

/// Lenient on purpose.
///
/// The header is authenticated under `K_file`, so this is not attacker
/// input in the usual sense — but it was written by the *other* party,
/// who may be running anything, and a malformed entry must cost one
/// row rather than the whole arrival. Anything that is not a
/// `{label: String, value: String}` pair is skipped.
List<HeaderField> _fieldsFrom(Object? raw) {
  if (raw is! List) return const [];
  final out = <HeaderField>[];
  for (final entry in raw) {
    if (entry is! Map) continue;
    final label = entry['label'];
    final value = entry['value'];
    if (label is! String || value is! String) continue;
    if (label.isEmpty) continue;
    out.add(HeaderField(label: label, value: value));
  }
  return List.unmodifiable(out);
}

class DecryptedHeader {
  const DecryptedHeader({
    required this.filename,
    required this.mime,
    required this.plaintextLength,
    required this.blobSha256Hex,
    this.headerVersion = Envelope.headerVersion,
    this.fields = const [],
  });

  /// 1 for a header written before ADR-0041 decision 3, 2 after.
  ///
  /// Informational: this client reads both, and the difference is
  /// additive. It is here so a reader never has to guess the format
  /// from which keys are present, and so a future third version can be
  /// refused rather than misread.
  final int headerVersion;
  final String filename;
  final String? mime;
  final int plaintextLength;
  final String blobSha256Hex;

  /// The references the uploader filled in, in the order the owner
  /// asked for them. Empty for every transfer that is not a drop
  /// upload through a link that asked for any.
  final List<HeaderField> fields;
}

/// Bind the ciphertext we just verified to the hash the SENDER
/// authenticated, not merely the one the server reported.
///
/// The downloaded bytes are hashed and checked against
/// `dl.blob_sha256`, and the sender's signature is verified over that
/// same value — but both come from the server. `enc_header` carries
/// its own copy of `blob_sha256`, and that one is sealed under K_file,
/// which the server never holds. Asserting the two agree makes the
/// download transitively checked against the authenticated value:
///
///   computed == dl.blob_sha256  (checked during download)
///   dl.blob_sha256 == header.blob_sha256  (checked here)
///   ⇒ computed == header.blob_sha256
///
/// Calibration, so nobody mistakes this for more than it is: a fully
/// compromised server can still mint its own K_file, seal it to the
/// recipient (`crypto_box_seal` needs only their public key) and
/// rebuild header, blob, signature and signing_pub consistently. Only
/// out-of-band fingerprint verification catches that. What this check
/// buys is defence against PARTIAL compromise — storage tampered with
/// independently of the database, or the reverse — and against our own
/// bugs. It closes the gap between what `enc_header`'s `blob_sha256`
/// field was documented to do ("re-verify locally without trusting the
/// download response") and what it actually did, which was nothing:
/// the field was decoded into `DecryptedHeader` and never read.
void assertHeaderBindsBlobHash({
  required String headerBlobSha256Hex,
  required String serverBlobSha256Hex,
}) {
  // Case-insensitive: both sides should be lowercase hex, but a
  // case difference is a formatting quirk, not a tampering signal,
  // and failing on it would be a self-inflicted outage.
  if (headerBlobSha256Hex.toLowerCase() != serverBlobSha256Hex.toLowerCase()) {
    throw StateError(
      'Envelope header names a different ciphertext than the server '
      'reported (header=$headerBlobSha256Hex, '
      'server=$serverBlobSha256Hex) — refusing to decrypt.',
    );
  }
}
