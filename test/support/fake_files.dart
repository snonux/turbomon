import 'package:turbomon/services/file_source.dart';

/// Serves fixed file contents by path.
class FakeFiles implements FileSource {
  FakeFiles([Map<String, String>? files]) : files = files ?? {};

  final Map<String, String> files;

  /// Every path read and directory listed, in order, so tests can check
  /// what the reader caches.
  final reads = <String>[];
  final lists = <String>[];

  @override
  Future<String?> read(String path) async {
    reads.add(path);
    return files[path];
  }

  @override
  Future<List<String>> list(String directory, String prefix) async {
    lists.add(directory);
    return _list(directory, prefix);
  }

  List<String> _list(String directory, String prefix) => {
    for (final p in files.keys)
      if (p.startsWith('$directory/$prefix'))
        p.substring(0, p.lastIndexOf('/')),
  }.toList()..sort();
}
