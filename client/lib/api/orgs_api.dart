import 'api_client.dart';

/// `/v1/orgs/*` client (M-org-1a).
///
/// Two groups of calls that look alike and are not:
///
///   - [myOrgs] is how a client discovers which organisation it belongs
///     to. The `X-Org-Id` header has to come from somewhere, and this
///     is the somewhere — there is no other way to learn it.
///   - [previewInvite] and [acceptInvite] are the invitee's side of an
///     invitation. `previewInvite` is deliberately **unauthenticated**:
///     the common case is someone who has never heard of us and has no
///     account, and asking them to sign in before telling them what
///     they are being asked to join is how an invitation gets deleted
///     as spam.
///
/// The third group, added for the Team screen (item 5), is the ADMIN
/// side: [members], [updateMemberRole], [removeMember], [createInvite],
/// [pendingInvites] and [revokeInvite]. Every one of them is gated
/// server-side by `OrgAdminDep`, so a member who somehow reaches them
/// gets a 403 rather than a partial answer — the UI hides them, but the
/// hiding is a courtesy, not the control.
class OrgsApi {
  const OrgsApi(this._client);
  final ApiClient _client;

  /// `GET /v1/orgs` — every org the caller belongs to, with their role.
  ///
  /// Requires a VERIFIED account server-side, so callers must not
  /// invoke it on an unverified session: it would 403, and the 403
  /// means "not verified yet", not "no orgs". [AuthRepository] skips
  /// the call entirely in that state rather than interpreting the
  /// error.
  Future<List<OrgSummary>> myOrgs() async {
    final body = await _client.get('/v1/orgs', authed: true);
    final raw = (body['orgs'] as List<dynamic>? ?? const <dynamic>[]);
    return raw
        .cast<Map<String, dynamic>>()
        .map(OrgSummary.fromJson)
        .toList(growable: false);
  }

  /// `GET /v1/orgs/invites/{token}` — what an invitation is, for someone
  /// who may have no account.
  ///
  /// Unauthenticated on purpose (see the class doc). Everything it
  /// returns was already in the email the token arrived in, so a token
  /// holder learns nothing new — and notably NOT whether the invited
  /// address has an account, which the client knows about itself
  /// without asking.
  ///
  /// A dead token (absent, used, revoked, expired, or an org since
  /// deleted) is a single generic 400 from the server. Callers should
  /// render one "this invitation is no longer valid" state rather than
  /// trying to tell those apart, because the server will not say.
  Future<InvitePreview> previewInvite(String token) async {
    final body = await _client.get('/v1/orgs/invites/$token');
    return InvitePreview(
      orgName: body['org_name'] as String,
      email: body['email'] as String,
      role: body['role'] as String,
      expiresAt: DateTime.parse(body['expires_at'] as String),
    );
  }

  /// `POST /v1/orgs/invites/accept` — join the org the token names.
  ///
  /// Requires a verified account, and will be refused with **403** when
  /// the signed-in address is not the one the invitation was sent to.
  /// That refusal is specific rather than generic for a reason worth
  /// knowing before writing the UI: the usual cause is a real invitee
  /// who signed in with their personal address, and telling them
  /// "invalid or expired" would send them off to delete the email.
  /// Surface it as "sign in with `<the invited address>`", not as an
  /// error.
  Future<OrgSummary> acceptInvite(String token) async {
    final body = await _client.post(
      '/v1/orgs/invites/accept',
      body: <String, dynamic>{'token': token},
      authed: true,
    );
    return OrgSummary.fromJson(body);
  }

  // --- The admin side (Team screen, item 5) --------------------------------

  /// `GET /v1/orgs/{orgId}/members` — the roster, admin only.
  ///
  /// Includes members whose accounts have been ERASED, as rows with
  /// [OrgMember.erased] set and no handle or email. They are not
  /// filtered out here because an admin needs to see that a seat is
  /// occupied by someone who is gone, and removing them is the only way
  /// to free it.
  Future<List<OrgMember>> members(String orgId) async {
    final body = await _client.get('/v1/orgs/$orgId/members', authed: true);
    final raw = (body['members'] as List<dynamic>? ?? const <dynamic>[]);
    return raw
        .cast<Map<String, dynamic>>()
        .map(OrgMember.fromJson)
        .toList(growable: false);
  }

  /// `PATCH /v1/orgs/{orgId}/members/{userId}` — promote or demote.
  ///
  /// Returns the WHOLE refreshed roster, not the one member changed,
  /// because that is what the endpoint returns (`OrgMemberListResponse`).
  /// It is the more useful shape anyway: a promotion changes what the
  /// screen may offer for every other row, since the last-admin rule
  /// depends on the count.
  ///
  /// The server refuses to demote the last admin (409). Surface that as
  /// an explanation rather than a failure: the remedy is to promote
  /// somebody first, which is a thing the admin can do on this screen.
  Future<List<OrgMember>> updateMemberRole(
    String orgId,
    String userId, {
    required String role,
  }) async {
    final body = await _client.patch(
      '/v1/orgs/$orgId/members/$userId',
      body: <String, dynamic>{'role': role},
      authed: true,
    );
    final raw = (body['members'] as List<dynamic>? ?? const <dynamic>[]);
    return raw
        .cast<Map<String, dynamic>>()
        .map(OrgMember.fromJson)
        .toList(growable: false);
  }

  /// `DELETE /v1/orgs/{orgId}/members/{userId}` — remove from the org.
  ///
  /// Not retroactive: transfers the member already sent under this org
  /// keep their `org_id`, because the firm's activity record is a
  /// record of what happened, not of who currently works there.
  Future<void> removeMember(String orgId, String userId) async {
    await _client.delete('/v1/orgs/$orgId/members/$userId', authed: true);
  }

  /// `POST /v1/orgs/{orgId}/invites` — invite an address.
  ///
  /// Returns [InviteCreated.emailSent] false when the invitation was
  /// minted but the mail did not go out. That is not a failure to
  /// swallow: the invitation is valid and re-sendable, and the admin is
  /// the only person who can tell the invitee by another route.
  ///
  /// Four refusals worth distinguishing in the UI, because the server
  /// already distinguishes them:
  ///   - **409** the address is already a member
  ///   - **429** invited too recently (a five-minute per-address
  ///     cooldown; the mail goes to a third party who never asked to
  ///     hear from us)
  ///   - **400** the domain cannot receive mail, or the address is
  ///     suppressed after an earlier bounce or complaint
  ///
  /// Note what the response does NOT tell you: whether the address has
  /// a Nduzem account. It cannot, by design — an admin is an ordinary
  /// user outside their own org, and an answer here would make every
  /// admin an account-existence oracle over the whole user base.
  Future<InviteCreated> createInvite(
    String orgId, {
    required String email,
    String role = 'member',
  }) async {
    final body = await _client.post(
      '/v1/orgs/$orgId/invites',
      body: <String, dynamic>{'email': email, 'role': role},
      authed: true,
    );
    return InviteCreated(
      inviteId: body['invite_id'] as String,
      email: body['email'] as String,
      role: body['role'] as String,
      expiresAt: DateTime.parse(body['expires_at'] as String),
      emailSent: body['email_sent'] as bool? ?? false,
    );
  }

  /// `GET /v1/orgs/{orgId}/invites` — invitations not yet accepted.
  ///
  /// Includes expired ones, flagged as such, because an admin asking
  /// "did I invite them?" needs a yes with a reason rather than a
  /// silence they will read as a no.
  Future<List<OrgInviteSummary>> pendingInvites(String orgId) async {
    final body = await _client.get('/v1/orgs/$orgId/invites', authed: true);
    final raw = (body['invites'] as List<dynamic>? ?? const <dynamic>[]);
    return raw
        .cast<Map<String, dynamic>>()
        .map(OrgInviteSummary.fromJson)
        .toList(growable: false);
  }

  /// `DELETE /v1/orgs/{orgId}/invites/{inviteId}` — revoke.
  ///
  /// Also frees the five-minute cooldown on that address, so "revoke
  /// and re-send" works as the obvious fix for a typo'd invitation.
  Future<void> revokeInvite(String orgId, String inviteId) async {
    await _client.delete('/v1/orgs/$orgId/invites/$inviteId', authed: true);
  }
}

/// A row in the roster.
class OrgMember {
  const OrgMember({
    required this.userId,
    required this.handle,
    required this.email,
    required this.erased,
    required this.role,
    required this.joinedAt,
  });

  factory OrgMember.fromJson(Map<String, dynamic> json) => OrgMember(
        userId: json['user_id'] as String,
        handle: json['handle'] as String?,
        email: json['email'] as String?,
        erased: json['erased'] as bool? ?? false,
        role: json['role'] as String? ?? 'member',
        joinedAt: DateTime.parse(json['joined_at'] as String),
      );

  final String userId;

  /// Null when [erased]. The account's PII columns are tombstoned by an
  /// Article 17 erasure while the membership row survives until an
  /// admin removes it.
  final String? handle;
  final String? email;

  final bool erased;
  final String role;
  final DateTime joinedAt;

  bool get isAdmin => role == 'admin';

  /// What to show in a list. Never the raw user id for a live account —
  /// it means nothing to an admin — but for an erased one it is all
  /// there is, and "a removed account" with no way to tell two of them
  /// apart would make the seat impossible to identify.
  String get label {
    if (erased) return 'Removed account · ${userId.substring(0, 8)}';
    final h = handle;
    if (h != null && h.isNotEmpty) return '@$h';
    return email ?? userId;
  }
}

/// An invitation an admin can see: sent, not yet accepted.
///
/// [email] is the address it was sent to, decrypted server-side for an
/// authorised admin. It is null only if the stored ciphertext could not
/// be decrypted, which is a key-rotation fault rather than a state the
/// UI should try to explain.
class OrgInviteSummary {
  const OrgInviteSummary({
    required this.inviteId,
    required this.email,
    required this.role,
    required this.createdAt,
    required this.expiresAt,
    required this.status,
  });

  factory OrgInviteSummary.fromJson(Map<String, dynamic> json) =>
      OrgInviteSummary(
        inviteId: json['invite_id'] as String,
        email: json['email'] as String?,
        role: json['role'] as String? ?? 'member',
        createdAt: DateTime.parse(json['created_at'] as String),
        expiresAt: DateTime.parse(json['expires_at'] as String),
        status: json['status'] as String? ?? 'pending',
      );

  final String inviteId;
  final String? email;
  final String role;
  final DateTime createdAt;
  final DateTime expiresAt;

  /// `pending` or `expired`. Accepted and revoked invitations are not
  /// returned at all.
  final String status;

  bool get isExpired => status == 'expired';
}

/// The result of minting one invitation.
class InviteCreated {
  const InviteCreated({
    required this.inviteId,
    required this.email,
    required this.role,
    required this.expiresAt,
    required this.emailSent,
  });

  final String inviteId;
  final String email;
  final String role;
  final DateTime expiresAt;

  /// False when the invitation exists but the mail failed. The UI must
  /// say so — an admin who thinks the mail went out will wait for a
  /// reply that cannot come.
  final bool emailSent;
}

/// One organisation the caller belongs to.
class OrgSummary {
  const OrgSummary({
    required this.orgId,
    required this.name,
    required this.myRole,
    required this.memberCount,
  });

  factory OrgSummary.fromJson(Map<String, dynamic> json) => OrgSummary(
        orgId: json['org_id'] as String,
        name: json['name'] as String,
        myRole: json['my_role'] as String? ?? 'member',
        memberCount: (json['member_count'] as num? ?? 0).toInt(),
      );

  final String orgId;
  final String name;

  /// `admin` or `member`. Drives whether the Team screen is offered at
  /// all — an org admin is an ordinary user everywhere else, so this is
  /// NOT the platform-admin flag on `/v1/users/me`.
  final String myRole;

  final int memberCount;

  bool get isAdmin => myRole == 'admin';
}

/// What a token holder is told before being asked to act.
class InvitePreview {
  const InvitePreview({
    required this.orgName,
    required this.email,
    required this.role,
    required this.expiresAt,
  });

  final String orgName;

  /// The address the invitation was sent to. The screen shows this
  /// because accepting under any other address is refused, and a
  /// signed-out invitee needs to know which one to register with —
  /// the single most common way an invitation goes wrong.
  final String email;

  final String role;
  final DateTime expiresAt;

  bool get isForAdmin => role == 'admin';
}
