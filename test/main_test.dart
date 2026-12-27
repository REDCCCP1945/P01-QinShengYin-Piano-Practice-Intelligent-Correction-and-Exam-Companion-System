import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart' show MethodChannel;

import 'package:flutter/foundation.dart' show ValueKey;
import 'package:material_ui/material_ui.dart'
    show DropdownButton, Icons, ListView, SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:qinshengyin/assessment.dart';
import 'package:qinshengyin/main.dart';
import 'package:qinshengyin/musicxml.dart';

import 'package:flutter/rendering.dart' show RenderParagraph, Size;

void main() {
  test('和弦共用起点且不推迟后音', () {
    final score = MusicXmlImporter.parse(
      '<score-partwise><part-list><score-part id="P1"><part-name>琴</part-name></score-part></part-list><part id="P1"><measure number="1"><note><pitch><step>C</step><octave>4</octave></pitch><duration>1</duration></note><note><chord/><pitch><step>E</step><octave>4</octave></pitch><duration>1</duration></note><note><chord/><pitch><step>G</step><octave>4</octave></pitch><duration>1</duration></note><note><rest/><duration>1</duration></note></measure></part></score-partwise>',
    );
    expect(score.targetsAt(0, 120), unorderedEquals([60, 64, 67]));
    expect(score.targetsAt(500, 120), isEmpty);
    expect(score.targetsAt(1000, 120), isNull);
  });
  test('跨小节分辨率变化保持绝对拍位', () {
    final score = MusicXmlImporter.parse(
      '<score-partwise><part-list><score-part id="P1"><part-name>琴</part-name></score-part></part-list><part id="P1"><measure number="1"><attributes><divisions>2</divisions></attributes><note><rest/><duration>1</duration></note></measure><measure number="2"><attributes><divisions>3</divisions></attributes><note><pitch><step>A</step><octave>4</octave></pitch><duration>3</duration></note></measure></part></score-partwise>',
    );
    expect(score.targetsAt(249, 120), isEmpty);
    expect(score.targetsAt(250, 120), [69]);
    expect(score.targetsAt(749, 120), [69]);
    expect(score.targetsAt(750, 120), isNull);
  });
  test('随谱目标按时值切换并区分休止与结束', () {
    final score = MusicXmlImporter.parse(
      '<score-partwise><part-list><score-part id="P1"><part-name>琴</part-name></score-part></part-list><part id="P1"><measure number="1"><attributes><divisions>2</divisions></attributes><note><pitch><step>A</step><octave>4</octave></pitch><duration>1</duration></note><note><rest/><duration>1</duration></note><note><pitch><step>B</step><octave>4</octave></pitch><duration>2</duration></note></measure></part></score-partwise>',
    );
    expect(score.targetsAt(249, 120), [69]);
    expect(score.targetsAt(250, 120), isEmpty);
    expect(score.targetsAt(500, 120), [71]);
    expect(score.targetsAt(1000, 120), isNull);
  });
  testWidgets('读取并清除指定房间指纹', (t) async {
    final d = Directory.systemTemp.createTempSync();
    addTearDown(() => d.deleteSync(recursive: true));
    const channel = MethodChannel('cn.qinshengyin/storage');
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(channel, (c) async {
      expect(c.method, 'getApplicationFilesPath');
      return d.path;
    });
    addTearDown(() => m.setMockMethodCallHandler(channel, null));
    final store = await RoomCalibration.forApplication();
    for (final r in ['A', 'B']) {
      store.update(
        'local',
        r,
        16000,
        [List.filled(8, 0.25)],
        80000,
        allowed: true,
        clipped: false,
        interrupted: false,
      );
    }
    await t.pumpWidget(MainApp(repository: ScoreRepository()));
    await t.tap(find.text('房间校准'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('room-name')), 'A');
    await t.pump();
    for (final label in ['读取指纹', '清除指纹', '确认清除']) {
      await t.tap(find.text(label));
      await t.pumpAndSettle();
      if (label == '读取指纹') {
        expect(find.textContaining('2.50e-1'), findsOneWidget);
      }
    }
    expect(find.textContaining('2.50e-1'), findsNothing);
    await t.tap(find.text('读取指纹'));
    await t.pumpAndSettle();
    expect(find.text('未找到该房间的指纹'), findsOneWidget);
    final after = await RoomCalibration.forApplication();
    expect(after.read('local', 'A', 16000), isNull);
    expect(after.read('local', 'B', 16000), isNotNull);
  });
  testWidgets('目标70实测69提示低一个半音', (t) async {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    const ch = MethodChannel('cn.qinshengyin/storage');
    final m = t.binding.defaultBinaryMessenger;
    final next = Completer<List<int>?>();
    var reads = 0;
    final cues = <Object?>[];
    m.setMockMethodCallHandler(ch, (c) async {
      if (c.method == 'speakCorrection') cues.add(c.arguments);
      if (c.method == 'getApplicationFilesPath') return dir.path;
      if (c.method == 'startPractice') return true;
      if (c.method == 'readPractice') {
        if (reads++ == 0) {
          return List.generate(
            1600,
            (i) => (10000 * sin(2 * pi * 440 * i / 16000)).round(),
          );
        }
        return next.future;
      }
      return null;
    });
    addTearDown(() => m.setMockMethodCallHandler(ch, null));
    await t.pumpWidget(MainApp(repository: ScoreRepository()));
    await t.tap(find.text('房间校准'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('room-name')), 'A');
    await t.enterText(find.byKey(const ValueKey('target-midi')), '70');
    await t.pump();
    await t.tap(find.text('开始练习采集'));
    await t.pumpAndSettle();
    expect(find.textContaining('目标70 · 低1个半音 · -100音分'), findsOneWidget);
    expect(cues, ['这里低了1个半音']);
    await t.tap(find.text('停止练习采集'));
    next.complete(null);
    await t.pumpAndSettle();
    final files = dir.listSync().whereType<File>().where(
      (f) => f.path.endsWith('.pitch.json'),
    );
    expect(files, hasLength(1));
    final event = jsonDecode(files.single.readAsStringSync())['events'].single;
    expect(event['strength']?['dbfs'], closeTo(-13.32, 0.02));
    expect(event['onsetsMs'], [0]);
    expect(event['ms'], 50);
    expect(event['targets'], [70]);
    expect(event['key'], 69);
    expect(event['cents'], closeTo(-100, 1));
    expect(
      event.keys,
      unorderedEquals([
        'ms',
        'targets',
        'key',
        'hz',
        'cents',
        'strength',
        'onsetsMs',
      ]),
    );
    File('${dir.path}/1.pitch.json').writeAsStringSync('{');
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpWidget(MainApp(repository: ScoreRepository()));
    await t.tap(find.text('练习记录'));
    await t.pumpAndSettle();
    await t.tap(find.textContaining('自由练习'));
    await t.pumpAndSettle();
    expect(find.textContaining('候选起音0 ms'), findsOneWidget);
    expect(find.textContaining('-13.32 dBFS'), findsOneWidget);
    expect(find.textContaining('50 ms · 目标70 · 实测69 · -100音分'), findsOneWidget);
  });
  testWidgets('连续练习采集按块谱减并停止释放', (tester) async {
    final dir = Directory.systemTemp.createTempSync('capture');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = RoomCalibration.file(
      File('${dir.path}/room-fingerprints-v1.json'),
    );
    store.update(
      'local',
      '琴房',
      16000,
      [List.filled(8, 0.01)],
      80000,
      allowed: true,
      clipped: false,
      interrupted: false,
    );
    const channel = MethodChannel('cn.qinshengyin/storage');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var stopped = false, reads = 0;
    final pending = Completer<List<int>?>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getApplicationFilesPath') return dir.path;
      if (call.method == 'startPractice') return true;
      if (call.method == 'readPractice') {
        if (reads++ == 0) return List<int>.filled(1600, 100);
        return pending.future;
      }
      if (call.method == 'stopPractice') {
        stopped = true;
        return null;
      }
      fail('unexpected method ${call.method}');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MainApp(repository: ScoreRepository()));
    await tester.tap(find.text('房间校准'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('room-name')), '琴房');
    await tester.pump();
    await tester.tap(find.text('开始练习采集'));
    await tester.pumpAndSettle();
    expect(find.textContaining('房间谱减 · 10帧 · 峰值100→0'), findsOneWidget);
    expect(find.textContaining('单音未判定'), findsOneWidget);
    await tester.tap(find.text('停止练习采集'));
    await tester.pump();
    expect(stopped, isTrue, reason: '不得等待下一块录音才请求释放');
    pending.complete(null);
    await tester.pumpAndSettle();
    expect(stopped, isTrue);
    final file = dir.listSync().whereType<File>().singleWhere(
      (f) => f.path.endsWith('.pitch.json'),
    );
    final strength = jsonDecode(
      file.readAsStringSync(),
    )['events'].single['strength'];
    expect(strength['dbfs'], closeTo(-50.31, 0.01));
    expect(find.text('开始练习采集'), findsOneWidget);
  });
  testWidgets('房间校准拒权后允许重试', (tester) async {
    const channel = MethodChannel('cn.qinshengyin/storage');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'captureRoom');
      calls++;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MainApp(repository: ScoreRepository()));
    await tester.tap(find.text('房间校准'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('room-name')), '琴房');
    await tester.pump();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('开始采集'));
      await tester.pumpAndSettle();
      expect(find.text('未授权麦克风，可重试'), findsOneWidget);
    }
    expect(calls, 2);
  });
  testWidgets('无练习明细时不得清空文件中的强化条目', (tester) async {
    final dir = Directory.systemTemp.createTempSync('plan');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/plan.json');
    final attempts = List.generate(
      2,
      (i) => PracticeAttempt(
        scoreVersion: 'v1',
        startMeasure: 8,
        endMeasure: 9,
        scaleTag: '音阶',
        rhythmTag: '附点',
        hasError: i == 0,
      ),
    );
    ReinforcementPlanRepository.file(file).save(
      ReinforcementPlan.fromAttempts(
        attempts,
        scoreVersion: 'v1',
        startMeasure: 8,
        endMeasure: 13,
      ),
    );
    final before = file.readAsStringSync();
    await tester.pumpWidget(
      MainApp(
        repository: ScoreRepository(),
        initialRecord: ScoreRecord(
          sessionId: 's',
          scoreVersion: 'v1',
          recordedAtUtcMillis: 1000,
          values: [60, 60, 60, 60, 60],
          total: 60,
        ),
        planRepositoryFuture: Future.value(
          ReinforcementPlanRepository.file(file),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('强化清单'));
    await tester.pumpAndSettle();
    expect(find.textContaining('50.0%'), findsOneWidget);
    await tester.tap(find.text('生成强化清单'));
    await tester.pumpAndSettle();
    expect(file.readAsStringSync(), before);
    expect(find.textContaining('50.0%'), findsOneWidget);
    expect(find.text('暂无可用练习明细，已保留原清单'), findsOneWidget);
  });
  for (final first in [true, false]) {
    testWidgets('异步恢复强化区间 清单优先=$first', (tester) async {
      final scores = Completer<ScoreRepository>();
      final plans = Completer<ReinforcementPlanRepository>();
      final s = ScoreRepository()
        ..save(
          ScoreRecord(
            sessionId: 'x',
            scoreVersion: 'v1',
            recordedAtUtcMillis: 1000,
            values: [60, 60, 60, 60, 60],
            total: 60,
          ),
        );
      final p = ReinforcementPlanRepository()
        ..save(
          ReinforcementPlan.fromAttempts(
            [],
            scoreVersion: 'v1',
            startMeasure: 8,
            endMeasure: 13,
          ),
        );
      await tester.pumpWidget(
        MainApp(
          repositoryFuture: scores.future,
          planRepositoryFuture: plans.future,
        ),
      );
      if (first) {
        plans.complete(p);
      } else {
        scores.complete(s);
      }
      await tester.pumpAndSettle();
      expect(find.text('强化清单'), findsNothing);
      if (first) {
        scores.complete(s);
      } else {
        plans.complete(p);
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('强化清单'));
      await tester.pumpAndSettle();
      expect(find.text('第8—13小节循环'), findsOneWidget);
      await tester.tap(find.text('生成强化清单'));
      await tester.pumpAndSettle();
      expect(p.read('v1')!.startMeasure, 8);
      expect(p.read('v1')!.endMeasure, 13);
    });
  }
  testWidgets('窄屏三个页面标题完整显示', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MainApp(
        repository: ScoreRepository(),
        initialRecord: ScoreRecord(
          sessionId: 'small',
          recordedAtUtcMillis: 1000,
          scoreVersion: 'v1',
          values: [60, 60, 60, 60, 60],
          total: 60,
        ),
      ),
    );
    for (final name in ['评分结果', '分级曲库', '强化清单']) {
      if (name != '评分结果') {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
      }
      expect(
        tester
            .renderObject<RenderParagraph>(find.text('琴声引｜$name'))
            .didExceedMaxLines,
        isFalse,
        reason: name,
      );
      if (name == '分级曲库') {
        await tester.tap(find.byIcon(Icons.arrow_back));
        await tester.pumpAndSettle();
      }
    }
  });
  testWidgets('选择谱面文件后填入全文，取消保留原文', (tester) async {
    const channel = MethodChannel('cn.qinshengyin/storage');
    final messenger = tester.binding.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickMusicXml');
      return calls++ == 0 ? '<score-partwise/>' : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(const MainApp());
    for (final label in ['分级曲库', '加入曲谱', '选择文件', '选择文件']) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(calls, 2);
    expect(find.text('<score-partwise/>'), findsOneWidget);
  });
  testWidgets('跨小节变分辨率随谱纠错及语音去重', (t) async {
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    const ch = MethodChannel('cn.qinshengyin/storage');
    final m = t.binding.defaultBinaryMessenger;
    var reads = 0, stops = 0;
    final cues = <Object?>[];
    m.setMockMethodCallHandler(ch, (c) async {
      if (c.method == 'getApplicationFilesPath') return dir.path;
      if (c.method == 'startPractice') return true;
      if (c.method == 'speakCorrection') cues.add(c.arguments);
      if (c.method == 'stopPractice') stops++;
      if (c.method == 'readPractice' && ++reads <= 10) {
        return List.generate(
          1600,
          (i) => (12000 * sin(2 * pi * 440 * i / 16000)).round(),
        );
      }
      return null;
    });
    addTearDown(() => m.setMockMethodCallHandler(ch, null));
    await t.pumpWidget(MainApp(saveLibrary: (_) async {}));
    Future<void> tap(String label) async {
      final f = find.text(label);
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    await tap('分级曲库');
    await tap('加入曲谱');
    for (final e in {
      '编号': 'cross',
      '级别': '2',
      '版本': 'v1',
      '来源与许可': '合成测试',
      'MusicXML': '<score-partwise><work><work-title>跨节测试</work-title></work><part-list><score-part id="P1"><part-name>测试</part-name></score-part></part-list><part id="P1"><measure number="1"><attributes><divisions>1</divisions></attributes><note><pitch><step>A</step><octave>4</octave></pitch><duration>1</duration></note></measure><measure number="2"><attributes><divisions>2</divisions></attributes><note><pitch><step>B</step><octave>4</octave></pitch><duration>2</duration></note></measure></part></score-partwise>',
    }.entries) {
      await t.enterText(find.byKey(ValueKey(e.key)), e.value);
    }
    await tap('保存到本机');
    await tap('跨节测试');
    await tap('用此谱练习');
    await t.enterText(find.byKey(const ValueKey('room-name')), 'A');
    await t.pumpAndSettle();
    await tap('开始练习采集');
    expect(reads, 10);
    expect(stops, 1);
    expect(cues, ['第2小节低了2个半音']);
    final events =
        jsonDecode(
              dir
                  .listSync()
                  .whereType<File>()
                  .singleWhere((f) => f.path.endsWith('.pitch.json'))
                  .readAsStringSync(),
            )['events']
            as List;
    final report = jsonDecode(
      dir
          .listSync()
          .whereType<File>()
          .singleWhere((f) => f.path.endsWith('.pitch.json'))
          .readAsStringSync(),
    )['rhythm'];
    expect(report?['matches'], [
      {'measure': 1, 'targetMs': 0, 'rawMs': 0, 'deltaMs': 0},
    ]);
    expect(report['missedMs'], [500]);
    expect(report['extraMs'], isEmpty);
    expect(report['sections'].single['sd'], isNull);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpWidget(MainApp(repository: ScoreRepository()));
    await tap('练习记录');
    await tap('120 BPM');
    expect(find.textContaining('设备延迟未校准 · 未匹配谱音1'), findsOneWidget);
    expect(events, hasLength(10));
    for (var i = 0; i < 10; i++) {
      final e = events[i];
      expect(e['onsetsMs'], i == 0 ? [0] : <int>[]);
      expect(e['ms'], 50 + 100 * i);
      expect(e['measures'], [i < 5 ? 1 : 2]);
      expect(e['targets'], [i < 5 ? 69 : 71]);
      expect(e['key'], 69);
      expect(e['cents'], closeTo(i < 5 ? 0 : -200, 1));
    }
  });
  testWidgets('曲库写入通过校验后才更新目录', (tester) async {
    PieceLibrary? saved;
    await tester.pumpWidget(
      MainApp(
        saveLibrary: (value) async {
          saved = value;
        },
      ),
    );
    await tester.tap(find.text('分级曲库'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入曲谱'));
    await tester.pumpAndSettle();
    for (final entry in {
      '编号': 'abc',
      '级别': '2',
      '版本': 'v1',
      '来源与许可': '合成测试',
      'MusicXML': '<bad>',
    }.entries) {
      await tester.enterText(find.byKey(ValueKey(entry.key)), entry.value);
    }
    await tester.tap(find.text('保存到本机'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
    await tester.enterText(
      find.byKey(const ValueKey('MusicXML')),
      '<score-partwise><work><work-title>测试谱</work-title></work><part-list><score-part id="P1"><part-name>测试</part-name></score-part></part-list><part id="P1"><measure number="1"><attributes><divisions>1</divisions></attributes><note><rest/><duration>1</duration></note></measure></part></score-partwise>',
    );
    await tester.tap(find.text('保存到本机'));
    await tester.pumpAndSettle();
    expect(saved!.open('abc', 'v1')!.level, 2);
    expect(find.text('测试谱'), findsOneWidget);
    await tester.tap(find.text('测试谱'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('用此谱练习'));
    await tester.pumpAndSettle();
    expect(find.textContaining('随谱练习'), findsOneWidget);
    await tester.tap(find.text('60 BPM'));
    await tester.pumpAndSettle();
    expect(find.textContaining('随谱练习 · 60 BPM'), findsOneWidget);
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    const ch = MethodChannel('cn.qinshengyin/storage');
    final m = tester.binding.defaultBinaryMessenger;
    var reads = 0, stops = 0;
    m.setMockMethodCallHandler(ch, (c) async {
      if (c.method == 'getApplicationFilesPath') return dir.path;
      if (c.method == 'startPractice') return true;
      if (c.method == 'readPractice' && ++reads <= 12) {
        if (reads == 2) {
          return List.generate(
            1600,
            (i) => (12000 * sin(2 * pi * 440 * i / 16000)).round(),
          );
        }
        return List.filled(1600, 0);
      }
      if (c.method == 'stopPractice') stops++;
      return null;
    });
    addTearDown(() => m.setMockMethodCallHandler(ch, null));
    await tester.enterText(find.byKey(const ValueKey('room-name')), 'A');
    await tester.pumpAndSettle();
    for (final entry in {60: 100, 90: 67, 120: 50}.entries) {
      reads = stops = 0;
      if (entry.key != 60) {
        await tester.tap(find.text('${entry.key} BPM'));
        await tester.pumpAndSettle();
      }
      final start = find.text('开始练习采集');
      await tester.ensureVisible(start);
      await tester.pumpAndSettle();
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(reads, (entry.value + 9) ~/ 10);
      expect(stops, 1);
      expect(find.textContaining('共${entry.value}帧'), findsOneWidget);
      final session = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.pitch.json'))
          .map((f) => jsonDecode(f.readAsStringSync()))
          .singleWhere((s) => s['bpm'] == entry.key);
      expect(session['events'].first['measures'], [1]);
      final events = session['events'] as List;
      expect(events.first['key'], isNull);
      expect(events[1]['targets'], isEmpty);
      expect(events[1]['key'], 69);
      expect(events[1]['cents'], isNull);
      expect(events[2]['key'], isNull);
    }
  });
  testWidgets('无评分无目录也能进入分级曲库', (tester) async {
    await tester.pumpWidget(const MainApp());
    await tester.tap(find.text('分级曲库'));
    await tester.pumpAndSettle();
    expect(find.text('该级别暂无曲目'), findsOneWidget);
  });
  testWidgets('仓储初始化未完成时先显示首屏并在完成后加载记录', (tester) async {
    final initialization = Completer<ScoreRepository>();

    await tester.pumpWidget(MainApp(repositoryFuture: initialization.future));
    expect(find.text('琴声引｜评分结果'), findsOneWidget);
    expect(find.text('正在加载评分记录'), findsOneWidget);

    initialization.complete(ScoreRepository());
    await tester.pump();
    expect(find.text('暂无评分记录'), findsOneWidget);
  });

  testWidgets('评分结果可展示、保存并重新读取', (tester) async {
    final storage = <String, String>{};
    final repository = ScoreRepository(storage);
    final record = ScoreRecord(
      sessionId: 'session-ui',
      semester: '2026秋',
      recordedAtUtcMillis: 1000,
      scoreVersion: 'v1',
      values: [60, 60, 66.7, 80, 50],
      total: 63.3,
    );

    await tester.pumpWidget(
      MainApp(repository: repository, initialRecord: record),
    );

    expect(find.text('正确性'), findsOneWidget);
    expect(find.text('节奏'), findsOneWidget);
    expect(find.text('流畅性'), findsOneWidget);
    expect(find.text('配对率'), findsOneWidget);

    await tester.drag(find.byType(ListView).last, const Offset(0, -500));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存评分'), warnIfMissed: false);
    await tester.pump();
    await tester.tap(find.text('读取评分'), warnIfMissed: false);
    await tester.pump();

    expect(repository.read('session-ui'), record);
    expect(repository.read('session-ui')!.semester, '2026秋');
  });

  testWidgets('分级曲库按版本打开并隔离损坏谱面', (tester) async {
    final library = PieceLibrary([
      for (final version in ['v1', 'v2'])
        LibraryPiece(
          id: 'sample',
          title: '测试',
          level: 1,
          version: version,
          source: '合成数据',
          musicXml: version == 'v1' ? '<broken>' : '<score-partwise><part-list><score-part id="P1"><part-name>测试</part-name></score-part></part-list><part id="P1"><measure number="3"><attributes><divisions>1</divisions></attributes><note><rest/><duration>1</duration></note></measure></part></score-partwise>',
        ),
    ]);
    await tester.pumpWidget(
      MainApp(repository: ScoreRepository(), pieceLibrary: library),
    );
    await tester.tap(find.text('分级曲库'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('版本：v2'));
    await tester.pumpAndSettle();
    expect(find.textContaining('第3小节｜休止'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('版本：v1'));
    await tester.pumpAndSettle();
    expect(find.textContaining('打开失败'), findsOneWidget);
    expect(find.textContaining('第3小节｜休止'), findsNothing);
  });

  testWidgets('分级曲库筛选后显示曲目版本和来源许可', (tester) async {
    final library = PieceLibrary([
      LibraryPiece(
        id: 'piece-a',
        title: '一级练习曲',
        level: 1,
        version: 'v1',
        source: '校内授权目录 A，许可 L-A',
      ),
      LibraryPiece(
        id: 'piece-b',
        title: '二级练习曲',
        level: 2,
        version: 'v3',
        source: '校内授权目录 B，许可 L-B',
        musicXml: '<score-partwise/>',
      ),
    ]);
    await tester.pumpWidget(
      MainApp(
        repository: ScoreRepository(),
        pieceLibrary: library,
        initialRecord: ScoreRecord(
          sessionId: 'library-ui',
          semester: '2026秋',
          recordedAtUtcMillis: 1000,
          scoreVersion: 'v1',
          values: [60, 60, 60, 60, 60],
          total: 60,
        ),
      ),
    );

    await tester.tap(find.text('分级曲库'));
    await tester.pumpAndSettle();
    expect(find.text('一级练习曲'), findsOneWidget);
    expect(find.textContaining('许可 L-A'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('library-level')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第2级').last);
    await tester.pumpAndSettle();

    expect(find.text('二级练习曲'), findsOneWidget);
    expect(find.textContaining('版本：v3'), findsOneWidget);
    expect(find.textContaining('许可 L-B'), findsOneWidget);
    expect(find.text('一级练习曲'), findsNothing);
  });

  testWidgets('成长档案图表仅使用筛选学期且按记录时间排序', (tester) async {
    final repository = ScoreRepository();
    repository.save(
      ScoreRecord(
        sessionId: 'fall-a',
        semester: '2026秋',
        recordedAtUtcMillis: 1000,
        scoreVersion: 'v1',
        values: [60, 70, null, 80, 50],
        total: 70,
      ),
    );
    repository.save(
      ScoreRecord(
        sessionId: 'spring-a',
        semester: '2027春',
        recordedAtUtcMillis: 2000,
        scoreVersion: 'v1',
        values: [10, 20, 30, 40, 50],
        total: 30,
      ),
    );
    repository.save(
      ScoreRecord(
        sessionId: 'fall-b',
        semester: '2026秋',
        recordedAtUtcMillis: 3000,
        scoreVersion: 'v1',
        values: [80, null, 90, 60, 70],
        total: 80,
      ),
    );

    await tester.pumpWidget(MainApp(repository: repository));

    expect(find.text('成长档案'), findsOneWidget);
    expect(find.text('学期'), findsOneWidget);
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2026秋').last);
    await tester.pumpAndSettle();

    expect(find.text('2026秋'), findsOneWidget);
    expect(find.text('练习次数：2'), findsOneWidget);
    expect(find.text('正确性均值：70.0（2次）'), findsOneWidget);
    expect(find.text('节奏均值：70.0（1次）'), findsOneWidget);
    expect(find.text('流畅性均值：90.0（1次）'), findsOneWidget);
    expect(find.text('配对率均值：70.0（2次）'), findsOneWidget);
    expect(find.text('强弱对照均值：60.0（2次）'), findsOneWidget);
    expect(find.text('30.0'), findsNothing);
    expect(find.byKey(const ValueKey('growth-radar-chart')), findsOneWidget);
    expect(find.byKey(const ValueKey('growth-trend-chart')), findsOneWidget);
    final chartReport = GrowthReport.fromRecords(
      '2026秋',
      repository.allRecords,
      (record) => record.semester,
    );
    expect(
      chartReport.recordsByTime.map((record) => record.sessionId).toList(),
      ['fall-a', 'fall-b'],
    );
    expect(chartReport.recordsByTime.map((record) => record.total).toList(), [
      70,
      80,
    ]);
    expect(find.text('总分趋势图（按练习时间）'), findsOneWidget);
    expect(find.text('五维能力雷达图'), findsOneWidget);
  });

  testWidgets('强化清单按错误率展示音阶节奏标签并可设置循环区间', (tester) async {
    final repository = ScoreRepository();
    final attempts = [
      ...List.generate(
        4,
        (index) => PracticeAttempt(
          scoreVersion: 'piece-v1',
          startMeasure: 8,
          endMeasure: 9,
          scaleTag: 'C大调音阶',
          rhythmTag: '附点节奏',
          hasError: index < 3,
        ),
      ),
      ...List.generate(
        4,
        (index) => PracticeAttempt(
          scoreVersion: 'piece-v1',
          startMeasure: 12,
          endMeasure: 13,
          scaleTag: 'G大调音阶',
          rhythmTag: '三连音',
          hasError: index == 0,
        ),
      ),
    ];

    await tester.pumpWidget(
      MainApp(
        repository: repository,
        initialRecord: ScoreRecord(
          sessionId: 'reinforcement-session',
          semester: '2026秋',
          recordedAtUtcMillis: 1000,
          scoreVersion: 'piece-v1',
          values: [60, 60, 60, 60, 60],
          total: 60,
        ),
        practiceAttempts: attempts,
      ),
    );

    await tester.tap(find.text('强化清单'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('reinforcement-start-measure')),
      '8',
    );
    await tester.enterText(
      find.byKey(const ValueKey('reinforcement-end-measure')),
      '13',
    );
    await tester.tap(find.text('生成强化清单'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await tester.tap(find.text('强化清单'));
    await tester.pumpAndSettle();

    expect(find.text('第8—13小节循环'), findsOneWidget);
    expect(find.text('第8—9小节｜C大调音阶｜附点节奏｜75.0%（3/4次）'), findsOneWidget);
    expect(find.text('第12—13小节｜G大调音阶｜三连音｜25.0%（1/4次）'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('reinforcement-start-measure')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('reinforcement-end-measure')),
      findsOneWidget,
    );
  });

  testWidgets('MusicXML导入成功后展示曲名声部和事件预览', (tester) async {
    await tester.pumpWidget(
      MainApp(
        repository: ScoreRepository(),
        initialRecord: ScoreRecord(
          sessionId: 'musicxml-ui',
          semester: '2026秋',
          recordedAtUtcMillis: 1000,
          scoreVersion: 'v1',
          values: [60, 60, 60, 60, 60],
          total: 60,
        ),
      ),
    );

    await tester.ensureVisible(find.byKey(const ValueKey('musicxml-source')));
    await tester.enterText(
      find.byKey(const ValueKey('musicxml-source')),
      '''<score-partwise><work><work-title>小星星</work-title></work><part-list><score-part id="P1"><part-name>右手</part-name></score-part></part-list><part id="P1"><measure number="1"><attributes><divisions>4</divisions></attributes><note><pitch><step>C</step><octave>4</octave></pitch><duration>4</duration></note></measure></part></score-partwise>''',
    );
    await tester.ensureVisible(find.byKey(const ValueKey('musicxml-import')));
    await tester.tap(find.byKey(const ValueKey('musicxml-import')));
    await tester.pump();

    expect(find.text('导入成功：小星星'), findsOneWidget);
    expect(find.text('曲名：小星星'), findsOneWidget);
    expect(find.text('声部：右手'), findsOneWidget);
    expect(find.text('事件数：1'), findsOneWidget);
    expect(find.text('首个事件：第1小节，起点0，时值4'), findsOneWidget);
  });

  testWidgets('MusicXML导入失败时清除预览并展示错误', (tester) async {
    await tester.pumpWidget(
      MainApp(
        repository: ScoreRepository(),
        initialRecord: ScoreRecord(
          sessionId: 'musicxml-error-ui',
          semester: '2026秋',
          recordedAtUtcMillis: 1000,
          scoreVersion: 'v1',
          values: [60, 60, 60, 60, 60],
          total: 60,
        ),
      ),
    );

    await tester.ensureVisible(find.byKey(const ValueKey('musicxml-source')));
    await tester.enterText(
      find.byKey(const ValueKey('musicxml-source')),
      '<score-partwise>',
    );
    await tester.ensureVisible(find.byKey(const ValueKey('musicxml-import')));
    await tester.tap(find.byKey(const ValueKey('musicxml-import')));
    await tester.pump();

    expect(find.text('导入失败：XML 文档不完整'), findsOneWidget);
    expect(find.textContaining('曲名：'), findsNothing);
  });

  testWidgets('总分缺失时明确显示未完成', (tester) async {
    await tester.pumpWidget(
      MainApp(
        repository: ScoreRepository(),
        initialRecord: ScoreRecord(
          sessionId: 'session-incomplete',
          semester: '2026秋',
          recordedAtUtcMillis: 1000,
          scoreVersion: 'v1',
          values: [100, null, null, 100, null],
          total: null,
        ),
      ),
    );

    expect(find.text('未完成'), findsNWidgets(3));
    expect(find.text('0.0'), findsNothing);
  });
}
