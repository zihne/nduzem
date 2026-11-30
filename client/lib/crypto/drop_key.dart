import 'dart:convert';
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';

/// Per-drop X25519 keypair, derived from the owner's identity private
/// key and the drop id (ADR-0041 decision 1).
///
/// WHAT THIS FIXES. Under the v1 fragment format the `k` parameter of
/// every drop link was the owner's long-term `identity_pub`, so it was
/// byte-identical in every link they ever created. Two uploaders who
/// hold two of the same owner's links can compare the parameter and
/// learn they share a counterparty. That needs no leak and no
/// compromise, only that they compare notes — and in legal work those
/// two uploaders are routinely adverse: opposing parties to a
/// transaction, multiple claimants in a group action, witnesses in one
/// matter. That a solicitor is collecting documents from someone else
/// is itself information, and the v1 format handed it over.
///
/// The inverse case is a newsroom publishing a drop link for sources: a
/// seized device whose history holds a v1 link reveals *which* newsroom
/// the source was talking to. A derived key reduces that to "they used
/// Nduzem".
///
/// WHY `identity_priv` IS THE DERIVATION SOURCE. An earlier draft of
/// ADR-0041 proposed a dedicated long-lived `drop_derivation_key`, so
/// that identity-key rotation would leave drops untouched. That was
/// wrong, and the reason is worth keeping next to the code because the
/// objection ("rotation will break outstanding links") is the obvious
/// one and will come back.
///
/// Rotation is *already* destructive to exactly this. `rotate_key_screen.dart`
/// tells the user "anything already sealed to the old key stays sealed
/// to the old key forever" and gates the action on the old key being
/// genuinely gone; `rotate_identity_key` on the server already deletes
/// the stored key backup and already counts the transfers rotation
/// makes unreadable. Drop arrivals are sealed to whatever key sat in
/// the fragment, which under v1 *is* the identity key — so rotation
/// destroys them today. Deriving from `identity_priv` adds no new loss
/// beyond outstanding links going dead, which is the same class of loss
/// that screen already lists.
///
/// A separate secret, by contrast, would have to enter the §3.6
/// recovery envelope, whose format is
/// `"OSRK" | version(1) | nonce(24) | secretbox(identity_priv, signing_priv)`.
/// That container holds the two private keys directly — there is no
/// root seed to derive from — so a third field means an `OSRK` v2, and
/// every recovery key already issued wraps a v1 container that cannot
/// be re-wrapped, because re-wrapping needs the recovery key and the
/// recovery key is shown to the user once and never retained. Those
/// users would restore, watch every step succeed, and find their drop
/// intake dead. Deriving from `identity_priv` has none of that: a
/// restore returns `identity_priv`, which re-derives every key here bit
/// for bit, so **every outstanding drop link survives a restore**.
///
/// WHY NOT `crypto_kdf`. ADR-0040's sketch and ADR-0041's pseudocode
/// both write `crypto_kdf(key, drop_id)`, which is not implementable:
/// `crypto_kdf_derive_from_key` identifies a subkey by a 64-bit
/// integer, and a drop id is a 128-bit UUID. Keyed BLAKE2b takes an
/// arbitrary-length message, so it is the primitive that fits, and it
/// is already the house idiom — §3.6 derives the recovery wrapping key
/// the same way, `crypto_generichash` keyed over a domain-separation
/// string.
class DropKeys {
  const DropKeys(this._sodium);

  final Sodium _sodium;

  /// Domain separator. Not a secret. It exists so a key derived here can
  /// never collide with one derived from the same `identity_priv` for
  /// some other purpose added later, and it is versioned so a future
  /// change of derivation is a new namespace rather than a silent
  /// reinterpretation of the same inputs.
  ///
  /// Frozen once a single v2 link exists: changing it makes every
  /// outstanding link underivable, exactly as §3.6 records for the
  /// `OSRK` magic and the recovery-key context string.
  static const String context = 'nduzem/drop-key/v1';

  /// Derive the keypair for [dropId].
  ///
  /// Deterministic: the same `identity_priv` and the same drop id always
  /// give the same keypair, so nothing is stored server-side and the
  /// owner's device can re-derive the private half on demand — including
  /// on a different device after a recovery-key restore.
  ///
  /// [identityPrivate] is the owner's X25519 private key, 32 bytes, used
  /// here as the BLAKE2b key (libsodium accepts 16 to 64).
  DropKeyPair derive({
    required Uint8List identityPrivate,
    required String dropId,
  }) {
    if (dropId.isEmpty) {
      throw ArgumentError.value(dropId, 'dropId', 'must not be empty');
    }
    if (identityPrivate.isEmpty) {
      throw ArgumentError.value(
        identityPrivate,
        'identityPrivate',
        'the owner identity private key is required; deriving from nothing '
            'would produce a keypair that looks valid and opens nothing',
      );
    }

    // `context | dropId`, with an explicit separator so the message is
    // unambiguous. A drop id is a server-generated UUID and contains no
    // '|', but the separator costs one byte and removes the question.
    final message = Uint8List.fromList(utf8.encode('$context|$dropId'));

    final master = SecureKey.fromList(_sodium, identityPrivate);
    Uint8List? seedBytes;
    try {
      seedBytes = _sodium.crypto.genericHash(
        message: message,
        outLen: _sodium.crypto.box.seedBytes,
        key: master,
      );
      final seed = SecureKey.fromList(_sodium, seedBytes);
      try {
        final kp = _sodium.crypto.box.seedKeyPair(seed);
        try {
          return DropKeyPair(
            publicKey: kp.publicKey,
            privateKey: kp.secretKey.extractBytes(),
          );
        } finally {
          // The mlock'd buffer must be released even though the bytes
          // have been copied out; the copy is what the caller holds.
          kp.secretKey.dispose();
        }
      } finally {
        seed.dispose();
      }
    } finally {
      master.dispose();
      // The seed is key material in a plain heap buffer. Overwrite it
      // rather than leaving it for the GC to drop whenever it likes.
      if (seedBytes != null) {
        seedBytes.fillRange(0, seedBytes.length, 0);
      }
    }
  }
}

/// A derived per-drop keypair. The public half goes in the link
/// fragment; the private half opens what arrives through it.
class DropKeyPair {
  const DropKeyPair({required this.publicKey, required this.privateKey});

  final Uint8List publicKey;
  final Uint8List privateKey;

  /// Base64 of the public half, as the link builder wants it.
  String get publicKeyB64 => base64Encode(publicKey);
}
