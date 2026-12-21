import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:mime/mime.dart' show lookupMimeType;

import '../../crypto/plaintext_source.dart';
import 'picked_file.dart';

/// Choosing files on iOS and Android.
///
/// The web counterpart is `pickFilesWeb` in `web_file_picker_web.dart`.
/// Callers pick between them with `kIsWeb`.
///
/// **This lives here because two screens need it, and one of them did
/// not have it.** The send screen always picked files on mobile; the
/// drop uploader page checked `kIsWeb` and returned, silently, with its
/// button still enabled. On iOS that produced a fully rendered upload
/// form whose only action did nothing — a feature compiled into the
/// binary that no user could use. App Review rejected the first
/// submission under guideline 5.6 for "features that appear to have
/// been intentionally hidden", and whether or not this was the specific
/// artefact they found, it fits the description exactly. A platform
/// conditional that disables a visible control, with nothing said to
/// the user, is indistinguishable from concealment.
///
/// Having one implementation is the point: the next screen that needs
/// to pick a file cannot accidentally ship without mobile support.
class PickFileError implements Exception {
  const PickFileError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Open the system picker and describe what came back.
///
/// Returns an empty list when the user cancels, which is not an error.
/// Throws [PickFileError] when a chosen file cannot be read, so the
/// caller can show the reason rather than failing mid-upload.
Future<List<PickedFile>> pickFilesMobile({bool allowMultiple = true}) async {
  final res = await FilePicker.platform.pickFiles(
    withData: false,
    allowMultiple: allowMultiple,
  );
  if (res == null || res.files.isEmpty) return const [];

  final picked = <PickedFile>[];
  for (final f in res.files) {
    if (f.path == null) {
      throw PickFileError('Could not read "${f.name}" — no path was returned.');
    }
    final int size;
    try {
      size = await File(f.path!).length();
    } on Object catch (exc) {
      throw PickFileError('Could not stat "${f.name}": $exc');
    }
    final mime = lookupMimeType(f.name);
    picked.add(
      PickedFile(
        source: FilePlaintextSource(
          path: f.path!,
          filename: f.name,
          lengthBytes: size,
          mimeType: mime,
        ),
        name: f.name,
        mime: mime,
        length: size,
      ),
    );
  }
  return picked;
}
