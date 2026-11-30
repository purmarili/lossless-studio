import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'editor.dart';
import 'engine.dart';
import 'licenses.dart';
import 'model.dart';
import 'store.dart';

const accent = Color(0xFF2EC4F1);
const bg = Color(0xFF0E0E10);
const surface = Color(0xFF1C1C1F);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  registerNativeLicenses();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: bg,
    statusBarIconBrightness: Brightness.light,
  ));
  runApp(const LosslessStudioApp());
}

class LosslessStudioApp extends StatelessWidget {
  const LosslessStudioApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(seedColor: accent, brightness: Brightness.dark)
        .copyWith(primary: accent, surface: surface, onPrimary: Colors.black);
    return MaterialApp(
      title: 'Lossless Studio',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: scheme,
        scaffoldBackgroundColor: bg,
        appBarTheme: const AppBarTheme(backgroundColor: bg, elevation: 0, scrolledUnderElevation: 0),
        bottomSheetTheme: const BottomSheetThemeData(backgroundColor: surface, showDragHandle: true),
        sliderTheme: const SliderThemeData(showValueIndicator: ShowValueIndicator.onDrag),
      ),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  List<Project>? _projects;
  bool _picking = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final p = await Store.list();
    if (mounted) setState(() => _projects = p);
    final used = <String>{
      for (final pr in p) ...[
        for (final s in pr.segments) ...[s.media.uri, if (s.reversedFrom != null) (s.reversedFrom!['media'] as Map)['uri'] as String],
        for (final o in pr.overlays) o.media.uri,
        for (final a in pr.audios) a.media.uri,
      ],
    };
    Engine.cleanupMedia(used).catchError((_) {});
  }

  Future<void> _newProject() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final media = await Engine.pickMedia();
      if (media.isEmpty || !mounted) return;
      final n = (_projects?.length ?? 0) + 1;
      final p = Project(name: 'Project $n')..segments = [for (final m in media) Segment(m)];
      await Store.save(p);
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => EditorScreen(project: p)));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not open media: $e')));
    } finally {
      if (mounted) setState(() => _picking = false);
      _reload();
    }
  }

  Future<void> _open(Project p) async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => EditorScreen(project: p)));
    await _reload();
    // The editor saves once more when its closing animation ends; pick that up too.
    await Future.delayed(const Duration(milliseconds: 700));
    if (mounted) _reload();
  }

  Future<void> _projectMenu(Project p) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.edit_outlined), title: const Text('Rename'), onTap: () => Navigator.pop(c, 'rename')),
          ListTile(leading: const Icon(Icons.copy_outlined), title: const Text('Duplicate'), onTap: () => Navigator.pop(c, 'dup')),
          ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.redAccent),
              title: const Text('Delete', style: TextStyle(color: Colors.redAccent)),
              onTap: () => Navigator.pop(c, 'delete')),
        ]),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'rename') {
      final name = await askText(context, 'Rename project', p.name);
      if (name != null && name.trim().isNotEmpty) {
        p.name = name.trim();
        await Store.save(p);
      }
    } else if (action == 'dup') {
      final c = p.copy()
        ..id = newId()
        ..name = '${p.name} copy';
      await Store.save(c);
    } else if (action == 'delete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text('Delete "${p.name}"?'),
          content: const Text('Only the project is deleted. Your videos and photos stay in your gallery.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Delete')),
          ],
        ),
      );
      if (ok == true) await Store.delete(p);
    }
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    final projects = _projects;
    return Scaffold(
      body: SafeArea(
        child: CustomScrollView(slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 24, 8, 4),
              child: Row(children: [
                const Expanded(
                  child: Text('Lossless Studio', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800)),
                ),
                IconButton(
                  key: const Key('about'),
                  tooltip: 'About and licences',
                  icon: const Icon(Icons.info_outline, color: Colors.white60),
                  onPressed: () => showAbout(context),
                ),
              ]),
            ),
          ),
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Text('Edit videos. Untouched footage keeps its original quality.',
                  style: TextStyle(color: Colors.white60)),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Material(
                color: accent,
                borderRadius: BorderRadius.circular(18),
                child: InkWell(
                  key: const Key('newProject'),
                  borderRadius: BorderRadius.circular(18),
                  onTap: _newProject,
                  child: SizedBox(
                    height: 110,
                    child: Center(
                      child: _picking
                          ? const CircularProgressIndicator(color: Colors.black)
                          : const Column(mainAxisSize: MainAxisSize.min, children: [
                              Icon(Icons.add_rounded, size: 40, color: Colors.black),
                              Text('New project',
                                  style: TextStyle(color: Colors.black, fontSize: 17, fontWeight: FontWeight.w700)),
                            ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(20, 28, 20, 10),
              child: Text('Projects', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            ),
          ),
          if (projects == null)
            const SliverToBoxAdapter(child: Center(child: CircularProgressIndicator()))
          else if (projects.isEmpty)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text('Your projects will appear here.',
                    textAlign: TextAlign.center, style: TextStyle(color: Colors.white38)),
              ),
            )
          else
            SliverList.builder(
              itemCount: projects.length,
              itemBuilder: (c, i) => _ProjectTile(
                project: projects[i],
                onTap: () => _open(projects[i]),
                onMenu: () => _projectMenu(projects[i]),
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ]),
      ),
    );
  }
}

class _ProjectTile extends StatefulWidget {
  final Project project;
  final VoidCallback onTap, onMenu;
  const _ProjectTile({required this.project, required this.onTap, required this.onMenu});
  @override
  State<_ProjectTile> createState() => _ProjectTileState();
}

class _ProjectTileState extends State<_ProjectTile> {
  @override
  void initState() {
    super.initState();
    final s = widget.project.segments.firstOrNull;
    if (s != null && !Thumbs.has(s.media.uri, s.inMs)) {
      Thumbs.load(s.media.uri, s.isImage, [s.inMs]).then((_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    final s = p.segments.firstOrNull;
    final thumb = s == null ? null : Thumbs.get(s.media.uri, s.inMs);
    final d = p.updated;
    final date = '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    return InkWell(
      onTap: widget.onTap,
      onLongPress: widget.onMenu,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Container(
              width: 72,
              height: 72,
              color: surface,
              child: thumb == null
                  ? const Icon(Icons.movie_outlined, color: Colors.white24)
                  : Image.memory(thumb, fit: BoxFit.cover, gaplessPlayback: true),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), maxLines: 1, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 4),
              Text('${formatTime(p.durationMs)} · ${p.segments.length} clip${p.segments.length == 1 ? '' : 's'} · $date',
                  style: const TextStyle(color: Colors.white54, fontSize: 13)),
            ]),
          ),
          IconButton(icon: const Icon(Icons.more_vert), onPressed: widget.onMenu),
        ]),
      ),
    );
  }
}

Future<String?> askText(BuildContext context, String title, String initial, {String action = 'Save', int maxLines = 1}) {
  final ctl = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctl,
        autofocus: true,
        minLines: 1,
        maxLines: maxLines,
        textCapitalization: TextCapitalization.sentences,
        onSubmitted: maxLines == 1 ? (v) => Navigator.pop(c, v) : null,
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(c, ctl.text), child: Text(action)),
      ],
    ),
  );
}
