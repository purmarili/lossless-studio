// Projects are saved as JSON in the app's private documents folder. They only reference media
// (gallery URIs); the user's videos are never copied or changed.

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'model.dart';

class Store {
  static Future<Directory> _dir() async {
    final d = Directory('${(await getApplicationDocumentsDirectory()).path}/projects');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static Future<String> tempDir(String name) async {
    final d = Directory('${(await getTemporaryDirectory()).path}/$name');
    if (!await d.exists()) await d.create(recursive: true);
    return d.path;
  }

  static Future<List<Project>> list() async {
    final d = await _dir();
    final out = <Project>[];
    await for (final f in d.list()) {
      if (f is! File || !f.path.endsWith('.json')) continue;
      try {
        out.add(Project.fromJson(jsonDecode(await f.readAsString()) as Map));
      } catch (_) {
        // A damaged file: skip it rather than failing the whole list.
      }
    }
    out.sort((a, b) => b.updated.compareTo(a.updated));
    return out;
  }

  static Future<void> save(Project p) async {
    p.updated = DateTime.now();
    final d = await _dir();
    final tmp = File('${d.path}/${p.id}.json.tmp');
    await tmp.writeAsString(p.encode(), flush: true);
    await tmp.rename('${d.path}/${p.id}.json');
  }

  static Future<void> delete(Project p) async {
    final f = File('${(await _dir()).path}/${p.id}.json');
    if (await f.exists()) await f.delete();
  }
}
