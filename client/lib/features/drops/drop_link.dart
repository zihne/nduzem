/// Composing the upload link for a file drop (ADR-0040 decision 2,
/// ADR-0041 decision 1).
///
/// Kept in its own file, away from any widget, because this is the
/// security-critical line of the whole feature and it should be
/// readable and testable on its own.
///
/// WHY THE CLIENT BUILDS THIS AND NOT THE SERVER. The link carries an
/// X25519 public key in the URL *fragment*. The uploader's browser
/// seals `K_file` to that key, and the uploader has no prior
/// relationship with the owner and no fingerprint to check it against.
/// So whoever supplies the key decides who can read the uploads.
///
/// If the key were fetched from the API, a compromised or compelled
/// server could return its own and read every document uploaded, and no
/// participant could detect it. Taking the key from the owner's own
/// device removes the server from that position entirely — which is why
/// `POST /v1/drops` deliberately returns no link and no public key, and
/// why this function takes the key from local key material rather than
/// from any response.
///
/// The fragment is also never transmitted by the browser, so the server
/// does not learn it even incidentally. Same property link mode relies
/// on for `K_file`, and the same one `privacy.html` and the whitepaper
/// mean by "a fragment we never see".
///
/// WHICH KEY, AND WHY IT CHANGED (v2). Until v2 the key was the owner's
/// long-term `identity_pub`, byte-identical in every link they ever
/// created. Two uploaders holding two of the same owner's links could
/// compare the `k` parameter and learn they share a counterparty —
/// requiring no leak and no compromise, only that they compare notes.
/// In legal work those two uploaders are routinely adverse: opposing
/// parties, multiple claimants, witnesses in one matter. v2 carries a
/// per-drop key derived in `crypto/drop_key.dart`, so two links of the
/// same owner have nothing in common.
///
/// WHY THE KEY IS A QUERY PARAMETER *INSIDE* THE FRAGMENT. The web app
/// has no `usePathUrlStrategy()`, so Flutter web uses the default hash
/// strategy and go_router takes the route itself from the fragment. A
/// link of the form `/drop/<id>#k=...` therefore asks go_router to
/// treat `k=...` as the route and it fails an assertion before the
/// screen is ever built.
///
/// So the route and its parameters share the fragment:
///
///     https://app.nduzem.com/#/drop/<id>?v=2&k=<per-drop public key>
///
/// The security property is unchanged, and this is the part worth being
/// sure about: browsers transmit nothing after `#`, so a `?k=` sitting
/// inside the fragment is as invisible to the server as a bare
/// fragment was. It is a query parameter of the client-side route, not
/// of the HTTP request — the server sees `GET /`.
///
/// The drop id is already the route's path segment, so the fragment
/// does not restate it. ADR-0041 writes the layout as
/// `v2 | drop_id | k_d | enc_attr`, which is shorthand for the fields
/// rather than a byte concatenation.
///
/// Link mode does not hit this because its web decrypt page is a static
/// page in `infra/www` that reads `location.hash` itself, rather than a
/// go_router route.
library;

import 'dart:convert';
import 'dart:typed_data';

/// The fragment format this client writes.
///
/// Bumped when the meaning of any fragment field changes, so that an
/// older or newer link is *refused* rather than misread. v1 links
/// carried `identity_pub` in `k` and no `v` at all.
const int dropFragmentVersion = 2;

/// Build `https://<host>/#/drop/<id>?v=2&k=<per-drop public key>`,
/// optionally with `&a=<attribution block>` and `&f=<field labels>`.
///
/// [dropKeyB64] must be the public half of the keypair derived for this
/// drop by `DropKeys.derive` — never the owner's `identity_pub`, which
/// is what made v1 links linkable to one another.
///
/// [attrB64] is the optional attribution block from
/// `DropAttribution.seal` (ADR-0041 decision 2), which names the owner
/// to an uploader who has the drop password and is an opaque blob to
/// anyone else. Omitted means attribution is off, which is the default:
/// a link with no `a` is not a degraded link, it is the anonymous one.
///
/// [fieldsB64] is the optional list of reference labels the owner wants
/// filled in, from `encodeDropFieldLabels` (ADR-0041 decision 3). It
/// rides in the fragment rather than coming from `GET /v1/uploads/{id}`
/// so that the label set — which describes the firm's workflow — never
/// reaches us. Unlike [attrB64] it is not encrypted: see
/// `drop_fields.dart` for why that is the right trade for a form the
/// uploader has to be able to see before they have typed anything.
///
/// [appUrlBase] is where the WEB APP is served (`app.nduzem.com`), not
/// `AppConfig.appUrlBase`. The share host is the bare marketing
/// domain on purpose, and a drop link pointing there resolves to the
/// marketing site and does nothing. That shipped: see AppConfig.
String buildDropUploadUrl({
  required Uri appUrlBase,
  required String dropId,
  required String dropKeyB64,
  String? attrB64,
  String? fieldsB64,
}) {
  if (dropId.isEmpty) {
    throw ArgumentError.value(dropId, 'dropId', 'must not be empty');
  }
  if (dropKeyB64.isEmpty) {
    throw ArgumentError.value(
      dropKeyB64,
      'dropKeyB64',
      'must not be empty. A drop link without the per-drop key is '
          'unusable, and silently producing one would look like it worked',
    );
  }

  // base64url without padding, matching link mode's K_file encoding so
  // the web side has one decoding path rather than two.
  final k =
      dropKeyB64.replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');

  // Everything after `#` is the client-side route plus its parameters.
  // The host part keeps any path the deployment is served under.
  final trimmed = appUrlBase.path.endsWith('/')
      ? appUrlBase.path.substring(0, appUrlBase.path.length - 1)
      : appUrlBase.path;
  final origin = appUrlBase.replace(path: trimmed).toString();
  final base = '$origin/#/drop/$dropId?v=$dropFragmentVersion&k=$k';
  // `seal` and `encodeDropFieldLabels` both emit base64url without
  // padding, so there is nothing to percent-encode. Each is appended
  // after the parameters that were there before it, so switching one on
  // does not move the others — which keeps two of an owner's links
  // visually comparable when somebody is debugging one.
  var url = base;
  if (attrB64 != null && attrB64.isNotEmpty) url = '$url&a=$attrB64';
  if (fieldsB64 != null && fieldsB64.isNotEmpty) url = '$url&f=$fieldsB64';
  return url;
}

/// Recover the per-drop X25519 public key from the `k` parameter of a
/// drop link.
///
/// The inverse of [buildDropUploadUrl], kept beside it so the two
/// cannot drift — a parser that silently disagrees with the builder
/// produces uploads nobody can open.
///
/// Returns **null** rather than throwing or guessing when the value is
/// absent or malformed. That happens for real: some mail clients and
/// chat apps strip URL fragments, and a hand-retyped link loses
/// everything after the `#`. The uploader page must say the link is
/// incomplete, because the alternative is encrypting a document to
/// nothing and reporting success.
Uint8List? decodeDropKeyParam(String? value) {
  if (value == null || value.isEmpty) return null;
  try {
    var b64 = value.replaceAll('-', '+').replaceAll('_', '/');
    b64 += '=' * ((4 - b64.length % 4) % 4);
    final bytes = base64Decode(b64);
    return bytes.isEmpty ? null : Uint8List.fromList(bytes);
  } on FormatException {
    return null;
  }
}

/// What the uploader page should do with a link's `v` parameter.
enum DropLinkVersion {
  /// `v` matches [dropFragmentVersion]. Proceed.
  supported,

  /// No `v` at all: a v1 link, whose `k` is the owner's `identity_pub`.
  ///
  /// Refused rather than honoured. Sealing to the key in a v1 link
  /// still *works* — it produces ciphertext the owner cannot open,
  /// because their client now derives a per-drop key and that is the
  /// only private half it will try. Accepting the upload would tell
  /// the uploader their document was delivered when it was not, which
  /// is the worst of the three outcomes.
  legacy,

  /// A `v` this build does not know. Also refused: a newer link may
  /// put different meaning in `k`, and guessing produces an upload
  /// nobody can read.
  unsupported,
}

/// Classify the `v` parameter of a drop link's in-fragment route.
///
/// Deliberately strict in both directions. The security-relevant case
/// is not a malformed link but a *well-formed link from another
/// version*, which would otherwise encrypt successfully to a key the
/// owner never derives.
DropLinkVersion classifyDropLinkVersion(String? value) {
  if (value == null || value.isEmpty) return DropLinkVersion.legacy;
  // An exact string match, not `int.tryParse`. The version is a token,
  // not a quantity, and `int.tryParse` silently accepts surrounding
  // whitespace — `int.tryParse(' 2')` is 2 — so a parse-based check
  // treats values this build never writes as its own. Comparing against
  // the canonical spelling admits exactly what the builder emits.
  if (value == '$dropFragmentVersion') return DropLinkVersion.supported;
  return DropLinkVersion.unsupported;
}
