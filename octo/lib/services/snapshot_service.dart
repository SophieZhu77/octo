import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';

/// Persists camera snapshots to the app's own private documents directory -
/// deliberately NOT the shared photo library, since that needs extra
/// platform permissions (NSPhotoLibraryAddUsageDescription on iOS, etc.)
/// that would have to be wired into the native project files by hand.
/// App-private storage needs no permission prompt at all, so "take a
/// picture and save it" works out of the box.
class SnapshotService {
  Future<String> saveSnapshot(Uint8List jpegBytes) async {
    final docsDir = await getApplicationDocumentsDirectory();
    final snapshotsDir = Directory('${docsDir.path}/octo_snapshots');
    if (!await snapshotsDir.exists()) {
      await snapshotsDir.create(recursive: true);
    }

    final fileName = 'snapshot_${_formatTimestamp(DateTime.now())}.jpg';
    final file = File('${snapshotsDir.path}/$fileName');
    await file.writeAsBytes(jpegBytes);
    return fileName;
  }

  String _formatTimestamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }
}