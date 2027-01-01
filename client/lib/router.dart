import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'features/auth/auth_providers.dart';
import 'features/auth/login_screen.dart';
import 'features/auth/password_reset_confirm_screen.dart';
import 'features/auth/password_reset_request_screen.dart';
import 'features/auth/register_screen.dart';
import 'features/auth/key_backup_screen.dart';
import 'features/auth/restore_key_screen.dart';
import 'features/auth/rotate_key_screen.dart';
import 'features/auth/totp_challenge_screen.dart';
import 'features/auth/disable_mfa_screen.dart';
import 'features/auth/totp_enroll_screen.dart';
import 'features/auth/verify_email_screen.dart';
import 'features/billing/paywall_screen.dart';
import 'features/history/transfer_history_screen.dart';
import 'features/home/home_screen.dart';
import 'features/orgs/org_invite_screen.dart';
import 'features/orgs/team_screen.dart';
import 'features/transfers/batch_send_screen.dart';
import 'features/settings/delete_account_screen.dart';
import 'features/drops/drop_arrivals_screen.dart';
import 'features/drops/drop_upload_screen.dart';
import 'features/drops/drops_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/transfers/inbox_screen.dart';
import 'features/transfers/link_receive_screen.dart';
import 'features/transfers/receive_screen.dart';
import 'features/transfers/send_screen.dart';
import 'features/verify_contact/verify_contact_screen.dart';

/// Application routing tree.
///
/// The router reads `authSessionProvider` and redirects on session state:
///
///   - unauthenticated user → `/login` (except the register /
///     verify-email / password-reset paths, which are self-serve
///     pre-auth surfaces)
///   - authenticated user hitting `/login` or `/register` → `/`
///
/// Deep links land on `/verify-email?user_id=…&token=…` (M1.5),
/// `/password-reset?user_id=…&token=…` (M1.7) or
/// `/org-invite?token=…` (M-org-1a). All of them, custom-scheme and
/// universal / app-link alike, converge here.
/// Paths a signed-out visitor is allowed to reach.
///
/// An allowlist, so the default for any new route is "requires a
/// session" — the safe direction. Pulled out of the redirect closure so
/// it can be tested directly: it decides which screens skip the login
/// gate, and until M-org-1a it had no test at all, which is how
/// `/org-invite` came to be mailed out before it was on the list.
///
/// A path missing from here does not fail loudly. It silently becomes
/// the login screen, so a deep link that should open a document or an
/// invitation instead looks like a prompt to sign in — with, in the
/// invitation case, nothing to sign in with.
bool isPreAuthSurface(String path) {
  return path == '/login' ||
      path == '/register' ||
      path == '/login/totp' ||
      path == '/verify-email' ||
      path == '/password-reset' ||
      // An org invitation is reachable with no session, by necessity
      // (M-org-1a item 4). The common invitee has no account at all —
      // that is the whole point of inviting a firm's staff — so
      // bouncing them to /login would make the invitation look like a
      // login page and leave them with nothing to sign in WITH. The
      // screen itself says what they have been invited to and offers
      // the two ways in.
      path == '/org-invite' ||
      // Link-mode receive is unauthenticated by design (ADR-0010).
      // Signed-out users tapping a share link must be able to land on
      // the receive screen without a login detour.
      path.startsWith('/r/') ||
      // A file-drop upload is unauthenticated by design (ADR-0040):
      // the whole feature exists so someone WITHOUT an account can send
      // a document. Bouncing them to /login would defeat it, and would
      // do so silently — the link would simply appear to be a login
      // page.
      path.startsWith('/drop/');
}

final routerProvider = Provider<GoRouter>((ref) {
  final refresh = _AuthRefreshListenable(ref);
  return GoRouter(
    initialLocation: '/',
    refreshListenable: refresh,
    redirect: (context, state) {
      final session = ref.read(authSessionProvider);
      // While the initial keystore probe is in flight, hold on `/` — the
      // splash-y HomeScreen renders a spinner and reroutes when the value
      // arrives.
      if (session.isLoading) return null;
      final isSignedIn = session.value != null;
      final path = state.uri.path;

      if (!isSignedIn && !isPreAuthSurface(path)) return '/login';
      if (isSignedIn && (path == '/login' || path == '/register')) return '/';
      return null;
    },
    routes: [
      GoRoute(path: '/', builder: (_, __) => const HomeScreen()),
      GoRoute(path: '/login', builder: (_, __) => const LoginScreen()),
      GoRoute(path: '/register', builder: (_, __) => const RegisterScreen()),
      // Reachable from the fingerprint card on the home screen, which is
      // where the problem surfaces — the card is what says "not
      // available on this device".
      GoRoute(
        path: '/rotate-key',
        builder: (_, __) => const RotateKeyScreen(),
      ),
      GoRoute(
        path: '/key-backup',
        builder: (_, __) => const KeyBackupScreen(),
      ),
      GoRoute(
        path: '/restore-key',
        builder: (_, __) => const RestoreKeyScreen(),
      ),
      GoRoute(
        path: '/drops',
        builder: (_, __) => const DropsScreen(),
      ),
      // What arrived through one upload link (ADR-0040 phase 4c).
      GoRoute(
        path: '/drops/:dropId',
        builder: (context, state) => DropArrivalsScreen(
          dropId: state.pathParameters['dropId'] ?? '',
        ),
      ),
      // The uploader's page (ADR-0040 phase 4b). **WEB ONLY.**
      //
      // The owner's identity key arrives as the `k` parameter of THIS
      // route, and the whole route lives in the URL fragment because
      // the web app uses go_router's default hash strategy. Browsers
      // transmit nothing after `#`, so `k` never reaches the server —
      // which is what stops a compromised server substituting its own
      // key and reading every upload. See `drop_link.dart`.
      //
      // That design is also why this route cannot exist on iOS or
      // Android, and why it must not be compiled into those builds.
      //
      // A universal link or App Link is matched on the URL **path**. A
      // drop link's path is `/` — everything identifying the route sits
      // after the `#`, where it has to stay. So there is no path to
      // claim in the apple-app-site-association file short of claiming
      // the whole site, and no drop link can ever open the app.
      // Nothing inside the app navigates here either: the owner's
      // screens go to `/drops` and `/drops/:dropId`.
      //
      // Registered unconditionally, this shipped a complete upload
      // screen inside the iOS binary that no user could reach, whose
      // one control did nothing because `_pick` returned early off the
      // web. App Review rejected the submission under guideline 5.6,
      // "features that appear to have been intentionally hidden". That
      // is a fair description of what was there, however innocently it
      // got there: a shared Flutter codebase compiled for two targets.
      //
      // `kIsWeb` is a compile-time constant, so on mobile this entry is
      // const-folded away and `DropUploadScreen` is tree-shaken out
      // with it. The iOS build now contains no upload page at all,
      // which is a claim that can be checked rather than argued.
      if (kIsWeb)
        GoRoute(
          path: '/drop/:dropId',
          builder: (context, state) => DropUploadScreen(
            dropId: state.pathParameters['dropId'] ?? '',
            dropKeyParam: state.uri.queryParameters['k'],
            versionParam: state.uri.queryParameters['v'],
            // Absent on most links: attribution is off by default
            // (ADR-0041 decision 2). Present, it is only readable with
            // the drop password, so it reaches the screen as an opaque
            // string and stays opaque until the uploader types one.
            attrParam: state.uri.queryParameters['a'],
            // The reference labels the owner asked for, if any
            // (ADR-0041 decision 3). Plaintext, unlike `a`, because the
            // uploader has to see the form before they have typed
            // anything — and it is in the fragment, so the server still
            // never learns the firm's workflow.
            fieldsParam: state.uri.queryParameters['f'],
          ),
        ),
      GoRoute(
        path: '/settings',
        builder: (_, __) => const SettingsScreen(),
      ),
      GoRoute(
        path: '/settings/delete-account',
        builder: (_, __) => const DeleteAccountScreen(),
      ),
      GoRoute(
        path: '/login/totp',
        builder: (context, state) {
          final session = state.uri.queryParameters['session'] ?? '';
          return TotpChallengeScreen(mfaSession: session);
        },
      ),
      GoRoute(
        path: '/verify-email',
        builder: (context, state) {
          final q = state.uri.queryParameters;
          final userId = q['user_id'] ?? '';
          return VerifyEmailScreen(
            userId: userId,
            email: q['email'],
            token: q['token'],
          );
        },
      ),
      // M-org-1a org invitation. The server mails
      // `/org-invite?token=…`; the token is the only parameter, so the
      // org name and the invited address come from the preview call
      // rather than the URL. That keeps one copy of those facts instead
      // of two that can disagree, and keeps an email address out of a
      // URL that lands in browser history (§4.1, ADR-0022).
      GoRoute(
        path: '/org-invite',
        builder: (context, state) => OrgInviteScreen(
          token: state.uri.queryParameters['token'] ?? '',
        ),
      ),
      GoRoute(
        path: '/mfa/enroll',
        builder: (_, __) => const TotpEnrollScreen(),
      ),
      GoRoute(
        path: '/mfa/disable',
        builder: (_, __) => const DisableMfaScreen(),
      ),
      // M2.5 out-of-band contact verification.
      GoRoute(
        path: '/verify-contact',
        builder: (_, __) => const VerifyContactScreen(),
      ),
      // M2 transfer surface.
      GoRoute(path: '/send', builder: (_, __) => const SendScreen()),
      // Multi-file batch progress + completion (ADR-0009).
      GoRoute(
        path: '/send/batch',
        builder: (_, __) => const BatchSendScreen(),
      ),
      GoRoute(path: '/inbox', builder: (_, __) => const InboxScreen()),
      // M3 billing surface — balance + catalog + IAP verify (stubbed).
      GoRoute(path: '/paywall', builder: (_, __) => const PaywallScreen()),
      // Local transfer history (ADR-0007).
      GoRoute(
        path: '/history',
        builder: (_, __) => const TransferHistoryScreen(),
      ),
      // Managing an organisation's people (M-org-1a item 5). NOT on the
      // pre-auth allowlist: it acts on the signed-in account's active
      // org context, so there is nothing for a signed-out visitor to
      // see. It takes no org in the path for the same reason — a second
      // way to choose an org would be a second source of truth.
      GoRoute(
        path: '/team',
        builder: (_, __) => const TeamScreen(),
      ),
      GoRoute(
        path: '/receive/:transferId',
        builder: (context, state) => ReceiveScreen(
          transferId: state.pathParameters['transferId'] ?? '',
        ),
      ),
      // In-app link-mode receive (ADR-0010). Matches the web decrypt
      // page's URL shape (`<origin>/r/<id>#<K_file>`) so a universal
      // link opens either the app or the fallback web page depending
      // on Android verification state. The K_file rides in the URL
      // fragment — never transmitted to the server.
      GoRoute(
        path: '/r/:transferId',
        builder: (context, state) => LinkReceiveScreen(
          transferId: state.pathParameters['transferId'] ?? '',
          fileKeyB64Url: state.uri.fragment,
        ),
      ),
      // M1.7 password-reset. Backend link is
      // `/password-reset?user_id=…&token=…` — same path handles both
      // phases: with the token pair it shows the "choose new password"
      // form; without, it shows the "enter your email" form.
      GoRoute(
        path: '/password-reset',
        builder: (context, state) {
          final q = state.uri.queryParameters;
          final userId = q['user_id'];
          final token = q['token'];
          if (userId != null && token != null) {
            return PasswordResetConfirmScreen(userId: userId, token: token);
          }
          return const PasswordResetRequestScreen();
        },
      ),
    ],
  );
});

/// Bridges Riverpod's `authSessionProvider` change events to go_router's
/// `refreshListenable`, which expects a `Listenable`. Without this the
/// router won't re-evaluate `redirect` after sign-in/out.
class _AuthRefreshListenable extends ChangeNotifier {
  _AuthRefreshListenable(this._ref) {
    _sub = _ref.listen(authSessionProvider, (_, __) => notifyListeners());
  }

  final Ref _ref;
  late final ProviderSubscription<Object?> _sub;

  @override
  void dispose() {
    _sub.close();
    super.dispose();
  }
}
