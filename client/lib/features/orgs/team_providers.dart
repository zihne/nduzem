import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../api/orgs_api.dart';
import '../auth/auth_providers.dart';

/// The roster of one org (M-org-1a item 5).
///
/// Keyed by org id rather than reading the active context, so the
/// provider cannot go stale against a context switch mid-screen: the
/// screen decides which org it is looking at once, and everything it
/// shows is that org.
///
/// Admin-only server-side. A member reaching this gets a 403, which
/// surfaces as an error state rather than an empty roster — an empty
/// list would read as "an org with no members", which is impossible and
/// therefore a lie.
final orgMembersProvider =
    FutureProvider.family<List<OrgMember>, String>((ref, orgId) async {
  final api = await ref.watch(orgsApiProvider.future);
  return api.members(orgId);
});

/// Invitations sent and not yet accepted, including expired ones.
final orgInvitesProvider =
    FutureProvider.family<List<OrgInviteSummary>, String>((ref, orgId) async {
  final api = await ref.watch(orgsApiProvider.future);
  return api.pendingInvites(orgId);
});
