import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;

import '../core/config.dart';

/// Structured error surfaced by [ApiClient]. HTTP failures + JSON-decode
/// failures + network exceptions all funnel through here so callers don't
/// need to distinguish `http.ClientException` from a 500 body.
class ApiException implements Exception {
  ApiException({
    required this.statusCode,
    required this.message,
    this.body,
  });

  final int statusCode; // 0 for pre-request / network failures
  final String message;
  final Map<String, dynamic>? body;

  @override
  String toString() => 'ApiException(status=$statusCode, message=$message)';
}

/// Server said "you don't have enough storage budget to commit this
/// upload." Raised specifically for HTTP 402 responses whose JSON body
/// matches the server's `quota_exceeded` shape (see
/// `services/quota.py::InsufficientQuota` + `api/v1/transfers.py`).
///
/// Subclass of [ApiException] so blanket `on ApiException` catches
/// keep working; screens that want to render a "Buy more credit" CTA
/// can type-check for this class and pull the specific numbers off
/// the fields.
///
/// All three fields are in **MiB**, matching the server's contract.
class QuotaExceededException extends ApiException {
  QuotaExceededException({
    required this.requiredMb,
    required this.subRemainingMb,
    required this.creditMb,
  }) : super(
          statusCode: 402,
          message:
              'Not enough storage budget for this send. '
              'Needs $requiredMb MiB; you have $subRemainingMb MiB left on '
              'your plan and $creditMb MiB in credits.',
        );

  /// Bytes the sender tried to commit, converted to MiB by the server.
  final int requiredMb;

  /// Remaining subscription allowance in MiB. Zero for free-tier users
  /// who have used their monthly allotment (or never had one).
  final int subRemainingMb;

  /// Prepaid credit balance in MiB. Zero when the user has never
  /// bought a credit pack.
  final int creditMb;

  @override
  String toString() =>
      'QuotaExceededException(required=${requiredMb}MiB, '
      'sub_remaining=${subRemainingMb}MiB, credit=${creditMb}MiB)';
}

/// Server rejected the transfer because it's above the per-transfer
/// byte cap (`settings.transfer_max_bytes`). Surfaces from
/// `/transfers/initiate` (declared byte_count > cap) and from
/// `/transfers/{id}/commit` (measured object size > cap; a rare
/// bypass-the-presign case).
///
/// Subclass of [ApiException] so blanket `on ApiException` catches
/// still work; screens that want a dedicated "file too large" panel
/// can type-check for this class. The `.message` is user-facing.
class OversizedTransferException extends ApiException {
  OversizedTransferException({required this.capBytes})
      : super(
          statusCode: 413,
          message:
              'This file is too large. The current per-transfer cap is '
              '${_prettyBytes(capBytes)}. Try splitting the file, or get in '
              'touch if you need a higher limit.',
        );

  /// Cap the server reported, in bytes. Screens can use this to size
  /// a "split into N parts of ~X MiB" suggestion if they want.
  final int capBytes;
}

String _prettyBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KiB', 'MiB', 'GiB', 'TiB'];
  var value = bytes / 1024;
  var idx = 0;
  while (value >= 1024 && idx < units.length - 1) {
    value /= 1024;
    idx++;
  }
  final rounded = value >= 100
      ? value.toStringAsFixed(0)
      : value >= 10
          ? value.toStringAsFixed(1)
          : value.toStringAsFixed(2);
  return '$rounded ${units[idx]}';
}

/// Network was unreachable — DNS failure, connection refused, TLS
/// reset, timeout, etc. Subclass of [ApiException] so existing catch
/// blocks pick up the friendly `.message` automatically; callers who
/// want to distinguish (e.g. offer a retry vs. suggest checking
/// credentials) can type-check for this class.
///
/// The `.message` is deliberately user-facing (kept short, no jargon)
/// so screens can render it verbatim without further wrapping. The
/// original driver's message is stashed on `technicalDetail` for
/// logging / debugging.
class NetworkUnreachableException extends ApiException {
  NetworkUnreachableException({this.technicalDetail})
      : super(
          statusCode: 0,
          message:
              "Couldn't reach the server. Check your connection and try again.",
        );

  final String? technicalDetail;

  @override
  String toString() =>
      'NetworkUnreachableException(detail=${technicalDetail ?? '(none)'})';
}

/// The recipient rotated their encryption key since the sender cached it
/// (ADR-0039).
///
/// Typed rather than left as a 409 with a message, for the same reason
/// [QuotaExceededException] is: the caller must branch on it, and a
/// caller matching on prose breaks silently when the wording changes —
/// falling through to the GENERIC error path, so the user sees
/// "something went wrong" instead of a key-change warning. That failure
/// would land exactly where this design is supposed to help.
///
/// Raised at `/initiate`, so nothing has been uploaded.
class RecipientKeyChangedException extends ApiException {
  RecipientKeyChangedException({required super.message})
      : super(statusCode: 409);
}

/// Translate a raw async operation's network failures into a
/// [NetworkUnreachableException]. Catches [http.ClientException],
/// [SocketException], and [TimeoutException] — the three classes of
/// "we couldn't reach the other side" that show up on the storage
/// upload/download path (which doesn't go through [ApiClient]).
///
/// Anything else propagates unchanged so callers still see the true
/// failure for non-network bugs.
Future<T> runWithNetworkErrorTranslation<T>(Future<T> Function() op) async {
  try {
    return await op();
  } on http.ClientException catch (exc) {
    throw NetworkUnreachableException(technicalDetail: exc.message);
  } on SocketException catch (exc) {
    throw NetworkUnreachableException(technicalDetail: exc.message);
  } on TimeoutException catch (exc) {
    throw NetworkUnreachableException(
      technicalDetail: exc.message ?? 'timeout',
    );
  }
}

/// Token-bearer supplier + refresher. The API client stays ignorant of *how*
/// tokens are stored (secure storage vs. in-memory for tests) — it just asks
/// for one, retries once on 401 after asking for a refresh, and reports back
/// when the refresh itself has failed so the auth layer can log the user out.
abstract class TokenSource {
  Future<String?> readAccessToken();

  /// Called on 401. Return the fresh access token, or `null` if refresh
  /// failed (in which case the request that triggered this is NOT retried
  /// and the caller is expected to bounce the user to the login screen).
  Future<String?> refreshAccessToken();
}

/// Supplies the organisation a request should be charged to, if any
/// (M-org-1a item 4).
///
/// Separate from [TokenSource] because the two answer different
/// questions — *who is calling* versus *which account pays* — and
/// because only one of them has a refresh story. [AuthRepository]
/// implements both.
///
/// Returning null means personal mode, and that is the default
/// everywhere: an [ApiClient] built without an [OrgContext] sends no
/// `X-Org-Id` at all and behaves exactly as it did before this existed.
abstract class OrgContext {
  /// The active org's id, or null for personal mode.
  Future<String?> readActiveOrgId();
}

/// Minimal typed wrapper over `package:http`. Handles:
///
///   - joining the configured base URL to relative paths
///   - JSON encoding + decoding
///   - `Authorization: Bearer …` injection when a token is present
///   - `X-Org-Id` injection when an [OrgContext] names an active org
///   - one-shot retry on 401 through [TokenSource.refreshAccessToken]
///   - non-2xx / non-JSON responses funneled through [ApiException]
class ApiClient {
  ApiClient({
    required this.config,
    required this.tokenSource,
    this.orgContext,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final AppConfig config;
  final TokenSource tokenSource;

  /// Null in personal-only builds and in most tests. See [OrgContext].
  final OrgContext? orgContext;

  final http.Client _http;

  /// GET/POST/DELETE — one helper each — return the decoded JSON body.
  Future<Map<String, dynamic>> get(String path, {bool authed = false}) =>
      _send('GET', path, body: null, authed: authed);

  Future<Map<String, dynamic>> post(
    String path, {
    Map<String, dynamic>? body,
    bool authed = false,
  }) =>
      _send('POST', path, body: body, authed: authed);

  Future<Map<String, dynamic>> put(
    String path, {
    Map<String, dynamic>? body,
    bool authed = false,
  }) =>
      _send('PUT', path, body: body, authed: authed);

  /// PATCH, for partial updates. Added for the org member role change
  /// (M-org-1a item 5), which is a PATCH because it sets one field and
  /// a PUT would imply the caller had sent the whole membership.
  Future<Map<String, dynamic>> patch(
    String path, {
    Map<String, dynamic>? body,
    bool authed = false,
  }) =>
      _send('PATCH', path, body: body, authed: authed);

  /// DELETE takes an optional body because some destructive endpoints
  /// re-authenticate. HTTP permits it and `http.Request` sends it; the
  /// alternative — a password in the query string — would put it in
  /// access logs, which is the mistake ADR-0022 already corrected once
  /// for email lookups.
  Future<Map<String, dynamic>> delete(
    String path, {
    Map<String, dynamic>? body,
    bool authed = false,
  }) =>
      _send('DELETE', path, body: body, authed: authed);

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    required Map<String, dynamic>? body,
    required bool authed,
  }) async {
    final url = config.apiBaseUrl.resolve(path);
    final request = http.Request(method, url);
    request.headers['content-type'] = 'application/json';
    request.headers['accept'] = 'application/json';
    if (body != null) request.body = jsonEncode(body);

    if (authed) {
      final token = await tokenSource.readAccessToken();
      if (token != null) request.headers['authorization'] = 'Bearer $token';
      // Org context rides ONLY on authenticated requests, and the
      // restriction is not a tidiness choice. The server resolves
      // `X-Org-Id` through `CurrentUserDep` and 403s a caller who is
      // not a member, so attaching it to an unauthenticated route —
      // a drop upload, a link receive, an invitation preview — could
      // only ever break a path that is deliberately open to people
      // with no account at all.
      final orgId = await orgContext?.readActiveOrgId();
      if (orgId != null) request.headers['x-org-id'] = orgId;
    }

    final response = await _dispatch(request);
    // 401 path: refresh once, retry once, then give up.
    if (authed && response.statusCode == 401) {
      final refreshed = await tokenSource.refreshAccessToken();
      if (refreshed != null) {
        request.headers['authorization'] = 'Bearer $refreshed';
        final retry = await _dispatch(_clone(request));
        return _decode(retry);
      }
    }
    return _decode(response);
  }

  Future<http.Response> _dispatch(http.Request request) async {
    return runWithNetworkErrorTranslation(() async {
      final streamed = await _http.send(request);
      return http.Response.fromStream(streamed);
    });
  }

  Map<String, dynamic> _decode(http.Response response) {
    final decoded = response.body.isEmpty
        ? <String, dynamic>{}
        : _tryDecode(response.body);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return decoded;
    }
    final detail = decoded['detail'];
    // 402 with the structured quota_exceeded shape → typed exception
    // so send-screen error UX can render a "Buy more credit" CTA
    // instead of a bare HTTP-code string.
    if (response.statusCode == 402 &&
        detail is Map<String, dynamic> &&
        detail['error'] == 'quota_exceeded') {
      throw QuotaExceededException(
        requiredMb: (detail['required_mb'] as num? ?? 0).toInt(),
        subRemainingMb: (detail['sub_remaining_mb'] as num? ?? 0).toInt(),
        creditMb: (detail['credit_mb'] as num? ?? 0).toInt(),
      );
    }
    // ADR-0039: stale cached recipient key. Typed so the send screen can
    // branch without matching on the message text.
    if (response.statusCode == 409 &&
        detail is Map<String, dynamic> &&
        detail['error'] == 'recipient_key_changed') {
      throw RecipientKeyChangedException(
        message: (detail['message'] as String?) ??
            "The recipient's encryption key has changed.",
      );
    }
    final message = detail is String
        ? detail
        : _formatValidationDetail(detail) ?? 'HTTP ${response.statusCode}';
    throw ApiException(
      statusCode: response.statusCode,
      message: message,
      body: decoded,
    );
  }

  /// Render FastAPI's 422 body into something a human can act on.
  ///
  /// A validation failure arrives as a LIST, not a string:
  ///
  ///     {"detail": [
  ///       {"type": "missing", "loc": ["body", "byte_count"],
  ///        "msg": "Field required", "input": {...}}
  ///     ]}
  ///
  /// The old code only read `detail` when it was a String, so every 422
  /// collapsed to the literal "HTTP 422" — the server said exactly which
  /// field it rejected and we threw that away, leaving a class of bug
  /// that could only be diagnosed by reading server logs.
  ///
  /// `loc` is trimmed of its leading "body" / "query" segment, which is
  /// noise to the reader. Whole-model validator failures have `loc` of
  /// just `["body"]` and carry the message alone.
  ///
  /// **`input` is deliberately never included.** On this API it echoes
  /// the offending request body, which can hold an email address, a link
  /// password, or an encrypted header — none of which belongs in a
  /// SnackBar, a screenshot in a bug report, or a crash log.
  static String? _formatValidationDetail(Object? detail) {
    if (detail is! List || detail.isEmpty) return null;

    final parts = <String>[];
    for (final entry in detail) {
      if (entry is! Map) continue;
      final msg = entry['msg'];
      if (msg is! String || msg.isEmpty) continue;

      final loc = entry['loc'];
      final field = loc is List
          ? loc
              .whereType<Object>()
              .map((e) => e.toString())
              .where((e) => e != 'body' && e != 'query' && e != 'path')
              .join('.')
          : '';

      parts.add(field.isEmpty ? msg : '$field: $msg');
    }
    if (parts.isEmpty) return null;
    return parts.join('; ');
  }

  Map<String, dynamic> _tryDecode(String body) {
    try {
      final parsed = jsonDecode(body);
      if (parsed is Map<String, dynamic>) return parsed;
      return <String, dynamic>{'raw': parsed};
    } on FormatException {
      return <String, dynamic>{'raw': body};
    }
  }

  http.Request _clone(http.Request original) {
    final r = http.Request(original.method, original.url)
      ..headers.addAll(original.headers)
      ..body = original.body;
    return r;
  }

  void close() => _http.close();
}
