import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:sodium_libs/sodium_libs.dart';

import '../../api/api_client.dart';
import '../../api/drop_uploads_api.dart';
import '../../crypto/envelope.dart';
import '../../crypto/file_crypto.dart';
import '../../crypto/keys.dart';
import '../../crypto/plaintext_source.dart';
import '../../crypto/sealed_box.dart';
import '../../crypto/suite.dart';
import '../../crypto/suite_keys.dart';

/// Encrypting and uploading a file through someone else's drop link
/// (ADR-0040 phase 4b). The uploader has no account.
///
/// Separated from the screen so the part that matters is testable
/// without a browser. The UI around it is a password box and a file
/// picker; everything that could be *wrong* is here.
///
/// WHAT MAKES THIS DIFFERENT FROM A NORMAL SEND
///
/// 1. The recipient's key comes from the URL fragment, handed in as
///    [DropUploadService.upload]'s `dropKey`. It is NOT fetched from
///    the API, so a compromised server cannot substitute its own and
///    read the upload. The caller is responsible for taking it from
///    the route's `?k=` and nowhere else.
/// 2. The sender keypair is **generated here, per upload, and
///    discarded**. There is no account to sign with.
/// 3. Therefore the signature proves only that whoever encrypted the
///    file also signed it. It is an integrity binding, not an identity.
///    The owner cannot learn who uploaded, ever.
///
/// Reusing [FileCrypto], [Envelope], [SealedBox] and [SuiteKeys] rather
/// than reimplementing the sealing step is deliberate: a second
/// implementation of this is where a silent incompatibility or a real
/// cryptographic mistake would live, and it would sit outside the code
/// anyone can read.
class DropUploadService {
  DropUploadService({
    required DropUploadsApi api,
    required Sodium sodium,
    required FileCrypto fileCrypto,
    required Envelope envelope,
    required KeypairGenerator keys,
    http.Client? httpClient,
  })  : _api = api,
        _sodium = sodium,
        _fileCrypto = fileCrypto,
        _envelope = envelope,
        _keys = keys,
        _http = httpClient ?? http.Client();

  final DropUploadsApi _api;
  final Sodium _sodium;
  final FileCrypto _fileCrypto;
  final Envelope _envelope;
  final KeypairGenerator _keys;
  final http.Client _http;

  Future<DropUploadInfo> info(String dropId) => _api.info(dropId);

  /// Encrypt [source] and upload it through [dropId].
  ///
  /// [dropKey] is the X25519 public key taken from the link fragment.
  /// Throws [ArgumentError] if it is empty rather than sealing to
  /// nothing.
  ///
  /// Since ADR-0041 this is a key derived for this one drop, not the
  /// owner's identity key. Nothing here depends on which it is — the
  /// uploader seals to whatever the fragment carries, and that is the
  /// whole security property — but the name should not claim an
  /// identity the value no longer has.
  /// [knownInfo] lets a multi-file submission share one `GET /info`
  /// across all its files. Without it this method fetches info per
  /// file, which for ten files is ten calls against a bucket of ten —
  /// so the eleventh file failed on a rate limit rather than on
  /// anything about the file, and said so unhelpfully.
  ///
  /// Still fetched when absent: a single-file caller should not have to
  /// know to pass it, and the check has to happen before `/initiate`
  /// spends one of the owner's slots.
  ///
  /// [requestedFields] are the references the link asked for and the
  /// uploader
  /// filled in (ADR-0041 decision 3). They go inside `enc_header`,
  /// sealed under `K_file`, so they are as unreadable to us as the
  /// filename is — and they are attached to **every file in the
  /// submission**, because the uploader fills the form once and the
  /// references describe the submission rather than any one file.
  /// Send one file through a drop.
  ///
  /// Pass [resumeTransferId] to retry a file that already holds a
  /// reservation, and that reservation is reused instead of a new one
  /// being bought. Without it every attempt at the same file spends
  /// another of the owner's upload slots, which is how ten failures
  /// came to retire a ten-file link.
  ///
  /// Once a reservation exists, any failure throws
  /// [DropUploadInterrupted] carrying its transfer id, so a caller can
  /// hand it back here instead of starting again. A failure BEFORE the
  /// reservation — a closed link, an oversized file — throws as it
  /// always did, because there is nothing yet to resume.
  Future<DropUploadResult> upload({
    required String dropId,
    required String password,
    required PlaintextSource source,
    required Uint8List dropKey,
    List<HeaderField> requestedFields = const [],
    DropUploadInfo? knownInfo,
    String? resumeTransferId,
    void Function(DropUploadPhase phase, int done, int total)? onProgress,
  }) async {
    if (dropKey.isEmpty) {
      throw ArgumentError.value(
        dropKey,
        'dropKey',
        'the key from the link fragment is required; without it '
            'there is nobody to seal the file to',
      );
    }

    // Fail before consuming one of the owner's upload slots. /initiate
    // reserves a slot whether or not the upload completes, so a size
    // check afterwards would cost them an allowance for a file that was
    // never going to be accepted.
    final info = knownInfo ?? await _api.info(dropId);
    if (!info.open) {
      throw const DropClosedException();
    }
    final estimated = _fileCrypto.estimateCiphertextLength(source.lengthBytes);
    if (estimated > info.maxBytes) {
      throw DropFileTooLargeException(
        fileBytes: source.lengthBytes,
        maxBytes: info.maxBytes,
      );
    }

    // Can the envelope hold the references at all? Asked HERE, before
    // `/initiate`, because the header is not built until the ciphertext
    // has been streamed and hashed — so without this check an
    // over-budget header throws at the very end, with one of the
    // owner's slots already spent and the file already in storage.
    //
    // And it degrades rather than refuses. The references are a
    // convenience; the document is the job. An uploader who has filled
    // in a long reference for a file with a long name should not be
    // told their document cannot be sent.
    var fields = requestedFields;
    if (fields.isNotEmpty &&
        !_envelope.headerFits(
          filename: source.filename,
          mime: source.mimeType,
          plaintextLength: source.lengthBytes,
          fields: fields,
        )) {
      fields = const [];
    }
    if (!_envelope.headerFits(
      filename: source.filename,
      mime: source.mimeType,
      plaintextLength: source.lengthBytes,
    )) {
      // Nothing left to drop. Only an absurd filename reaches this —
      // thousands of bytes of it — and failing before `/initiate`
      // costs nobody a slot.
      throw ArgumentError.value(
        source.filename,
        'filename',
        'is too long to fit in the encrypted header',
      );
    }

    // One keypair, this upload only. Never stored, never reused.
    final ephemeral = _keys.generate();

    // K_file, and the suite's derived header/body keys.
    //
    // Suite 2, matching `transfer_service.dart`. This path wrote suite 1
    // until 2026-12-27, which was an oversight rather than a decision:
    // suite 2 shipped on 2026-08-04 and the drop uploader was written on
    // 2026-10-16, two and a half months later, reaching for the enum's
    // first value. Suite 1 is not known to be breakable, but "one key,
    // two constructions" is a property you have to argue your way out of
    // (see `suite.dart`), and of all the paths to leave resting on that
    // argument this was the worst one: the sender has no account and the
    // fragment key is handed to strangers.
    //
    // Nothing already uploaded is affected. Every envelope carries its
    // own suite and every recipient path dispatches on it, so suite-1
    // drops keep opening (server ADR-0042 decision 3).
    final fileKey = _fileCrypto.generateFileKey();
    const suite = CryptoSuite.classicalSplitKeys;
    final suiteKeys = SuiteKeys.derive(_sodium, fileKey, suite);

    // Sealed to the key from the FRAGMENT. This single line is why the
    // server cannot read the upload.
    final wrappedKey = SealedBox(_sodium).seal(
      message: fileKey,
      recipientIdentityPublic: dropKey,
    );

    // Reuse the reservation if we were given one, buy a new one if not.
    // This branch is the whole fix: `/initiate` consumes an upload slot
    // and never refunds it, so retrying through it charged the owner a
    // second time for a file they had already paid for.
    //
    // Deriving a fresh file key above is fine for a resumed upload. The
    // PUT overwrites the single key this reservation owns, and the
    // envelope describing it is not written until commit, so the new
    // key and the new ciphertext stay consistent with one another.
    final ticket = resumeTransferId == null
        ? await _api.initiate(
            dropId: dropId,
            password: password,
            byteCount: estimated,
          )
        : await _api.retry(
            dropId: dropId,
            password: password,
            transferId: resumeTransferId,
            byteCount: estimated,
          );

    // Everything from here on happens with a reservation already
    // paid for, so no exit may lose its id: without one the caller
    // cannot retry except by buying another slot, which is the whole
    // defect this exists to close.
    try {
      final handle = _fileCrypto.encryptToStream(
        source: source,
        key: suiteKeys.bodyKey,
        onProgress: (d, t) =>
            onProgress?.call(DropUploadPhase.encrypting, d, t),
      );

      // Single PUT. A drop is for a document, and the server's own cap
      // keeps these well under the multipart threshold — adding a second
      // upload path here would double the surface for no case anyone has
      // asked for.
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in handle.stream) {
        buffer.add(chunk);
      }
      final body = buffer.takeBytes();
      onProgress?.call(DropUploadPhase.uploading, 0, body.length);
      final res = await _http.put(Uri.parse(ticket.uploadUrl), body: body);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw ApiException(
          statusCode: res.statusCode,
          message: 'Upload to storage failed (HTTP ${res.statusCode}).',
        );
      }
      onProgress?.call(DropUploadPhase.uploading, body.length, body.length);

      final summary = await handle.done;
      final encHeader = _envelope.buildEncHeader(
        filename: source.filename,
        mime: source.mimeType,
        plaintextLength: source.lengthBytes,
        blobSha256Hex: summary.blobSha256Hex,
        fileKey: suiteKeys.headerKey,
        fields: fields,
      );
      final signature = _envelope.signBlobSha256(
        blobSha256Hex: summary.blobSha256Hex,
        signingPrivate: ephemeral.signingPrivate,
      );

      final stored = await _api.commit(
        dropId: dropId,
        password: password,
        transferId: ticket.transferId,
        blobSha256Hex: summary.blobSha256Hex,
        encHeaderB64: base64Encode(encHeader),
        signatureB64: base64Encode(signature),
        wrappedKeyB64: base64Encode(wrappedKey),
        senderIdentityPubB64: ephemeral.identityPublicB64,
        senderSigningPubB64: ephemeral.signingPublicB64,
        cryptoSuite: suite.wireValue,
      );
      onProgress?.call(DropUploadPhase.done, stored, stored);
      return DropUploadResult(transferId: ticket.transferId, byteCount: stored);
    } on DropUploadInterrupted {
      rethrow;
    } catch (cause) {
      throw DropUploadInterrupted(transferId: ticket.transferId, cause: cause);
    }
  }
}

/// A failure after the upload slot was reserved.
///
/// Carries the reservation so the caller can pass it back as
/// `resumeTransferId` rather than calling `/initiate` again. Retrying
/// through initiate is what made a flaky connection cost the owner a
/// slot per attempt.
///
/// [cause] is the original failure, unchanged, so existing handling for
/// [ApiException] and the rest still applies once unwrapped.
class DropUploadInterrupted implements Exception {
  const DropUploadInterrupted({required this.transferId, required this.cause});

  /// The reservation to resume. Still pending, still paid for.
  final String transferId;

  /// What actually went wrong.
  final Object cause;

  @override
  String toString() => 'DropUploadInterrupted($transferId): $cause';
}

enum DropUploadPhase { encrypting, uploading, done }

class DropUploadResult {
  const DropUploadResult({required this.transferId, required this.byteCount});
  final String transferId;
  final int byteCount;
}

/// The link is not accepting files. **Carries no reason**, because the
/// server does not supply one: revoked, expired, full, blocked owner and
/// never-existed are one answer by design.
class DropClosedException implements Exception {
  const DropClosedException();
  @override
  String toString() => 'DropClosedException';
}

class DropFileTooLargeException implements Exception {
  const DropFileTooLargeException({
    required this.fileBytes,
    required this.maxBytes,
  });
  final int fileBytes;
  final int maxBytes;
  @override
  String toString() =>
      'DropFileTooLargeException(file=$fileBytes, max=$maxBytes)';
}
