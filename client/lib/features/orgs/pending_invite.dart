import '../../storage/secure_storage.dart';

/// Remembers an invitation the user has opened but not yet finished
/// (M-org-1a item 4).
///
/// Why this exists at all. Opening an invitation link is usually the
/// FIRST thing an invitee ever does with Nduzem — they have no account,
/// because that is the common case for a firm inviting its staff. So the
/// flow is: tap the link, read what it is, register, go to an inbox,
/// confirm an address, come back. Without somewhere to put the token,
/// "come back" means finding the original email again, and the
/// invitation quietly fails for exactly the users it was written for.
///
/// Deliberately NOT part of [AuthRepository]. It is not session state —
/// it outlives sign-out on purpose, because the remedy for accepting
/// under the wrong address is to sign in as the right one — and folding
/// it in would put a non-auth concern behind the auth mutex.
///
/// A separate class rather than a bare storage read because screens do
/// not touch [SecureStore] directly in this codebase; they go through a
/// repository that can be swapped in a test.
class PendingInviteStore {
  const PendingInviteStore(this._storage);
  final SecureStore _storage;

  /// The token of an invitation still waiting to be accepted, if any.
  Future<String?> read() => _storage.read(SecureStore.kPendingInviteToken);

  /// Remember a token for later. Called when the invitation screen has
  /// confirmed with the server that the token is live — never on an
  /// unvalidated one, or a typo in a link would park junk in storage
  /// and keep offering it.
  Future<void> remember(String token) =>
      _storage.write(SecureStore.kPendingInviteToken, token);

  /// Forget it: accepted, or the server has refused it for good.
  ///
  /// A refusal the user can act on — "that invitation was for another
  /// address" — is NOT one of those, and must not clear the token. The
  /// user is about to sign out and sign back in as the invited person,
  /// and the whole point of keeping it is to be there when they do.
  Future<void> clear() => _storage.delete(SecureStore.kPendingInviteToken);
}
