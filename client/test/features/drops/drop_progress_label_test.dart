// The progress line on the uploader's page.
//
// WHY THIS HAS ITS OWN TEST. A stale `_current` once indexed past the
// end of the selection and threw `RangeError (index): Index out of
// range: index should be less than 1: 1` during build. Thrown from
// build, it does not fail one upload — it replaces the page with a red
// screen, on the one page in the product shown to someone who followed
// a link from an email and has never heard of us. They cannot tell that
// from the service being broken, and the document does not get sent.
//
// The state that caused it is reset in both places that start a run.
// This asserts the other half: that the line is incapable of throwing
// even when handed an index with no file behind it. The original defect
// was reachable only through a web-only file picker, which a widget
// test cannot drive, so the label is a pure function to make this
// testable at all.
import 'package:flutter_test/flutter_test.dart';
import 'package:nduzem/features/drops/drop_upload_screen.dart';
import 'package:nduzem/features/drops/drop_upload_service.dart';

void main() {
  group('dropProgressLabel', () {
    test('counts files when there is more than one', () {
      expect(
        dropProgressLabel(
          phase: DropUploadPhase.uploading,
          current: 1,
          names: const ['a.pdf', 'b.pdf', 'c.pdf'],
        ),
        'Uploading 2 of 3 — b.pdf',
      );
    });

    test('omits the counter for a single file', () {
      expect(
        dropProgressLabel(
          phase: DropUploadPhase.encrypting,
          current: 0,
          names: const ['only.pdf'],
        ),
        'Encrypting — only.pdf',
      );
    });

    test('names every phase', () {
      expect(
        dropProgressLabel(
          phase: DropUploadPhase.done,
          current: 0,
          names: const ['x.pdf'],
        ),
        'Finishing — x.pdf',
      );
    });

    // The regression. Two files sent, then one file chosen: `_current`
    // was left at 1 against a list of length 1.
    test('does not throw when the index is past the end', () {
      expect(
        dropProgressLabel(
          phase: DropUploadPhase.uploading,
          current: 1,
          names: const ['only.pdf'],
        ),
        'Uploading',
      );
    });

    test('does not throw when nothing is selected', () {
      expect(
        dropProgressLabel(
          phase: DropUploadPhase.encrypting,
          current: 0,
          names: const [],
        ),
        'Encrypting',
      );
    });

    test('does not throw on a negative index', () {
      expect(
        dropProgressLabel(
          phase: DropUploadPhase.uploading,
          current: -1,
          names: const ['a.pdf'],
        ),
        'Uploading',
      );
    });
  });
}
