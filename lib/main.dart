import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart' show MethodChannel, PlatformException;

import 'package:material_ui/material_ui.dart';

import 'assessment.dart';
import 'musicxml.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    MainApp(
      pieceLibraryFuture: PieceLibrary.forApplication(),
      repositoryFuture: ScoreRepository.forApplication(),
      planRepositoryFuture: ReinforcementPlanRepository.forApplication(),
    ),
  );
}

Map<String, Object?> _rhythm(
  ImportedScore score,
  int bpm,
  List<Map<String, Object?>> events,
) {
  final measures = <int, int>{};
  for (final note in score.events) {
    if (note.isRest) continue;
    final ms = (note.onsetQuarterUnits * 60000 / (note.divisions * bpm))
        .round();
    if (ms < events.length * 100) measures[ms] = note.measure;
  }
  final times = measures.keys.toList()..sort();
  final attacks = [for (final e in events) ...(e['onsetsMs'] as List<int>)];
  if ((times.length + 1) * (attacks.length + 1) > 1000000) {
    return {'error': '节拍对齐规模超限，已保留原始起音'};
  }
  final result = RhythmAlignment.align(
    [
      for (final t in times)
        RhythmTarget(onsetMillis: t, beatLengthMillis: (60000 / bpm).round()),
    ],
    attacks,
    calibrationDelayMillis: 0,
  );
  final sections = <int, List<int>>{};
  for (final m in result.matches) {
    final measure = measures[times[m.targetIndex]]!;
    if (measure > 0) (sections[measure] ??= []).add(m.deviationMillis);
  }
  return {
    'calibrated': false,
    'matches': [
      for (final m in result.matches)
        {
          'measure': measures[times[m.targetIndex]],
          'targetMs': times[m.targetIndex],
          'rawMs': m.originalOnsetMillis,
          'deltaMs': m.deviationMillis,
        },
    ],
    'missedMs': [for (final i in result.missedTargetIndices) times[i]],
    'extraMs': result.extraOnsetMillis,
    'sections': [
      for (final s in RhythmStability.analyze(sections).sections)
        {
          'measure': s.measureNumber,
          'sd': s.populationStandardDeviationMillis,
          'slow': s.shouldPracticeSlowly,
        },
    ],
  };
}

Future<void> _history(BuildContext context) async {
  final sessions = <({int start, String mode, List<String> rows})>[];
  var skipped = 0;
  try {
    final path = await const MethodChannel('cn.qinshengyin/storage')
        .invokeMethod<String>('getApplicationFilesPath');
    if (path == null || path.isEmpty) throw StateError('目录不可用');
    for (final file in Directory(
      path,
    ).listSync(followLinks: false).whereType<File>()) {
      if (!file.path.endsWith('.pitch.json')) continue;
      try {
        final data = jsonDecode(file.readAsStringSync());
        if (data['user'] != 'local' || data['version'] != 1) continue;
        final start = data['startUs'] as int;
        final mode = data['bpm'] == null ? '自由练习' : '${data['bpm']} BPM';
        final rows = (data['events'] as List).map<String>((e) {
          final keys = (e['targets'] as List).cast<int>();
          final target = keys.isEmpty
              ? (data['bpm'] == null ? '未指定' : '休止')
              : keys.join('、');
          final cents = e['cents'] as num?;
          final measures = (e['measures'] as List?)?.cast<int>() ?? [];
          final prefix = measures.isEmpty ? '' : '第${measures.join('、')}小节 · ';
          final attacks = (e['onsetsMs'] as List?) ?? [];
          final onset = attacks.isEmpty ? '' : ' · 候选起音${attacks.join('、')} ms';
          final strength = e['strength'];
          final diff = strength?['differenceDb'];
          final detail = strength == null
              ? ''
              : strength['reliable'] != true
              ? ' · 力度低可信'
              : ' · ${strength['dbfs'].toStringAsFixed(2)} dBFS · 窗内上升${strength['riseMs']} ms${diff == null ? '' : ' · 相邻差${diff.toStringAsFixed(2)} dB'}';
          return '$prefix${e['ms'] as int} ms · 目标$target · 实测${e['key'] ?? '未判定'}${cents == null ? '' : ' · ${cents.round()}音分'}$detail$onset';
        }).toList();
        final rhythm = data['rhythm'];
        if (rhythm != null) {
          final summary = <String>[];
          if (rhythm['error'] != null) {
            summary.add(rhythm['error'] as String);
          } else {
            summary.add(
              '节拍参考 · 设备延迟未校准 · 未匹配谱音${rhythm['missedMs'].length} · 额外起音${rhythm['extraMs'].length}',
            );
            for (final s in rhythm['sections']) {
              summary.add(
                '第${s['measure']}小节 · ${s['sd'] == null ? '样本不足' : '标准差${s['sd'].toStringAsFixed(1)} ms'}${s['slow'] ? ' · 建议分段慢练' : ''}',
              );
            }
            for (final m in rhythm['matches']) {
              final delta = m['deltaMs'] as int;
              summary.add(
                '第${m['measure']}小节 · 谱面${m['targetMs']} ms · ${delta == 0
                    ? '对齐'
                    : delta < 0
                    ? '抢拍'
                    : '拖拍'}${delta.abs()} ms',
              );
            }
          }
          rows.insertAll(0, summary);
        }
        if (rows.isNotEmpty) {
          sessions.add((
            start: DateTime.fromMicrosecondsSinceEpoch(start)
                .microsecondsSinceEpoch,
            mode: mode,
            rows: rows,
          ));
        }
      } catch (_) {
        skipped++;
      }
    }
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('练习记录读取失败')));
    }
    return;
  }
  if (!context.mounted) return;
  sessions.sort((a, b) => b.start.compareTo(a.start));
  await Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (ctx) => Scaffold(
        appBar: AppBar(title: const Text('练习记录')),
        body: ListView(
          children: [
            if (skipped > 0) Text('已跳过$skipped条损坏记录'),
            if (sessions.isEmpty) const Text('暂无练习记录'),
            for (final s in sessions)
              ListTile(
                title: Text(s.mode),
                subtitle: Text(
                  '${DateTime.fromMicrosecondsSinceEpoch(s.start)} · ${s.rows.length}条明细',
                ),
                onTap: () => Navigator.push<void>(
                  ctx,
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(s.mode)),
                      body: ListView.builder(
                        itemCount: s.rows.length,
                        itemBuilder: (_, i) => ListTile(title: Text(s.rows[i])),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

class _RoomDialog extends StatefulWidget {
  final ImportedScore? score;
  final bool fromLibrary;
  const _RoomDialog(this.score, {this.fromLibrary = false});
  @override
  State<_RoomDialog> createState() => _RoomState();
}

class _RoomState extends State<_RoomDialog> {
  String room = '', message = '';
  bool busy = false;
  bool get ready => !busy && room.isNotEmpty && room.runes.length <= 40;
  Future<void> fingerprint({bool clear = false}) async {
    if (!ready) return;
    final name = room;
    setState(() {
      busy = true;
      message = '';
    });
    try {
      if (clear) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: Text('清除“$name”的本机指纹？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认清除'),
              ),
            ],
          ),
        );
        if (!mounted || confirmed != true) return;
      }
      final store = await RoomCalibration.forApplication();
      if (!mounted) return;
      final powers = store.read('local', name, 16000);
      if (powers == null) {
        message = '未找到该房间的指纹';
      } else if (clear) {
        store.clear('local', name);
        message = '已清除该房间的指纹';
      } else {
        message =
            '频带功率（由低到高）\n${powers.map((p) => p.toStringAsExponential(2)).join('  ')}';
      }
    } catch (_) {
      message = '指纹操作失败，请重试';
    } finally {
      if (mounted) {
        setState(() => busy = false);
      }
    }
  }

  static const audio = MethodChannel('cn.qinshengyin/storage');
  late bool follow = widget.fromLibrary;
  int bpm = 120;
  bool live = false;
  String target = '';
  int? get midi => int.tryParse(target, radix: 10);
  bool get invalidTarget =>
      target.isNotEmpty && (midi == null || midi! < 21 || midi! > 108);
  Future<bool>? stopping;
  Future<bool> releasePractice() async {
    try {
      await audio.invokeMethod<void>('stopPractice');
      return true;
    } catch (_) {
      return false;
    }
  }

  void stopPractice() {
    setState(() => live = false);
    stopping ??= releasePractice();
  }

  Stream<List<int>> chunks() async* {
    while (mounted && live) {
      final data = await audio.invokeListMethod<int>('readPractice');
      if (!mounted || !live) return;
      if (data == null || data.isEmpty) throw StateError('中断');
      yield data;
    }
  }

  Future<void> practice() async {
    setState(() {
      busy = true;
      message = '等待麦克风授权';
    });
    var started = false;
    final events = <Map<String, Object?>>[];
    late int session;
    var finished = false;
    try {
      final frameLimit = follow
          ? widget.score!.events.fold<int>(
              0,
              (last, e) => math.max(
                last,
                ((e.onsetQuarterUnits + e.durationQuarterUnits) *
                        6000 /
                        (bpm * e.divisions))
                    .ceil(),
              ),
            )
          : null;
      if (frameLimit == 0) {
        message = '曲谱没有可练习事件';
        return;
      }
      final store = await RoomCalibration.forApplication();
      if (!mounted) return;
      started = await audio.invokeMethod<bool>('startPractice') == true;
      if (!started) {
        message = '未授权麦克风，可重试';
        return;
      }
      if (!mounted) return;
      setState(() {
        session = DateTime.now().microsecondsSinceEpoch;
        live = true;
        message = '练习采集中';
      });
      int peak(List<int> values) =>
          values.fold<int>(0, (v, x) => math.max(v, x.abs()));
      var frames = 0, input = 0, output = 0, nextCue = 0;
      final window = <int>[], rawWindow = <int>[];
      double? previousDb;
      var previousEnergy = 0, nextAttack = 0;
      var attacks = <int>[];
      await for (final f in store.filterStream(
        'local',
        room,
        16000,
        chunks(),
      )) {
        if (!mounted || !live) break;
        input = math.max(input, peak(f.raw));
        output = math.max(output, peak(f.pcm));
        // 10毫秒帧能量跃升至少6分贝，设置50毫秒防重复间隔。
        final energy = f.pcm.fold<int>(0, (sum, x) => sum + x * x);
        if (frames >= nextAttack &&
            energy >= f.pcm.length * 256 * 256 &&
            energy > 4 * previousEnergy) {
          attacks.add(frames * 10);
          nextAttack = frames + 5;
        }
        previousEnergy = energy;
        window.addAll(f.pcm);
        rawWindow.addAll(f.raw);
        if (++frames % 10 == 0) {
          final hz = PitchComparison.yin16k(window);
          window.clear();
          final measures = <int>{};
          final keys = follow
              ? widget.score!.targetsAt(
                  frames * 10 - 50,
                  bpm,
                  measures: measures,
                )
              : null;
          if (follow && keys == null) break;
          final key = follow ? keys!.singleOrNull : midi;
          final strength = StrengthAnalysis.pcm16At16k(rawWindow);
          rawWindow.clear();
          final db = strength.loudnessDb;
          final diff = db == null || previousDb == null
              ? null
              : (db - previousDb).abs();
          previousDb = db;
          final event = <String, Object?>{
            'onsetsMs': attacks,
            'strength': {
              'dbfs': db,
              'riseMs': strength.riseTimeMillis,
              'differenceDb': diff,
              'reliable': strength.isReliable,
            },
            if (follow) 'measures': measures.toList(),
            'ms': frames * 10 - 50,
            'targets': follow ? keys : [?key],
            'hz': hz,
            'key': null,
            'cents': null,
          };
          events.add(event);
          attacks = <int>[];
          final location = measures.isEmpty ? '' : '第${measures.join('、')}小节';
          var pitch = '单音未判定';
          if (follow && key == null) {
            if (keys!.isNotEmpty) {
              pitch = '多音目标 ${keys.join('、')} · 未分音';
            } else if (hz == null) {
              pitch = '休止';
            } else {
              final detected = PitchComparison.compare(
                hz,
                hz,
              ).detectedKeyNumber;
              event['key'] = detected;
              pitch = '休止期间检测到音高 · 键号$detected';
            }
          } else if (hz != null) {
            final result = PitchComparison.compare(
              key == null ? hz : 440.0 * math.pow(2, (key - 69) / 12),
              hz,
            );
            pitch =
                '单音估计 ${hz.toStringAsFixed(1)} Hz · 键号${result.detectedKeyNumber}';
            event['key'] = result.detectedKeyNumber;
            if (key != null) {
              event['cents'] = result.cents;
              final n = result.semitoneOffset!;
              if (n != 0 && frames >= nextCue) {
                nextCue = frames + 200;
                audio
                    .invokeMethod<void>(
                      'speakCorrection',
                      '${location.isEmpty ? '这里' : location}${n < 0 ? '低' : '高'}了${n.abs()}个半音',
                    )
                    .catchError((Object error) {
                      debugPrint('语音提示不可用：$error');
                    });
              }
              final feedback = n == 0
                  ? '同键'
                  : '${n < 0 ? '低' : '高'}${n.abs()}个半音';
              pitch += '\n目标$key · $feedback · ${result.cents!.round()}音分';
            }
          }
          setState(
            () => message =
                '${f.path} · $frames帧 · 峰值$input→$output\n$location $pitch',
          );
          input = output = 0;
        }
        if (frames == frameLimit) break;
      }
      finished = true;
      message = '已停止练习采集，共$frames帧';
    } catch (_) {
      message = '练习采集中断，请重试';
    } finally {
      if (started) {
        if (!await (stopping ??= releasePractice())) {
          message = '停止失败，请退出应用';
        }
        stopping = null;
        if (finished && events.isNotEmpty) {
          try {
            final dir = await audio.invokeMethod<String>(
              'getApplicationFilesPath',
            );
            if (dir == null || dir.isEmpty) throw StateError('目录不可用');
            final path = '$dir/$session.pitch.json';
            File('$path.tmp')
              ..writeAsStringSync(
                jsonEncode({
                  'version': 1,
                  'user': 'local',
                  'startUs': session,
                  'bpm': follow ? bpm : null,
                  'events': events,
                  if (follow) 'rhythm': _rhythm(widget.score!, bpm, events),
                }),
                flush: true,
              )
              ..renameSync(path);
          } catch (_) {
            message += '，音高记录保存失败';
          }
        }
      }
      if (mounted) {
        setState(() {
          busy = false;
          live = false;
        });
      }
    }
  }

  Future<void> capture() async {
    setState(() {
      busy = true;
      message = '请保持安静，授权后采集5秒';
    });
    try {
      final pcm = await const MethodChannel('cn.qinshengyin/storage')
          .invokeListMethod<int>('captureRoom');
      if (!mounted) return;
      if (pcm == null) {
        message = '未授权麦克风，可重试';
        return;
      }
      final store = await RoomCalibration.forApplication();
      if (!mounted) return;
      store.updatePcm16(
        'local',
        room,
        16000,
        pcm,
        allowed: true,
        interrupted: false,
      );
      message = '已保存本机指纹：${store.read('local', room, 16000)!.length}个频带';
    } on StateError catch (e) {
      message = e.message.toString();
    } catch (_) {
      message = '采集或保存失败，请重试';
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: AlertDialog(
      title: const Text('房间校准'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('本机用户 · 仅保存噪声指纹，不保存录音'),
          TextField(
            key: const ValueKey('room-name'),
            enabled: !busy,
            decoration: const InputDecoration(labelText: '房间名称'),
            onChanged: (v) => setState(() {
              room = v.trim();
              message = '';
            }),
          ),
          Wrap(
            children: [
              TextButton(
                onPressed: ready ? () => fingerprint() : null,
                child: const Text('读取指纹'),
              ),
              TextButton(
                onPressed: ready ? () => fingerprint(clear: true) : null,
                child: const Text('清除指纹'),
              ),
            ],
          ),
          if (widget.score != null)
            CheckboxListTile(
              value: follow,
              title: Text('随谱练习 · $bpm BPM · ${widget.score!.title}'),
              onChanged: busy
                  ? null
                  : (v) => setState(() {
                      follow = v!;
                      message = '';
                    }),
            ),
          if (follow)
            Wrap(
              children: [
                for (final speed in [60, 90, 120])
                  TextButton(
                    onPressed: busy || bpm == speed
                        ? null
                        : () => setState(() {
                            bpm = speed;
                            message = '';
                          }),
                    child: Text('$speed BPM'),
                  ),
              ],
            ),
          if (!follow)
            TextField(
              key: const ValueKey('target-midi'),
              enabled: !busy,
              decoration: InputDecoration(
                labelText: '目标 MIDI 键号（选填）',
                errorText: invalidTarget ? '请输入21至108的整数' : null,
              ),
              onChanged: (v) => setState(() {
                target = v.trim();
                message = '';
              }),
            ),
          TextButton(
            onPressed: live
                ? stopPractice
                : ready && (follow || !invalidTarget)
                ? practice
                : null,
            child: Text(live ? '停止练习采集' : '开始练习采集'),
          ),
          Text(message),
        ],
      ),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        TextButton(
          onPressed: ready ? capture : null,
          child: const Text('开始采集'),
        ),
      ],
    ),
  );
}

class MainApp extends StatefulWidget {
  const MainApp({
    super.key,
    this.repository,
    this.repositoryFuture,
    this.planRepositoryFuture,
    this.initialRecord,
    this.practiceAttempts = const [],
    this.pieceLibraryFuture,
    this.pieceLibrary,
    this.saveLibrary,
  });

  final ScoreRepository? repository;
  final Future<ScoreRepository>? repositoryFuture;
  final Future<ReinforcementPlanRepository>? planRepositoryFuture;
  final ScoreRecord? initialRecord;
  final List<PracticeAttempt> practiceAttempts;
  final Future<PieceLibrary>? pieceLibraryFuture;
  final PieceLibrary? pieceLibrary;
  final Future<void> Function(PieceLibrary)? saveLibrary;

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  ScoreRepository? _repository;
  ReinforcementPlanRepository? _planRepository;
  ScoreRecord? _record;
  ImportedScore? _importedScore;
  String? _musicXmlMessage;
  bool _loading = false;
  int _startMeasure = 1;
  int _endMeasure = 16;
  ReinforcementPlan? _reinforcementPlan;
  bool _showReinforcement = false;
  bool _showLibrary = false;
  int? _selectedLevel;
  late PieceLibrary _library;
  String? _libraryMessage;

  @override
  void initState() {
    super.initState();
    _library = widget.pieceLibrary ?? PieceLibrary([]);
    if (widget.pieceLibraryFuture != null) {
      _libraryMessage = '正在加载曲库';
      widget.pieceLibraryFuture!.then(
        (value) {
          if (mounted) {
            setState(() {
              _library = value;
              _libraryMessage = null;
            });
          }
        },
        onError: (Object error) {
          if (mounted) setState(() => _libraryMessage = '曲库读取失败，请检查本地目录');
        },
      );
    }
    _repository = widget.repository;
    if (widget.planRepositoryFuture == null) {
      _planRepository = ReinforcementPlanRepository();
    }
    _record = widget.initialRecord;
    if (_repository == null && widget.repositoryFuture != null) {
      _loading = true;
      widget.repositoryFuture!.then((repository) {
        if (!mounted) return;
        setState(() {
          _repository = repository;
          _record = repository.readLatest();
          _restorePlan();
          _loading = false;
        });
      });
    }
    if (widget.planRepositoryFuture != null) {
      widget.planRepositoryFuture!.then((repository) {
        if (!mounted) return;
        setState(() {
          _planRepository = repository;
          _restorePlan();
        });
      });
    }
    _repository ??= ScoreRepository();
    if (!_loading && widget.initialRecord == null) {
      _record = _repository!.readLatest();
    }
  }

  void _restorePlan() {
    if (_record == null || _planRepository == null) return;
    final plan = _planRepository?.read(_record!.scoreVersion);
    _reinforcementPlan = plan;
    _startMeasure = plan?.startMeasure ?? 1;
    _endMeasure = plan?.endMeasure ?? 16;
  }

  void _addPiece(BuildContext ctx) {
    final fields = {
      for (final name in ['编号', '级别', '版本', '来源与许可', 'MusicXML']) name: '',
    };
    String? error;
    var busy = false;
    final xmlController = TextEditingController();
    showDialog<void>(
      context: ctx,
      barrierDismissible: false,
      builder: (dialog) => StatefulBuilder(
        builder: (context, update) {
          Future<void> submit() async {
            if (busy) return;
            update(() {
              busy = true;
              error = null;
            });
            try {
              final xml = fields['MusicXML']!;
              final score = MusicXmlImporter.parse(xml);
              final level = int.tryParse(fields['级别']!) ?? 0;
              final piece = LibraryPiece(
                id: fields['编号']!,
                title: score.title,
                level: level,
                version: fields['版本']!,
                source: fields['来源与许可']!,
                musicXml: xml,
              );
              final next = _library.adding(piece);
              await (widget.saveLibrary?.call(next) ?? next.saveLocal());
              if (mounted) {
                setState(() {
                  _library = next;
                  _selectedLevel = level;
                });
              }
              if (dialog.mounted) Navigator.pop(dialog);
              return;
            } on FormatException catch (e) {
              error = '谱面错误：${e.message}';
            } on ArgumentError catch (e) {
              error = e.message.toString();
            } catch (_) {
              error = '保存失败，请检查本机存储';
            }
            if (context.mounted) update(() => busy = false);
          }

          return PopScope(
            canPop: !busy,
            child: AlertDialog(
              title: const Text('加入本地曲库'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('仅导入您有权使用的谱面。'),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () async {
                              update(() {
                                busy = true;
                                error = null;
                              });
                              try {
                                final text = await const MethodChannel(
                                  'cn.qinshengyin/storage',
                                ).invokeMethod<String>('pickMusicXml');
                                if (context.mounted && text != null) {
                                  fields['MusicXML'] = text;
                                  xmlController.text = text;
                                }
                              } on PlatformException catch (e) {
                                error = e.message ?? '读取失败';
                              } catch (_) {
                                error = '当前平台不支持文件选择，请粘贴谱面';
                              } finally {
                                if (context.mounted) update(() => busy = false);
                              }
                            },
                      child: const Text('选择文件'),
                    ),
                    for (final name in fields.keys)
                      TextField(
                        key: ValueKey(name),
                        controller: name == 'MusicXML' ? xmlController : null,
                        enabled: !busy,
                        decoration: InputDecoration(labelText: name),
                        onChanged: (text) => fields[name] = text.trim(),
                      ),
                  ],
                ),
              ),
              actions: [
                if (error != null) Text(error!),
                TextButton(
                  onPressed: busy ? null : () => Navigator.pop(dialog),
                  child: const Text('取消'),
                ),
                TextButton(
                  onPressed: busy ? null : submit,
                  child: const Text('保存到本机'),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  void _save() {
    final record = _record;
    if (record == null) return;
    _repository!.save(record);
  }

  void _read() {
    final record = _record;
    if (record == null) return;
    setState(() {
      _record = _repository!.read(record.sessionId);
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(
          title: Text(
            _showLibrary
                ? '琴声引｜分级曲库'
                : _showReinforcement
                ? '琴声引｜强化清单'
                : '琴声引｜评分结果',
          ),
          leading: _showReinforcement || _showLibrary
              ? IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => setState(() {
                    _showReinforcement = false;
                    _showLibrary = false;
                  }),
                )
              : null,
          bottom:
              _showReinforcement || (_showLibrary && _libraryMessage != null)
              ? null
              : PreferredSize(
                  preferredSize: const Size.fromHeight(48),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (!_showLibrary)
                          Builder(
                            builder: (ctx) => TextButton(
                              onPressed: () => _history(ctx),
                              child: const Text('练习记录'),
                            ),
                          ),
                        if (!_showLibrary)
                          Builder(
                            builder: (ctx) => TextButton(
                              onPressed: () => showDialog<void>(
                                context: ctx,
                                barrierDismissible: false,
                                builder: (_) => _RoomDialog(_importedScore),
                              ),
                              child: const Text('房间校准'),
                            ),
                          ),
                        if (_showLibrary && _libraryMessage == null)
                          Builder(
                            builder: (ctx) => TextButton(
                              onPressed: () => _addPiece(ctx),
                              child: const Text('加入曲谱'),
                            ),
                          ),
                        if (!_showLibrary && !_showReinforcement)
                          TextButton(
                            onPressed: () =>
                                setState(() => _showLibrary = true),
                            child: const Text('分级曲库'),
                          ),
                        if (!_showLibrary &&
                            !_showReinforcement &&
                            !_loading &&
                            _planRepository != null &&
                            _record != null)
                          TextButton(
                            onPressed: () =>
                                setState(() => _showReinforcement = true),
                            child: const Text('强化清单'),
                          ),
                      ],
                    ),
                  ),
                ),
        ),
        body: Material(
          child: _showLibrary
              ? _libraryMessage != null
                    ? Center(child: Text(_libraryMessage!))
                    : _LibraryScreen(
                        library: _library,
                        selectedLevel: _selectedLevel,
                        onLevelChanged: (level) =>
                            setState(() => _selectedLevel = level),
                      )
              : _loading
              ? const Center(child: Text('正在加载评分记录'))
              : _record == null
              ? const Center(child: Text('暂无评分记录'))
              : _showReinforcement
              ? _ReinforcementScreen(
                  attempts: widget.practiceAttempts,
                  scoreVersion: _record!.scoreVersion,
                  plan: _reinforcementPlan,
                  startMeasure: _startMeasure,
                  endMeasure: _endMeasure,
                  onRangeChanged: (start, end) => setState(() {
                    _startMeasure = start;
                    _endMeasure = end;
                  }),
                  onGeneratePlan: () {
                    final plan = ReinforcementPlan.fromAttempts(
                      widget.practiceAttempts,
                      scoreVersion: _record!.scoreVersion,
                      startMeasure: _startMeasure,
                      endMeasure: _endMeasure,
                    );
                    _planRepository!.save(plan);
                    setState(() => _reinforcementPlan = plan);
                  },
                )
              : _ScoreResult(
                  record: _record!,
                  repository: _repository!,
                  onShowReinforcement: () =>
                      setState(() => _showReinforcement = true),
                  onSave: _save,
                  onRead: _read,
                  importedScore: _importedScore,
                  musicXmlMessage: _musicXmlMessage,
                  onImportMusicXml: (source) {
                    try {
                      final score = MusicXmlImporter.parse(source);
                      setState(() {
                        _importedScore = score;
                        _musicXmlMessage = '导入成功：${score.title}';
                      });
                    } on FormatException catch (error) {
                      setState(() {
                        _importedScore = null;
                        _musicXmlMessage = '导入失败：${error.message}';
                      });
                    }
                  },
                ),
        ),
      ),
    );
  }
}

class _LibraryScreen extends StatelessWidget {
  const _LibraryScreen({
    required this.library,
    required this.selectedLevel,
    required this.onLevelChanged,
  });

  final PieceLibrary library;
  final int? selectedLevel;
  final ValueChanged<int> onLevelChanged;

  @override
  Widget build(BuildContext context) {
    final levels = library.levels;
    final level = selectedLevel ?? (levels.isEmpty ? null : levels.first);
    final pieces = level == null
        ? const <LibraryPiece>[]
        : library.byLevel(level);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('分级曲库', style: TextStyle(fontSize: 20)),
        if (levels.isNotEmpty)
          DropdownButton<int>(
            key: const ValueKey('library-level'),
            value: level,
            items: levels
                .map(
                  (value) =>
                      DropdownMenuItem(value: value, child: Text('第$value级')),
                )
                .toList(),
            onChanged: (value) {
              if (value != null) onLevelChanged(value);
            },
          ),
        if (pieces.isEmpty) const Text('该级别暂无曲目'),
        ...pieces.map(
          (piece) => ListTile(
            title: Text(piece.title),
            subtitle: Text('版本：${piece.version}\n来源与许可：${piece.source}'),
            onTap: piece.musicXml == null
                ? null
                : () {
                    Widget content;
                    ImportedScore? selected;
                    try {
                      final score = MusicXmlImporter.parse(piece.musicXml!);
                      selected = score;
                      content = SizedBox(
                        width: 360,
                        height: 300,
                        child: ListView.builder(
                          itemCount: score.events.length,
                          itemBuilder: (_, index) {
                            final event = score.events[index];
                            final note = event.isRest
                                ? '休止'
                                : '键号${event.keyNumber}';
                            return Text(
                              '第${event.measure}小节｜$note｜${event.partId}\n起点${event.onsetQuarterUnits}，时值${event.durationQuarterUnits}，每拍单位${event.divisions}',
                            );
                          },
                        ),
                      );
                    } on FormatException catch (error) {
                      content = Text('打开失败：${error.message}');
                    }
                    showDialog<void>(
                      context: context,
                      builder: (dialog) => AlertDialog(
                        title: Text(
                          '${piece.title} ${piece.version}\n来源：${piece.source}',
                        ),
                        content: content,
                        actions: [
                          if (selected != null)
                            TextButton(
                              onPressed: () {
                                Navigator.pop(dialog);
                                showDialog<void>(
                                  context: context,
                                  barrierDismissible: false,
                                  builder: (_) =>
                                      _RoomDialog(selected, fromLibrary: true),
                                );
                              },
                              child: const Text('用此谱练习'),
                            ),
                          TextButton(
                            onPressed: () => Navigator.pop(dialog),
                            child: const Text('关闭'),
                          ),
                        ],
                      ),
                    );
                  },
            isThreeLine: true,
            trailing: piece.musicXml == null
                ? const Text('暂无谱面文件')
                : const Text('谱面可用'),
          ),
        ),
      ],
    );
  }
}

class _ReinforcementScreen extends StatelessWidget {
  const _ReinforcementScreen({
    required this.attempts,
    required this.scoreVersion,
    required this.plan,
    required this.startMeasure,
    required this.endMeasure,
    required this.onRangeChanged,
    required this.onGeneratePlan,
  });

  final List<PracticeAttempt> attempts;
  final String scoreVersion;
  final ReinforcementPlan? plan;
  final int startMeasure;
  final int endMeasure;
  final void Function(int start, int end) onRangeChanged;
  final VoidCallback onGeneratePlan;

  bool get preservePlan =>
      (plan?.items.isNotEmpty ?? false) &&
      !attempts.any((attempt) => attempt.scoreVersion == scoreVersion);

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('强化练习计划', style: TextStyle(fontSize: 20)),
        Row(
          children: [
            Expanded(
              child: TextFormField(
                key: const ValueKey('reinforcement-start-measure'),
                initialValue: startMeasure.toString(),
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '循环起始小节'),
                onChanged: (value) {
                  final parsed = int.tryParse(value);
                  if (parsed != null && parsed > 0) {
                    onRangeChanged(parsed, endMeasure);
                  }
                },
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextFormField(
                key: const ValueKey('reinforcement-end-measure'),
                initialValue: endMeasure.toString(),
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '循环结束小节'),
                onChanged: (value) {
                  final parsed = int.tryParse(value);
                  if (parsed != null && parsed > 0) {
                    onRangeChanged(startMeasure, parsed);
                  }
                },
              ),
            ),
          ],
        ),
        ElevatedButton(
          onPressed: startMeasure <= endMeasure && !preservePlan
              ? onGeneratePlan
              : null,
          child: const Text('生成强化清单'),
        ),
        if (preservePlan) const Text('暂无可用练习明细，已保留原清单'),
        if (startMeasure > endMeasure) const Text('起始小节不能晚于结束小节'),
        if (plan != null) ...[
          Text('第${plan!.startMeasure}—${plan!.endMeasure}小节循环'),
          ...plan!.items.map(
            (item) => ListTile(
              title: Text(
                '第${item.startMeasure}—${item.endMeasure}小节｜${item.scaleTag}｜${item.rhythmTag}｜${(item.errorRate * 100).toStringAsFixed(1)}%（${item.errorCount}/${item.attemptCount}次）',
              ),
            ),
          ),
          if (plan!.items.isEmpty) const Text('该区间暂无至少两次练习记录'),
        ],
      ],
    );
  }
}

class _GrowthArchive extends StatefulWidget {
  const _GrowthArchive({required this.semesters, required this.records});

  final List<String> semesters;
  final List<ScoreRecord> records;

  @override
  State<_GrowthArchive> createState() => _GrowthArchiveState();
}

class _GrowthArchiveState extends State<_GrowthArchive> {
  String? _semester;

  @override
  Widget build(BuildContext context) {
    const labels = ['正确性', '节奏', '流畅性', '配对率', '强弱对照'];
    final semester = _semester ?? widget.semesters.last;
    final report = GrowthReport.fromRecords(
      semester,
      widget.records,
      (record) => record.semester,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          title: const Text('学期'),
          trailing: DropdownButton<String>(
            value: semester,
            items: widget.semesters
                .map(
                  (value) => DropdownMenuItem(value: value, child: Text(value)),
                )
                .toList(),
            onChanged: (value) => setState(() => _semester = value),
          ),
        ),
        Text('练习次数：${report.sessionCount}'),
        ...List<Widget>.generate(5, (index) {
          final mean = report.dimensionMeans[index];
          final count = report.dimensionSampleCounts[index];
          return ListTile(
            dense: true,
            title: Text(
              mean == null
                  ? '${labels[index]}均值：暂无数据（0次）'
                  : '${labels[index]}均值：${mean.toStringAsFixed(1)}（$count次）',
            ),
          );
        }),
        const Text('五维能力雷达图'),
        SizedBox(
          height: 240,
          child: CustomPaint(
            key: const ValueKey('growth-radar-chart'),
            painter: _RadarPainter(report.dimensionMeans),
            child: const SizedBox.expand(),
          ),
        ),
        const Text('总分趋势图（按练习时间）'),
        SizedBox(
          height: 180,
          child: CustomPaint(
            key: const ValueKey('growth-trend-chart'),
            painter: _TrendPainter(report.recordsByTime),
            child: const SizedBox.expand(),
          ),
        ),
        if (report.sessionCount == 0) const Text('当前学期暂无可绘制数据'),
      ],
    );
  }
}

class _RadarPainter extends CustomPainter {
  _RadarPainter(this.values);

  final List<double?> values;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) * 0.34;
    final grid = Paint()
      ..color = Colors.grey
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final axes = Path();
    for (var i = 0; i < 5; i++) {
      final point = _point(center, radius, i);
      axes.moveTo(center.dx, center.dy);
      axes.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(axes, grid);
    for (var level = 1; level <= 4; level++) {
      final path = Path();
      for (var i = 0; i < 5; i++) {
        final point = _point(center, radius * level / 4, i);
        if (i == 0) {
          path.moveTo(point.dx, point.dy);
        } else {
          path.lineTo(point.dx, point.dy);
        }
      }
      path.close();
      canvas.drawPath(path, grid);
    }
    if (values.length != 5 || values.any((value) => value == null)) return;
    final polygon = Path();
    for (var i = 0; i < 5; i++) {
      final point = _point(center, radius * values[i]! / 100, i);
      if (i == 0) {
        polygon.moveTo(point.dx, point.dy);
      } else {
        polygon.lineTo(point.dx, point.dy);
      }
    }
    polygon.close();
    canvas.drawPath(
      polygon,
      Paint()
        ..color = Colors.blue.withValues(alpha: 0.25)
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      polygon,
      Paint()
        ..color = Colors.blue
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  Offset _point(Offset center, double radius, int index) {
    final angle = -math.pi / 2 + index * 2 * math.pi / 5;
    return Offset(
      center.dx + radius * math.cos(angle),
      center.dy + radius * math.sin(angle),
    );
  }

  @override
  bool shouldRepaint(covariant _RadarPainter oldDelegate) =>
      oldDelegate.values != values;
}

class _TrendPainter extends CustomPainter {
  _TrendPainter(this.records);

  final List<ScoreRecord> records;

  @override
  void paint(Canvas canvas, Size size) {
    final points = records
        .where((record) => record.total != null)
        .map((record) => record.total!)
        .toList();
    if (points.isEmpty) return;
    final left = size.width * 0.08;
    final right = size.width * 0.95;
    final top = size.height * 0.1;
    final bottom = size.height * 0.85;
    final axis = Paint()
      ..color = Colors.grey
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawLine(Offset(left, bottom), Offset(right, bottom), axis);
    canvas.drawLine(Offset(left, top), Offset(left, bottom), axis);
    final line = Path();
    for (var i = 0; i < points.length; i++) {
      final x = points.length == 1
          ? (left + right) / 2
          : left + (right - left) * i / (points.length - 1);
      final y = bottom - (bottom - top) * points[i] / 100;
      if (i == 0) {
        line.moveTo(x, y);
      } else {
        line.lineTo(x, y);
      }
      canvas.drawCircle(Offset(x, y), 4, Paint()..color = Colors.blue);
    }
    canvas.drawPath(
      line,
      Paint()
        ..color = Colors.blue
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(covariant _TrendPainter oldDelegate) =>
      oldDelegate.records != records;
}

class _MusicXmlImportPanel extends StatefulWidget {
  const _MusicXmlImportPanel({
    required this.importedScore,
    required this.message,
    required this.onImport,
  });

  final ImportedScore? importedScore;
  final String? message;
  final ValueChanged<String> onImport;

  @override
  State<_MusicXmlImportPanel> createState() => _MusicXmlImportPanelState();
}

class _MusicXmlImportPanelState extends State<_MusicXmlImportPanel> {
  final _sourceController = TextEditingController();

  @override
  void dispose() {
    _sourceController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final score = widget.importedScore;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('MusicXML 曲谱导入', style: TextStyle(fontSize: 18)),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('musicxml-source'),
              controller: _sourceController,
              minLines: 3,
              maxLines: 6,
              decoration: const InputDecoration(
                labelText: '粘贴 score-partwise XML',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            ElevatedButton(
              key: const ValueKey('musicxml-import'),
              onPressed: () => widget.onImport(_sourceController.text),
              child: const Text('导入并预览'),
            ),
            if (widget.message != null) ...[
              const SizedBox(height: 8),
              Text(widget.message!, key: const ValueKey('musicxml-message')),
            ],
            if (score != null) ...[
              const SizedBox(height: 8),
              Text('曲名：${score.title}'),
              Text('声部：${score.parts.values.join('、')}'),
              Text('事件数：${score.events.length}'),
              if (score.events.isNotEmpty)
                Text(
                  '首个事件：第${score.events.first.measure}小节，起点${score.events.first.onsetQuarterUnits}，时值${score.events.first.durationQuarterUnits}',
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ScoreResult extends StatelessWidget {
  const _ScoreResult({
    required this.record,
    required this.repository,
    required this.onShowReinforcement,
    required this.onSave,
    required this.onRead,
    required this.importedScore,
    required this.musicXmlMessage,
    required this.onImportMusicXml,
  });

  final ScoreRecord record;
  final ScoreRepository repository;
  final VoidCallback onShowReinforcement;
  final VoidCallback onSave;
  final VoidCallback onRead;
  final ImportedScore? importedScore;
  final String? musicXmlMessage;
  final ValueChanged<String> onImportMusicXml;

  @override
  Widget build(BuildContext context) {
    const labels = ['正确性', '节奏', '流畅性', '配对率', '强弱对照'];
    final semesters =
        repository.allRecords.map((record) => record.semester).toSet().toList()
          ..sort();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('成长档案', style: TextStyle(fontSize: 20)),
        if (semesters.isEmpty)
          const ListTile(title: Text('学期数据尚未配置'))
        else
          _GrowthArchive(semesters: semesters, records: repository.allRecords),
        Text('规则版本：${record.scoreVersion}'),
        const SizedBox(height: 12),
        ...List<Widget>.generate(5, (index) {
          final value = record.values[index];
          return ListTile(
            title: Text(labels[index]),
            trailing: Text(value == null ? '未完成' : value.toString()),
          );
        }),
        _MusicXmlImportPanel(
          importedScore: importedScore,
          message: musicXmlMessage,
          onImport: onImportMusicXml,
        ),
        const Divider(),
        ListTile(
          title: const Text('总分'),
          trailing: Text(
            record.total == null ? '未完成' : record.total!.toStringAsFixed(1),
          ),
        ),
        Row(
          children: [
            Expanded(
              child: ElevatedButton(
                onPressed: onSave,
                child: const Text('保存评分'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton(
                onPressed: onRead,
                child: const Text('读取评分'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
