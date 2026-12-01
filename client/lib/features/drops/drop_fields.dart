/// The references a drop owner asks an uploader for (ADR-0041
/// decision 3).
///
/// A document arriving through an upload link used to carry nothing but
/// a filename. A firm collecting ten files for one matter had no way to
/// tell which client sent which, short of opening each one — and
/// "which matter is this?" is the first question asked of any document
/// that arrives. So the owner may name up to [dropFieldsMax] short
/// fields when creating the link, and the uploader fills them in.
///
/// **WHERE EACH HALF LIVES, AND WHY.** The labels travel to the
/// uploader in the **link fragment**, which browsers never transmit, so
/// the server never learns them. The alternative was serving them from
/// `GET /v1/uploads/{id}`, which is anonymous and would therefore hold
/// the firm's workflow — "Matter number", "Patient ID", "Claim
/// reference" — in plaintext on our side, for a feature that needs
/// nothing from us. The values travel back inside `enc_header`, sealed
/// under `K_file` (see `crypto/envelope.dart`), together with a copy of
/// each label: the owner may be reading the arrival on a device that
/// never saw the link, so the label has to be in the envelope rather
/// than looked up.
///
/// **THE FIELDS ARE NOT SEARCHABLE AND NEVER WILL BE.** Nothing can
/// index what it cannot decrypt. An owner who expects to search by
/// matter number is going to be disappointed, which is a product cost
/// of the architecture and not a gap to be closed later.
///
/// **NOTHING HERE IS MANDATORY.** A field left blank is simply absent
/// from the header. Requiring one would be the easy choice and the
/// wrong one: the uploader is doing someone a favour from an email, and
/// a client who does not know their own matter number would be stopped
/// at the last step and would go back to attaching the document to an
/// email instead. A blank the firm has to chase beats a document that
/// never arrives.
///
/// **BOTH ENDS RENDER STRINGS THE OTHER END WROTE.** The labels are the
/// owner's text on the uploader's page; the values are the uploader's
/// text on the owner's screen. That is a small phishing surface in the
/// first direction — anyone can create an account, make a drop and
/// label a field "Confirm your email password" — and a display-spoofing
/// surface in both. Hence [sanitiseFieldText] on every string crossing
/// in either direction, short caps, and the fixed caption on the
/// uploader's page saying who asked for these and that a password is
/// never one of them.
library;

import 'dart:convert';

/// Most fields one drop may ask for.
///
/// Four, deliberately low. The point is a reference the recipient can
/// file the document by, and a form on a stranger's page is a cost paid
/// by the person doing the favour. ADR-0041 names four as the working
/// assumption and nothing since has argued for more.
const int dropFieldsMax = 4;

/// Longest label an owner may set.
const int dropFieldLabelMaxChars = 32;

/// Longest value an uploader may type.
///
/// A reference, not free text. The budget is real — the header is
/// padded to a 1 KiB block and four long values plus a long filename is
/// what reaches the second block — but the stronger reason is that a
/// field someone writes a paragraph into is a field the recipient
/// cannot file by.
const int dropFieldValueMaxChars = 120;

/// Encode owner-defined labels for the `f` parameter of a drop link.
///
/// Returns null when there is nothing to carry, which is the normal
/// case: a link that asks for no references is the default and is not a
/// degraded link.
///
/// The labels are normalised here rather than at the point of display,
/// so that what the owner sees in the dialog is what the uploader will
/// see, and so a link cannot carry a label this build would refuse to
/// render.
String? encodeDropFieldLabels(List<String> labels) {
  final clean = <String>[];
  for (final raw in labels) {
    final label = sanitiseFieldText(raw, maxChars: dropFieldLabelMaxChars);
    if (label.isEmpty) continue;
    clean.add(label);
    if (clean.length == dropFieldsMax) break;
  }
  if (clean.isEmpty) return null;
  final json = utf8.encode(jsonEncode(clean));
  return base64Url.encode(json).replaceAll('=', '');
}

/// Recover the labels from a link's `f` parameter.
///
/// Returns an **empty list** for anything it does not like, and never
/// throws. Every input here is reachable by whoever holds the link, and
/// a malformed `f` must cost the form and not the page: the uploader's
/// actual job is to encrypt a file to `k`, which needs none of this.
///
/// The inverse of [encodeDropFieldLabels], kept beside it so the two
/// cannot drift.
List<String> decodeDropFieldLabels(String? value) {
  if (value == null || value.isEmpty) return const [];
  try {
    var b64 = value.replaceAll('-', '+').replaceAll('_', '/');
    b64 += '=' * ((4 - b64.length % 4) % 4);
    final decoded = jsonDecode(utf8.decode(base64Decode(b64)));
    if (decoded is! List) return const [];
    final out = <String>[];
    for (final entry in decoded) {
      if (entry is! String) continue;
      final label = sanitiseFieldText(entry, maxChars: dropFieldLabelMaxChars);
      if (label.isEmpty) continue;
      out.add(label);
      if (out.length == dropFieldsMax) break;
    }
    return List.unmodifiable(out);
  } on Object {
    // Malformed base64, invalid UTF-8, JSON that is not a list: one
    // answer, because there is nothing useful to say to someone whose
    // link was mangled by a mail client and no reason to let it throw
    // on the way past.
    return const [];
  }
}

/// Make a string written by the other party safe to put on screen.
///
/// Four things, each for its own reason:
///
///   - **Control characters are removed.** A newline inside a
///     `TextField` label or a list row turns one line into several and
///     lets short text push the rest of the page around.
///   - **Bidi overrides and zero-width characters are removed.**
///     U+202E and friends reorder what follows them visually, so a
///     label can be made to read as something other than what it
///     contains. The zero-width marks are how two different strings are
///     made to look identical.
///   - **Whitespace is collapsed.** Leading runs of spaces are the
///     cheap way to push text out of a row and look like separate
///     content.
///   - **Length is capped**, with an ellipsis when it bites, so a
///     truncated value does not read as a complete one.
///
/// None of this is a substitute for the caps and the caption on the
/// uploader's page. It is the floor: whatever arrives, it renders as one
/// short line of text.
String sanitiseFieldText(String raw, {required int maxChars}) {
  final kept = <int>[];
  for (final rune in raw.runes) {
    final drop =
        // C0 controls and DEL.
        rune < 0x20 ||
            rune == 0x7f ||
            // C1 controls, and the non-breaking space — a run of
            // which is the usual way to indent text in a field that
            // trims ordinary spaces.
            (rune >= 0x80 && rune <= 0xa0) ||
            rune == 0x3000 ||
            // Zero-width space/joiners and the bidi marks.
            (rune >= 0x200b && rune <= 0x200f) ||
            // Bidi embeddings and overrides.
            (rune >= 0x202a && rune <= 0x202e) ||
            // Line and paragraph separators.
            rune == 0x2028 ||
            rune == 0x2029 ||
            // Bidi isolates.
            (rune >= 0x2066 && rune <= 0x2069) ||
            // Zero-width no-break space / BOM.
            rune == 0xfeff;
    // Substituted rather than deleted: deleting the space in
    // "Matter\nnumber" would join two words that were never one.
    final rune2 = drop ? 0x20 : rune;
    // Collapse runs of whitespace as we go, and drop a leading one.
    final isSpace = rune2 == 0x20 || rune2 == 0x09;
    if (isSpace && (kept.isEmpty || kept.last == 0x20)) continue;
    kept.add(isSpace ? 0x20 : rune2);
  }
  while (kept.isNotEmpty && kept.last == 0x20) {
    kept.removeLast();
  }
  if (kept.length <= maxChars) return String.fromCharCodes(kept);
  // One rune short of the cap, so the result including the ellipsis is
  // never longer than the cap promises.
  return '${String.fromCharCodes(kept.take(maxChars - 1))}…';
}
