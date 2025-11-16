// main.dart placeholder, replace with code from canvas
// For brevity, include the full code provided in the canvas.
// StoryFlow: Flutter app (Android) — main.dart
// Purpose: import MP3, detect long silences, reduce long silences to a natural duration (default 0.8s), export clean MP3.
// Dependencies (pubspec.yaml):
//   ffmpeg_kit_flutter_full_gpl: ^4.5.1
//   file_picker: ^5.2.6
//   path_provider: ^2.0.15
//   permission_handler: ^10.4.0
//   audioplayers: ^2.1.1
//   fluttertoast: ^8.2.1
// Notes: This is a single-file proof-of-concept. For production, split into files, add error handling and tests.

import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:ffmpeg_kit_flutter_full_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_full_gpl/rc.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:fluttertoast/fluttertoast.dart';

void main() => runApp(StoryFlowApp());

class StoryFlowApp extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'StoryFlow',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        primaryColor: Colors.greenAccent,
      ),
      home: HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  @override
  _HomePageState createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  String? _inputPath;
  String? _outputPath;
  bool _processing = false;
  double _silenceThresholdDb = -40.0; // default
  double _minSilenceSec = 1.5; // default — silences longer than this are considered for trimming
  double _targetSilenceSec = 0.8; // reduce long silences to this length

  final AudioPlayer _player = AudioPlayer();

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  Future<void> pickFile() async {
    var status = await Permission.storage.request();
    if (!status.isGranted) {
      Fluttertoast.showToast(msg: 'Permissão de armazenamento necessária');
      return;
    }

    FilePickerResult? result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['mp3', 'wav', 'm4a', 'aac'],
    );
    if (result != null && result.files.single.path != null) {
      setState(() {
        _inputPath = result.files.single.path!;
        _outputPath = null;
      });
    }
  }

  Future<void> playFile(String path) async {
    await _player.stop();
    await _player.play(DeviceFileSource(path));
  }

  Future<void> processAudio() async {
    if (_inputPath == null) {
      Fluttertoast.showToast(msg: 'Escolha um arquivo primeiro');
      return;
    }
    setState(() => _processing = true);

    final dir = await getTemporaryDirectory();
    final tmp = dir.path;

    // 1) Run silencedetect to capture silences
    // ffmpeg -i input.mp3 -af silencedetect=noise=-40dB:d=1.5 -f null -
    final silencedetectCmd = "-i '$_inputPath' -af silencedetect=noise=${_silenceThresholdDb}dB:d=${_minSilenceSec.toStringAsFixed(3)} -f null -";

    List<String> ffout = [];
    await FFmpegKit.executeAsync(silencedetectCmd, (session) async {
      final returnCode = await session.getReturnCode();
      final logs = await session.getAllLogs();
      for (var l in logs) ffout.add(l.getMessage());

      if (ReturnCode.isSuccess(returnCode)) {
        // parse logs
      } else {
        Fluttertoast.showToast(msg: 'Erro detectando silêncios');
      }
    });

    // Unfortunately ffmpeg_kit's executeAsync log capturing is limited; we'll run synchronous capture via session logs reading pattern.
    // For simplicity, run a second execution capturing output to a file.
    final detectLogPath = '$tmp/silence_log.txt';
    final detectCmd2 = "-i '$_inputPath' -af silencedetect=noise=${_silenceThresholdDb}dB:d=${_minSilenceSec.toStringAsFixed(3)} -f null - 2> '$detectLogPath'";
    // Note: ffmpeg_kit doesn't support shell redirections; instead use FFmpegKit.execute to capture logs returned by session.

    final session = await FFmpegKit.execute(silencedetectCmd);
    final logs = await session.getAllLogs();
    List<String> messages = logs.map((e) => e.getMessage()).toList();

    // Parse silence_start and silence_end from messages
    List<Map<String, double>> silenceRanges = [];
    double? currentStart;
    for (var line in messages) {
      if (line.contains('silence_start:')) {
        final idx = line.indexOf('silence_start:');
        final val = line.substring(idx + 'silence_start:'.length).trim();
        final t = double.tryParse(val.split(' ').first) ?? double.tryParse(val) ?? 0.0;
        currentStart = t;
      }
      if (line.contains('silence_end:')) {
        final idx = line.indexOf('silence_end:');
        // format: silence_end: 12.345 | silence_duration: 3.456
        final rest = line.substring(idx + 'silence_end:'.length).trim();
        final parts = rest.split('|');
        final t = double.tryParse(parts[0].trim()) ?? 0.0;
        final durPart = parts.length > 1 ? parts[1] : null;
        double dur = 0.0;
        if (durPart != null && durPart.contains('silence_duration:')) {
          final durStr = durPart.replaceAll('silence_duration:', '').trim();
          dur = double.tryParse(durStr.split(' ').first) ?? 0.0;
        }
        if (currentStart != null) {
          silenceRanges.add({'start': currentStart, 'end': t, 'dur': dur});
          currentStart = null;
        } else {
          // If start missing, compute start = end - dur
          final startComputed = t - dur;
          silenceRanges.add({'start': startComputed, 'end': t, 'dur': dur});
        }
      }
    }

    // If no silences found, just copy input->output
    if (silenceRanges.isEmpty) {
      final output = '$tmp/output_edited.mp3';
      final copyCmd = "-i '$_inputPath' -c copy '$output'";
      await FFmpegKit.execute(copyCmd);
      setState(() {
        _outputPath = output;
        _processing = false;
      });
      Fluttertoast.showToast(msg: 'Nenhum silêncio longo detectado. Exportado cópia.');
      return;
    }

    // 2) Build list of non-silent segments
    // We'll create segments from 0..firstSilence.start, silence.end..nextSilence.start, ... lastSilence.end..end
    // Then we'll concat them inserting a small generated silence file between segments.

    final segments = <Map<String, double>>[]; // {start, end}
    double cursor = 0.0;
    for (var s in silenceRanges) {
      final sStart = s['start']!;
      final sEnd = s['end']!;
      if (sStart - cursor > 0.01) {
        segments.add({'start': cursor, 'end': sStart});
      }
      cursor = sEnd;
    }

    // add tail
    // Need audio duration: get via ffprobe
    final ffprobeCmd = "-i '$_inputPath' -hide_banner -print_format json -show_format -show_streams";
    // ffmpeg_kit has FFprobeKit
    double duration = 0.0;
    try {
      final probe = await FFmpegKit.getMediaInformation('$_inputPath');
      final info = probe;
      final mi = await info.getMediaInformation();
      final map = mi.getAllProperties();
      if (map.containsKey('duration')) {
        duration = double.tryParse(map['duration'].toString()) ?? 0.0;
      }
    } catch (e) {
      // fallback: set duration to last silence end + 1
      duration = silenceRanges.last['end']! + 1.0;
    }

    if (duration - cursor > 0.01) {
      segments.add({'start': cursor, 'end': duration});
    }

    // 3) Extract each segment to a file
    final segmentFiles = <String>[];
    for (int i = 0; i < segments.length; i++) {
      final s = segments[i];
      final outSeg = '$tmp/seg_$i.mp3';
      final start = s['start']!;
      final end = s['end']!;
      final length = end - start;
      final extractCmd = "-i '$_inputPath' -ss ${start.toStringAsFixed(3)} -t ${length.toStringAsFixed(3)} -c copy '$outSeg'";
      // Sometimes copy fails for mp3 with -ss pre-input; re-encode if fails
      final rc = await FFmpegKit.execute(extractCmd);
      final rcCode = await rc.getReturnCode();
      if (!ReturnCode.isSuccess(rcCode)) {
        // try re-encode
        final reencodeCmd = "-i '$_inputPath' -ss ${start.toStringAsFixed(3)} -t ${length.toStringAsFixed(3)} -ar 44100 -ac 2 -b:a 192k '$outSeg'";
        await FFmpegKit.execute(reencodeCmd);
      }
      segmentFiles.add(outSeg);
    }

    // 4) Create short silence file (stereo, 44100 Hz)
    final silenceFile = '$tmp/short_silence.mp3';
    final silenceCmd = "-f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 -t ${_targetSilenceSec.toStringAsFixed(3)} -q:a 9 '$silenceFile'";
    await FFmpegKit.execute(silenceCmd);

    // 5) Build concat list file
    final concatListPath = '$tmp/concat_list.txt';
    final concatFile = File(concatListPath);
    final sink = concatFile.openWrite();

    for (int i = 0; i < segmentFiles.length; i++) {
      sink.writeln("file '${segmentFiles[i]}'");
      // don't add silence after last segment
      if (i != segmentFiles.length - 1) sink.writeln("file '$silenceFile'");
    }
    await sink.close();

    // 6) Concat into final output
    final finalOut = '$tmp/output_storyflow.mp3';
    final concatCmd = "-f concat -safe 0 -i '$concatListPath' -c copy '$finalOut'";
    var concatSession = await FFmpegKit.execute(concatCmd);
    var rcConcat = await concatSession.getReturnCode();
    if (!ReturnCode.isSuccess(rcConcat)) {
      // fallback: re-encode during concat
      final concatReenc = "-f concat -safe 0 -i '$concatListPath' -ar 44100 -ac 2 -b:a 192k '$finalOut'";
      await FFmpegKit.execute(concatReenc);
    }

    setState(() {
      _outputPath = finalOut;
      _processing = false;
    });

    Fluttertoast.showToast(msg: 'Processamento finalizado — arquivo pronto.');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('StoryFlow')),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('1) Selecione seu arquivo MP3', style: TextStyle(fontSize: 16)),
            SizedBox(height: 8),
            Row(children: [
              ElevatedButton(onPressed: pickFile, child: Text('Escolher arquivo')),
              SizedBox(width: 12),
              if (_inputPath != null) Expanded(child: Text('Arquivo: ${_inputPath!.split('/').last}')),
            ]),
            SizedBox(height: 16),

            Text('2) Ajustes (padrões recomendados)', style: TextStyle(fontSize: 16)),
            SizedBox(height: 8),
            Text('Threshold (dB): ${_silenceThresholdDb.toStringAsFixed(0)} dB'),
            Slider(value: _silenceThresholdDb, min: -60, max: -20, divisions: 40, onChanged: (v) => setState(() => _silenceThresholdDb = v)),
            Text('Min silence (s): ${_minSilenceSec.toStringAsFixed(2)}'),
            Slider(value: _minSilenceSec, min: 0.5, max: 5.0, divisions: 45, onChanged: (v) => setState(() => _minSilenceSec = v)),
            Text('Target silence after trim (s): ${_targetSilenceSec.toStringAsFixed(2)}'),
            Slider(value: _targetSilenceSec, min: 0.2, max: 1.5, divisions: 13, onChanged: (v) => setState(() => _targetSilenceSec = v)),

            SizedBox(height: 12),
            Row(children: [
              ElevatedButton(
                onPressed: _processing ? null : processAudio,
                child: _processing ? Row(children: [CircularProgressIndicator(), SizedBox(width:8), Text('Processando...')]) : Text('Processar e Exportar MP3'),
              ),
              SizedBox(width: 12),
              if (_outputPath != null) ElevatedButton(onPressed: () => playFile(_outputPath!), child: Text('Ouvir resultado')),
            ]),

            SizedBox(height: 16),
            if (_outputPath != null) Text('Arquivo exportado: ${_outputPath!.split('/').last}'),
            Expanded(child: Container()),
            Text('Design: tema escuro, foco na narração — interface minimalista. • Qualquer dúvida, peça para eu ajustar parâmetros.', style: TextStyle(fontSize: 12)),
          ],
        ),
      ),
    );
  }
}

/*
Build instructions (Android APK):
1) Install Flutter SDK and Android Studio.
2) Add packages to pubspec.yaml (see top comments).
3) Run: flutter pub get
4) Connect Android device or run emulator.
5) Build APK: flutter build apk --release
6) The output APK will be in build/app/outputs/flutter-apk/app-release.apk

Notes about the algorithm:
- We use FFmpeg's silencedetect to find long silences (longer than minSilenceSec at threshold silenceThresholdDb).
- We extract non-silent segments and insert a generated short silence audio between them (targetSilenceSec), then concat into a single MP3.
- This approach keeps short, natural silences untouched (because they're shorter than minSilenceSec) and removes only long, disruptive pauses.

Limitations & improvements:
- Parsing ffmpeg logs can miss edge cases on some devices. Consider using a server-side process for very large/multiple files.
- Waveform UI and preview trim visualization can be added for fine-grained control.
- For more natural results, you can apply a small crossfade (e.g., 30-50 ms) between segments to avoid pops — with ffmpeg filter across segments (more complex).
- For best fidelity, use re-encoding with consistent bitrate (we use 192k in re-encode fallback).