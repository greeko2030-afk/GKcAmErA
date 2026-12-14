import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:gal/gal.dart';

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '60 FPS',
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        home: const HomePage(),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  // Server URL, e.g. https://xxxx.ngrok-free.app  (no trailing slash)
  final _url = TextEditingController();
  // Optional API key. Leave empty until the server needs one.
  final _key = TextEditingController();
  String? _picked;
  String _status = 'ভিডিও বাছাই করুন';
  bool _busy = false;

  Future<void> _pick() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.video);
    if (r != null && r.files.single.path != null) {
      setState(() {
        _picked = r.files.single.path;
        _status = 'বাছাই হয়েছে: ${r.files.single.name}';
      });
    }
  }

  Future<void> _process() async {
    if (_picked == null) {
      setState(() => _status = 'আগে ভিডিও বাছাই করুন');
      return;
    }
    final base = _url.text.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) {
      setState(() => _status = 'Server URL দিন');
      return;
    }
    setState(() {
      _busy = true;
      _status = 'Upload ও processing চলছে... (সময় লাগতে পারে)';
    });
    try {
      final req = http.MultipartRequest('POST', Uri.parse('$base/interpolate'));
      if (_key.text.trim().isNotEmpty) {
        req.headers['x-api-key'] = _key.text.trim();
      }
      req.headers['ngrok-skip-browser-warning'] = '1';
      req.files.add(await http.MultipartFile.fromPath('video', _picked!));
      final streamed = await req.send().timeout(const Duration(minutes: 20));
      if (streamed.statusCode != 200) {
        final body = await streamed.stream.bytesToString();
        throw Exception('Server error ${streamed.statusCode}: $body');
      }
      final bytes = await streamed.stream.toBytes();
      final dir = await getTemporaryDirectory();
      final out = File('${dir.path}/out_60fps_${DateTime.now().millisecondsSinceEpoch}.mp4');
      await out.writeAsBytes(bytes);
      await Gal.putVideo(out.path);
      setState(() => _status = 'শেষ! 60 fps ভিডিও Gallery-তে save হয়েছে');
    } catch (e) {
      setState(() => _status = 'ভুল: $e');
    } finally {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('30 → 60 FPS')),
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: ListView(children: [
            TextField(
              controller: _url,
              decoration: const InputDecoration(
                labelText: 'Server URL',
                hintText: 'https://...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _key,
              decoration: const InputDecoration(
                labelText: 'API key (দরকার হলে)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _pick,
              icon: const Icon(Icons.video_library),
              label: const Text('ভিডিও বাছাই'),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _process,
              icon: const Icon(Icons.bolt),
              label: const Text('60 FPS বানান'),
            ),
            const SizedBox(height: 20),
            if (_busy) const LinearProgressIndicator(),
            const SizedBox(height: 12),
            Text(_status),
          ]),
        ),
      );
}
