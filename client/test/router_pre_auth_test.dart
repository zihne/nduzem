// Which paths a signed-out visitor may reach.
//
// This is an allowlist, and the failure it guards against is silent. A
// path missing from it does not error — the router redirects to
// `/login`, so a deep link that should open a document, an upload page
// or an invitation instead looks like a prompt to sign in. Nothing
// crashes, nothing is logged, and the link simply appears to be broken
// to whoever was sent it.
//
// It had no test until M-org-1a, which is exactly how `/org-invite` came
// to be mailed to invitees before it was on the list: the server-side
// invitation flow was complete and tested, and every invitation landed
// on a login screen that the recipient — who by definition has no
// account yet — had nothing to sign in with.
//
// The inverse matters just as much. Every entry here is a screen that
// renders with no session, so an ordinary authenticated route added to
// this list by mistake would be reachable by anyone.
import 'package:flutter_test/flutter_test.dart';

import 'package:nduzem/router.dart';

void main() {
  group('isPreAuthSurface', () {
    test('admits the deep-link landing surfaces', () {
      // Each of these is the destination of a link in an email or a
      // message, so each is opened by someone who may well not be
      // signed in on this device.
      expect(isPreAuthSurface('/login'), isTrue);
      expect(isPreAuthSurface('/register'), isTrue);
      expect(isPreAuthSurface('/login/totp'), isTrue);
      expect(isPreAuthSurface('/verify-email'), isTrue);
      expect(isPreAuthSurface('/password-reset'), isTrue);
      expect(isPreAuthSurface('/org-invite'), isTrue);
    });

    test('admits link-mode receive and drop upload by prefix', () {
      // Both carry an id in the path, so these are prefix matches
      // rather than equality (ADR-0010, ADR-0040).
      expect(isPreAuthSurface('/r/abc-123'), isTrue);
      expect(isPreAuthSurface('/drop/abc-123'), isTrue);
    });

    test('refuses everything else, which is the point of an allowlist',
        () {
      // The default for a new route must be "needs a session". These are
      // the screens that would leak if the list were a denylist, or if
      // someone widened a prefix.
      for (final path in <String>[
        '/',
        '/send',
        '/inbox',
        '/history',
        '/settings',
        '/settings/delete-account',
        '/paywall',
        '/drops',
        '/verify-contact',
        '/mfa/enroll',
        '/mfa/disable',
        // M-org-1a item 5. It acts on the signed-in account's active org
        // context, so there is nothing a signed-out visitor could be
        // shown — and everything behind it is admin-gated server-side.
        '/team',
      ]) {
        expect(isPreAuthSurface(path), isFalse, reason: path);
      }
    });

    test('does not admit a path that merely CONTAINS an allowed one', () {
      // `startsWith` is only used where it is meant to be. A route like
      // `/settings/r/x` must not inherit link-mode's exemption, and
      // `/org-invite` is equality, so nothing nests under it.
      expect(isPreAuthSurface('/settings/r/abc'), isFalse);
      expect(isPreAuthSurface('/x/drop/abc'), isFalse);
      expect(isPreAuthSurface('/org-invite/admin'), isFalse);
    });
  });
}
