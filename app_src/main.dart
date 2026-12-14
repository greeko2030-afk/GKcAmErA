import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

// ---- Settings you may want to change ----
const int kChunkMs = 1000; // length of each recorded chunk
const int kStartBuffer = 2; // processed chunks to wait for before playback starts (~3 s delay)
const ResolutionPreset kResolution = ResolutionPreset.high; // high = 720p, medium = 480p (faster)
// -----------------------------------------

late List<CameraDescription> _cameras;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  try {
    _cameras = await availableCameras();
  } catch (_) {
    _cameras = [];
  }
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '60 FPS Camera',
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        home: const HomePage(),
      );
}

class _Chunk {
  final int index;
  final String path;
  _Chunk(this.index, this.path);
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _url = TextEditingController();
  final _key = TextEditingController(); // optional API key, leave empty for now

  CameraController? _cam;
  bool _recording = false;
  bool _stopRequested = false;
  String _session = '';
  String _status = 'Enter the server URL, then press Record';

  int _recorded = 0, _uploaded = 0, _played = 0;
  double _lastProc = 0;

  final Queue<_Chunk> _pending = Queue();
  bool _pumping = false;

  final List<String> _ready = [];
  int _playIdx = 0;
  bool _loopRunning = false;
  bool _allUploaded = false;
  bool _loadingNext = false;
  VideoPlayerController? _current;
  VideoPlayerController? _preloaded;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  void _set(VoidCallback f) {
    if (mounted) setState(f);
  }

  Future<void> _initCamera() async {
    if (_cameras.isEmpty) {
      _set(() => _status = 'No camera found');
      return;
    }
    final desc = _cameras.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.back,
      orElse: () => _cameras.first,
    );
    final c = CameraController(desc, kResolution, enableAudio: false);
    try {
      await c.initialize();
    } catch (e) {
      _set(() => _status = 'Camera error: $e');
      return;
    }
    if (!mounted) return;
    setState(() => _cam = c);
  }

  String get _base => _url.text.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> get _headers => {
        'ngrok-skip-browser-warning': '1',
        if (_key.text.trim().isNotEmpty) 'x-api-key': _key.text.trim(),
      };

  // ---------------- Recording ----------------

  Future<void> _start() async {
    if (_base.isEmpty) {
      _set(() => _status = 'Please enter the server URL');
      return;
    }
    if (_cam == null || _loopRunning) return;
    _resetPlayers();
    _session = DateTime.now().millisecondsSinceEpoch.toString();
    _pending.clear();
    _ready.clear();
    _playIdx = 0;
    _recorded = 0;
    _uploaded = 0;
    _played = 0;
    _lastProc = 0;
    _allUploaded = false;
    _stopRequested = false;
    _set(() {
      _recording = true;
      _status = 'Recording... the 60 fps view appears after a few seconds';
    });
    unawaited(_playLoop());
    unawaited(_recordLoop());
  }

  Future<void> _recordLoop() async {
    final cam = _cam!;
    var index = 0;
    try {
      await cam.startVideoRecording();
      while (true) {
        final sw = Stopwatch()..start();
        while (sw.elapsedMilliseconds < kChunkMs && !_stopRequested) {
          await Future.delayed(const Duration(milliseconds: 20));
        }
        final file = await cam.stopVideoRecording();
        final last = _stopRequested;
        if (!last) await cam.startVideoRecording();
        _recorded++;
        _pending.add(_Chunk(index++, file.path));
        unawaited(_pump());
        if (last) break;
      }
    } catch (e) {
      _set(() => _status = 'Record error: $e');
    }
    _set(() => _recording = false);
    await _finishSession();
  }

  // ---------------- Upload queue (strictly in order) ----------------

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    while (_pending.isNotEmpty) {
      final c = _pending.removeFirst();
      final sw = Stopwatch()..start();
      try {
        final out = await _uploadChunk(c);
        _ready.add(out);
        _uploaded++;
        _lastProc = sw.elapsedMilliseconds / 1000.0;
        _set(() {});
      } catch (e) {
        _set(() => _status = 'Chunk ${c.index} failed: $e');
      }
      try {
        await File(c.path).delete();
      } catch (_) {}
    }
    _pumping = false;
  }

  Future<String> _uploadChunk(_Chunk c) async {
    Object? lastErr;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final uri = Uri.parse('$_base/chunk?session=$_session&index=${c.index}');
        final req = http.MultipartRequest('POST', uri);
        req.headers.addAll(_headers);
        req.files.add(await http.MultipartFile.fromPath('video', c.path));
        final res = await req.send().timeout(const Duration(seconds: 90));
        if (res.statusCode != 200) {
          final b = await res.stream.bytesToString();
          throw Exception('HTTP ${res.statusCode}: $b');
        }
        final bytes = await res.stream.toBytes();
        final dir = await getTemporaryDirectory();
        final out = File('${dir.path}/s${_session}_${c.index}.mp4');
        await out.writeAsBytes(bytes);
        return out.path;
      } catch (e) {
        lastErr = e;
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }
    throw lastErr!;
  }

  // ---------------- Delayed playback of the 60 fps chunks ----------------

  Future<VideoPlayerController> _load(String path) async {
    final c = VideoPlayerController.file(File(path));
    await c.initialize();
    return c;
  }

  Future<void> _playLoop() async {
    if (_loopRunning) return;
    _loopRunning = true;
    try {
      while (_ready.length < kStartBuffer && !_allUploaded) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      while (true) {
        if (_playIdx >= _ready.length) {
          if (_allUploaded) break;
          await Future.delayed(const Duration(milliseconds: 100));
          continue;
        }
        final ctrl = _preloaded ?? await _load(_ready[_playIdx]);
        _preloaded = null;
        _playIdx++;
        final old = _current;
        _set(() => _current = ctrl);
        await ctrl.play();
        _played++;
        if (old != null) {
          Future.delayed(const Duration(milliseconds: 200), () => old.dispose());
        }
        while (true) {
          final v = ctrl.value;
          if (v.hasError) break;
          if (v.isInitialized && v.position >= v.duration - const Duration(milliseconds: 40)) break;
          if (_preloaded == null && !_loadingNext && _playIdx < _ready.length) {
            _loadingNext = true;
            _load(_ready[_playIdx]).then((c) {
              _preloaded = c;
              _loadingNext = false;
            }).catchError((_) {
              _loadingNext = false;
            });
          }
          await Future.delayed(const Duration(milliseconds: 20));
        }
      }
    } catch (e) {
      _set(() => _status = 'Playback error: $e');
    }
    _loopRunning = false;
    _set(() {});
  }

  void _resetPlayers() {
    _current?.dispose();
    _preloaded?.dispose();
    _current = null;
    _preloaded = null;
    _loadingNext = false;
  }

  // ---------------- Finish: join all chunks into one 60 fps video ----------------

  Future<void> _finishSession() async {
    _set(() => _status = 'Processing the last chunks...');
    while (_pumping || _pending.isNotEmpty) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    _allUploaded = true;
    if (_uploaded == 0) {
      _set(() => _status = 'Nothing was processed. Check the server URL.');
      return;
    }
    _set(() => _status = 'Joining the full 60 fps video...');
    try {
      final res = await http
          .post(Uri.parse('$_base/finish?session=$_session'), headers: _headers)
          .timeout(const Duration(minutes: 5));
      if (res.statusCode != 200) {
        throw Exception('HTTP ${res.statusCode}: ${res.body}');
      }
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/final_$_session.mp4');
      await f.writeAsBytes(res.bodyBytes);
      await Gal.putVideo(f.path);
      _set(() => _status = 'Done! The 60 fps video is saved to your Gallery.');
    } catch (e) {
      _set(() => _status = 'Finish error: $e');
    }
  }

  @override
  void dispose() {
    _cam?.dispose();
    _current?.dispose();
    _preloaded?.dispose();
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  // ---------------- UI ----------------

  @override
  Widget build(BuildContext context) {
    final cam = _cam;
    final cur = _current;
    final slow = _lastProc > 1.3;
    return Scaffold(
      appBar: AppBar(title: const Text('60 FPS Camera')),
      body: SafeArea(
        child: Column(children: [
          if (!_recording && !_loopRunning)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Column(children: [
                TextField(
                  controller: _url,
                  decoration: const InputDecoration(
                    labelText: 'Server URL',
                    hintText: 'https://xxxx.trycloudflare.com',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _key,
                  decoration: const InputDecoration(
                    labelText: 'API key (optional)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ]),
            ),
          Expanded(
            child: Stack(children: [
              Center(
                child: (cur != null && cur.value.isInitialized)
                    ? AspectRatio(
                        aspectRatio: cur.value.aspectRatio,
                        child: VideoPlayer(cur),
                      )
                    : const Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'The delayed 60 fps view will appear here',
                          textAlign: TextAlign.center,
                        ),
                      ),
              ),
              if (cam != null && cam.value.isInitialized)
                Positioned(
                  right: 8,
                  top: 8,
                  width: 96,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: CameraPreview(cam),
                  ),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Column(children: [
              Text(
                'Recorded $_recorded  |  Processed $_uploaded  |  Played $_played'
                '  |  last chunk ${_lastProc.toStringAsFixed(1)} s',
                style: const TextStyle(fontSize: 12),
              ),
              if (slow)
                const Text(
                  'Warning: the server is slower than real time, the delay will grow',
                  style: TextStyle(fontSize: 12, color: Colors.red),
                ),
              const SizedBox(height: 4),
              Text(_status, textAlign: TextAlign.center),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: FilledButton.icon(
              onPressed: _recording
                  ? () => setState(() => _stopRequested = true)
                  : (_cam == null || _loopRunning ? null : _start),
              icon: Icon(_recording ? Icons.stop : Icons.fiber_manual_record),
              label: Text(_recording ? 'Stop' : (_loopRunning ? 'Finishing...' : 'Record')),
            ),
          ),
        ]),
      ),
    );
  }
}
