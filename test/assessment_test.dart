import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:qinshengyin/assessment.dart';
import 'package:qinshengyin/musicxml.dart';

void main() {
  test('88键纯音最近键号', () {
    final errors = <int>[];
    for (var key = 21; key <= 108; key++) {
      final hz = 440.0 * pow(2, (key - 69) / 12);
      final pcm = List.generate(
        1600,
        (i) => (10000 * sin(2 * pi * hz * i / 16000)).round(),
      );
      if (PitchComparison.compare(
            hz,
            PitchComparison.yin16k(pcm),
          ).detectedKeyNumber !=
          key) {
        errors.add(key);
      }
    }
    expect(errors, isEmpty);
  });
  test('YIN单音识别及静音保护', () {
    for (final hz in [27.5, 110.0, 415.3047, 440.0, 880.0]) {
      final pcm = List.generate(
        1600,
        (i) => (10000 * sin(2 * pi * hz * i / 16000)).round(),
      );
      expect(PitchComparison.yin16k(pcm), closeTo(hz, hz * 0.003));
    }
    expect(PitchComparison.yin16k(List.filled(1600, 0)), isNull);
  });
  test('流式谱减跨块保序并保留增益前原帧，拒绝残帧', () async {
    final rooms = RoomCalibration();
    final samples = List.generate(320, (i) => i - 160);
    rooms.update(
      'u',
      'A',
      16000,
      [List.filled(8, 1.0)],
      80000,
      allowed: true,
      clipped: false,
      interrupted: false,
    );
    final frames = await rooms
        .filterStream(
          'u',
          'A',
          16000,
          Stream.fromIterable([samples.sublist(0, 13), samples.sublist(13)]),
        )
        .toList();
    expect(frames.map((f) => f.offset), [0, 160]);
    expect(frames.expand((f) => f.raw), samples);
    for (final f in frames) {
      expect(f.path, '房间谱减');
      expect(f.pcm, List.filled(160, 0));
    }
    await expectLater(
      rooms.filterStream('u', 'B', 16000, Stream.value([1])).toList(),
      throwsStateError,
    );
  });
  test('信噪比按已知延时对齐，零残差单列，拒绝静音及缺帧', () {
    final score = compareSnr(
      [2, -2],
      [0, 3, -3],
      [0, 0, 2, -2],
      inputDelay: 1,
      outputDelay: 2,
    );
    expect(score.beforeDb, closeTo(6.0206, 0.0001));
    expect(score.afterDb, isNull);
    expect(score.improved, isTrue);
    expect(compareSnr([2], [2], [2]).improved, isFalse);
    expect(() => compareSnr([0], [1], [0]), throwsArgumentError);
    expect(
      () => compareSnr([1], [1], [1], outputDelay: 1),
      throwsArgumentError,
    );
  });
  test('谱减使用同房间指纹降低异频干扰且不改变输入', () {
    final rooms = RoomCalibration();
    int noise(int i) => i.isEven ? 4096 : -4096;
    final clean = List.generate(160, (i) => [0, 8192, 0, -8192][i % 4]);
    final mixed = List.generate(160, (i) => clean[i] + noise(i));
    rooms.updatePcm16(
      'u',
      'A',
      16000,
      List.generate(80000, noise),
      allowed: true,
      interrupted: false,
    );
    final processor = rooms;
    final result = processor.filterFrame('u', 'A', 16000, mixed);
    expect(result.path, '房间谱减');
    final output = result.pcm;
    expect(output.length, 160);
    int error(List<int> x) => List.generate(
      160,
      (i) => x[i] - clean[i],
    ).fold(0, (sum, v) => sum + v * v);
    expect(error(mixed), 160 * 4096 * 4096);
    expect(error(output), lessThan(error(mixed) ~/ 10));
    final snr = compareSnr(clean, mixed, output);
    expect(snr.beforeDb, closeTo(3.0103, 0.0001));
    expect(snr.afterDb!, greaterThan(snr.beforeDb! + 10));
    final bypass = processor.filterFrame('u', 'B', 16000, mixed);
    expect(bypass.path, '无匹配指纹，原声直通');
    expect(bypass.pcm, mixed);
    expect(
      () => processor.filterFrame('u', 'A', 16000, [0]),
      throwsArgumentError,
    );
  });
  test('指纹文件重建隔离与清除', () {
    final dir = Directory.systemTemp.createTempSync('rooms');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/rooms.json');
    RoomCalibration open() => RoomCalibration.file(file);
    final rooms = open();
    for (final u in ['u', 'v']) {
      rooms.updatePcm16(
        u,
        '室一',
        8000,
        List.filled(40000, 0),
        allowed: true,
        interrupted: false,
      );
    }
    expect(file.lengthSync(), lessThan(512));
    expect(open().read('u', '室一', 8000), List.filled(8, 0.0));
    open().clear('u', '室一');
    expect(open().read('u', '室一', 8000), isNull);
    expect(open().read('v', '室一', 8000), isNotNull);
  });
  test('PCM五秒分频守恒及削波保护', () {
    final rooms = RoomCalibration();
    final pcm = List.generate(40000, (i) => [0, 16384, 0, -16384][i % 4]);
    void run() => rooms.updatePcm16(
      'u',
      'A',
      8000,
      pcm,
      allowed: true,
      interrupted: false,
    );
    run();
    final power = rooms.read('u', 'A', 8000)!;
    expect(power.reduce((a, b) => a + b), closeTo(0.125, 1e-8));
    expect(power[4], greaterThan(0.1));
    pcm.last = -32768;
    expect(run, throwsStateError);
    pcm.last = 32767;
    expect(run, throwsStateError);
    pcm.removeLast();
    expect(run, throwsArgumentError);
    expect(rooms.read('u', 'A', 8000), same(power));
  });
  test('房间校准五秒逐频带中位数及失败隔离', () {
    final rooms = RoomCalibration();
    final frames = List.generate(
      10,
      (i) => <double>[i.toDouble(), i == 9 ? 100 : 2],
    );
    void save({
      bool allowed = true,
      bool clipped = false,
      bool interrupted = false,
      int size = 4000,
    }) => rooms.update(
      'u',
      'A',
      8000,
      frames,
      size,
      allowed: allowed,
      clipped: clipped,
      interrupted: interrupted,
    );
    expect(() => save(allowed: false), throwsStateError);
    expect(rooms.read('u', 'A', 8000), isNull);
    save();
    frames.first[0] = 99;
    expect(() => save(clipped: true), throwsStateError);
    expect(() => save(interrupted: true), throwsStateError);
    expect(() => save(size: 3999), throwsArgumentError);
    frames.last[1] = double.nan;
    expect(() => save(), throwsArgumentError);
    expect(rooms.read('u', 'A', 8000), [4.5, 2]);
    expect(rooms.read('u', 'B', 8000), isNull);
    expect(rooms.read('v', 'A', 8000), isNull);
    expect(rooms.read('u', 'A', 16000), isNull);
    rooms.clear('u', 'A');
    expect(rooms.read('u', 'A', 8000), isNull);
  });
  test('旧记录缺时间不虚构学期，保留显式学期及有效时间', () {
    final row = <String, dynamic>{
      'sessionId': 'old',
      'scoreVersion': 'v1',
      'values': [60, 60, 60, 60, 60],
      'total': 60,
    };
    final legacy = ScoreRecord.fromJson(row);
    expect(legacy.semester, '学期未知');
    expect(ScoreRecord.fromJson(legacy.toJson()), legacy);
    expect(
      ScoreRecord.fromJson({...row, 'semester': '2025秋'}).semester,
      '2025秋',
    );
    expect(
      ScoreRecord.fromJson({
        ...row,
        'recordedAtUtcMillis': DateTime.utc(2026, 4).millisecondsSinceEpoch,
      }).semester,
      '2026春',
    );
  });
  test('F008 本地曲库重开保留版本并拒绝重复键', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/library.json');
    expect((await PieceLibrary.load(file)).levels, isEmpty);
    final piece = LibraryPiece(
      id: 'x',
      title: '测试',
      level: 2,
      version: 'v1',
      source: '合成',
      musicXml: '<test/>',
    );
    await PieceLibrary([piece]).save(file);
    expect(
      (await PieceLibrary.load(file)).open('x', 'v1')!.musicXml,
      '<test/>',
    );
    expect(() => PieceLibrary([piece, piece]), throwsArgumentError);
  });
  final rule = Rubric('test-1', [20, 20, 20, 20, 20]);
  test('P01-F008 按级别筛选授权曲目并按固定版本打开且展示来源', () {
    final library = PieceLibrary([
      LibraryPiece(
        id: 'licensed-a',
        title: '练习曲甲',
        level: 2,
        version: 'v2',
        source: '校内授权目录 A，许可 L-A',
        musicXml: '<score-partwise/>',
      ),
      LibraryPiece(
        id: 'licensed-a',
        title: '练习曲甲',
        level: 2,
        version: 'v1',
        source: '校内授权目录 A，许可 L-A',
      ),
      LibraryPiece(
        id: 'licensed-b',
        title: '练习曲乙',
        level: 1,
        version: 'v1',
        source: '校内授权目录 B，许可 L-B',
      ),
    ]);

    expect(library.levels, [1, 2]);
    expect(library.byLevel(2).map((piece) => piece.version).toList(), [
      'v2',
      'v1',
    ]);
    expect(library.open('licensed-a', 'v1')!.source, '校内授权目录 A，许可 L-A');
    expect(library.open('licensed-a', 'v1')!.musicXml, isNull);
    expect(library.open('licensed-a', 'v3'), isNull);
  });

  test('P01-F008 拒绝来源字段为空的未授权曲目', () {
    expect(
      () => LibraryPiece(
        id: 'unverified',
        title: '来源待核曲目',
        level: 1,
        version: 'v1',
        source: ' ',
      ),
      throwsArgumentError,
    );
  });

  test('P01-F013 MusicXML换算时值、保留和弦休止与指法', () {
    const xml = '''<?xml version="1.0"?>
<score-partwise version="4.0">
  <work><work-title>练习曲 &amp; 主题</work-title></work>
  <part-list><score-part id="P1"><part-name>右手</part-name></score-part></part-list>
  <part id="P1"><measure number="1">
    <attributes><divisions>4</divisions></attributes>
    <note><pitch><step>C</step><octave>4</octave></pitch><duration>2</duration><notations><technical><fingering>1</fingering></technical></notations></note>
    <note><chord/><pitch><step>E</step><octave>4</octave></pitch><duration>2</duration></note>
    <note><rest/><duration>4</duration></note>
  </measure></part>
</score-partwise>''';
    final score = MusicXmlImporter.parse(xml);

    expect(score.title, '练习曲 & 主题');
    expect(score.parts, {'P1': '右手'});
    expect(score.events.map((event) => event.onsetQuarterUnits), [0, 0, 2]);
    expect(score.targetsAt(249, 120), unorderedEquals([60, 64]));
    expect(score.targetsAt(250, 120), isEmpty);
    expect(score.events.map((event) => event.durationQuarterUnits), [2, 2, 4]);
    expect(score.events.map((event) => event.divisions), [4, 4, 4]);
    expect(score.events.map((event) => event.keyNumber), [60, 64, null]);
    expect(score.events.map((event) => event.isRest), [false, false, true]);
    expect(score.events.first.fingering, 1);
  });

  test('P01-F013 分声部backup/forward及八度升降记谱', () {
    final score = MusicXmlImporter.parse('''
<score-partwise><part-list><score-part id="P1"><part-name>合奏</part-name></score-part></part-list>
<part id="P1"><measure number="1"><attributes><divisions>2</divisions></attributes>
<note><pitch><step>C</step><octave>4</octave></pitch><duration>4</duration><voice>1</voice></note>
<backup><duration>4</duration></backup>
<note><pitch><step>F</step><alter>1</alter><octave>4</octave></pitch><duration>2</duration><voice>2</voice></note>
<forward><duration>2</duration></forward>
<note><pitch><step>C</step><octave>5</octave></pitch><duration>2</duration><voice>2</voice></note>
</measure></part></score-partwise>''');

    expect(score.events.map((event) => event.onsetQuarterUnits), [0, 0, 4]);
    expect(score.events.map((event) => event.keyNumber), [60, 66, 72]);
    expect(score.events.map((event) => event.partId), [
      'P1:v1',
      'P1:v2',
      'P1:v2',
    ]);
  });

  test('P01-F013 拒绝实体声明与损坏XML且不返回半份谱面', () {
    expect(
      () => MusicXmlImporter.parse(
        '''<!DOCTYPE score-partwise [<!ENTITY x SYSTEM "file:///etc/passwd">]><score-partwise>&x;</score-partwise>''',
      ),
      throwsFormatException,
    );
    expect(
      () => MusicXmlImporter.parse(
        '''<score-partwise><part-list><score-part id="P1"><part-name>右手</part-name></score-part></part-list><part id="P1"><measure number="1"><attributes><divisions>4</divisions></attributes><note><pitch><step>H</step><octave>4</octave></pitch><duration>2</duration></note></measure></part></score-partwise>''',
      ),
      throwsFormatException,
    );
    expect(
      () => MusicXmlImporter.parse('<score-partwise>'),
      throwsFormatException,
    );
  });

  test('P01-F003 以440Hz为目标计算音分偏差并判定半音', () {
    final result = PitchComparison.compare(440, 415.3047);
    expect(result.cents, closeTo(-100, 0.001));
    expect(result.targetKeyNumber, 69);
    expect(result.detectedKeyNumber, 68);
    expect(result.semitoneOffset, -1);
    expect(PitchComparison.compare(440, null).cents, isNull);
    expect(PitchComparison.compare(440, 0).detectedKeyNumber, isNull);
  });

  test('P01-F004 和弦同键抵消后按最小半音距离一对一配对', () {
    final result = ChordComparison.compare([60, 64, 67], [60, 65, 67, 72]);
    expect(result.matches, [(64, 65)]);
    expect(result.missedKeys, isEmpty);
    expect(result.extraKeys, [72]);
    expect(result.correctKeys, [60, 67]);
  });

  test('P01-F004 配对采用总半音距离全局最小而非局部贪心', () {
    final result = ChordComparison.compare([60, 65], [64, 70]);
    expect(result.matches, [(60, 64), (65, 70)]);
    expect(
      result.matches.fold<int>(
        0,
        (sum, pair) => sum + (pair.$1 - pair.$2).abs(),
      ),
      9,
    );
  });

  test('P01-F005 变速网格匹配后保留抢拍拖拍偏差和原始时刻', () {
    final result = RhythmAlignment.align(
      [
        RhythmTarget(onsetMillis: 0, beatLengthMillis: 500),
        RhythmTarget(onsetMillis: 500, beatLengthMillis: 500),
        RhythmTarget(onsetMillis: 1000, beatLengthMillis: 500),
      ],
      [420, 1100],
      calibrationDelayMillis: 0,
    );
    expect(result.matches.map((match) => match.targetIndex), [1, 2]);
    expect(result.matches.map((match) => match.originalOnsetMillis), [
      420,
      1100,
    ]);
    expect(result.matches.map((match) => match.deviationMillis), [-80, 100]);
    expect(result.missedTargetIndices, [0]);
  });

  test('P01-F005 速度分段按当地拍长积分换算目标时刻', () {
    final target = RhythmTarget.atBeatPosition(3, const [
      RhythmTempoSegment(startBeat: 0, beatsPerMinute: 120),
      RhythmTempoSegment(startBeat: 2, beatsPerMinute: 60),
    ]);
    expect(target.onsetMillis, 2000);
    expect(target.beatLengthMillis, 1000);
  });

  test('P01-F005 匹配代价计入键集合不相似度', () {
    final result = RhythmAlignment.align(
      [
        RhythmTarget(
          onsetMillis: 0,
          beatLengthMillis: 500,
          keyNumbers: [60, 64, 67],
        ),
        RhythmTarget(onsetMillis: 500, beatLengthMillis: 500, keyNumbers: [62]),
      ],
      [0, 500],
      calibrationDelayMillis: 0,
      playedKeyGroups: [
        [60, 62, 67],
        [60, 64, 67],
      ],
    );
    expect(result.matches.map((match) => match.targetIndex), [0, 1]);
    expect(result.matches.map((match) => match.keyDissimilarity), [0.5, 1]);
  });

  test('P01-F006 按小节计算总体标准差并关联慢练建议', () {
    final report = RhythmStability.analyze({
      3: [20, 20, 20],
      8: [100, -100, 100, -100],
    });

    expect(report.sections.map((section) => section.measureNumber), [3, 8]);
    expect(report.sections[0].isDetermined, isTrue);
    expect(report.sections[0].populationStandardDeviationMillis, 0);
    expect(report.sections[0].shouldPracticeSlowly, isFalse);
    expect(report.sections[1].populationStandardDeviationMillis, 100);
    expect(report.sections[1].shouldPracticeSlowly, isTrue);
    expect(report.slowPracticeMeasureNumbers, [8]);
  });

  test('P01-F006 少于两次有效起音不判定穩定性', () {
    final report = RhythmStability.analyze({
      1: [20],
      2: [],
    });

    expect(report.sections.map((section) => section.isDetermined), [
      false,
      false,
    ]);
    expect(report.sections.map((section) => section.shouldPracticeSlowly), [
      false,
      false,
    ]);
    expect(report.slowPracticeMeasureNumbers, isEmpty);
  });

  test('P01-F007 由有效窗RMS计算响度差和上升时间', () {
    final report = StrengthAnalysis.analyze([
      StrengthWindow(
        rms: 0.1,
        envelope: [0, 0.1, 0.5, 0.9, 1],
        envelopeSampleIntervalMillis: 10,
      ),
      StrengthWindow(
        rms: 0.2,
        envelope: [0, 0.2, 0.6, 1],
        envelopeSampleIntervalMillis: 10,
      ),
    ]);

    expect(report.windows.every((window) => window.isReliable), isTrue);
    expect(report.windows[0].riseTimeMillis, 20);
    expect(report.windows[1].riseTimeMillis, 20);
    expect(report.adjacentLoudnessDifferencesDb.single, closeTo(6.0206, 1e-3));
    expect(report.dynamicRangeDb, closeTo(6.0206, 1e-3));
  });

  test('P01-F007 静音和削波窗均不输出可靠力度判断', () {
    final report = StrengthAnalysis.analyze([
      StrengthWindow(
        rms: 0,
        envelope: [0, 0, 0],
        envelopeSampleIntervalMillis: 10,
      ),
      StrengthWindow(
        rms: 0.2,
        envelope: [0, 0.2, 1],
        envelopeSampleIntervalMillis: 10,
        isClipped: true,
      ),
    ]);

    expect(report.windows.map((window) => window.isReliable), [false, false]);
    expect(report.windows.map((window) => window.loudnessDb), [null, null]);
    expect(report.windows.map((window) => window.riseTimeMillis), [null, null]);
    expect(report.dynamicRangeDb, isNull);
    expect(report.adjacentLoudnessDifferencesDb, isEmpty);
  });

  test('P01-F005 插入起音计为额外事件而不挪动后续匹配', () {
    final result = RhythmAlignment.align(
      [
        RhythmTarget(onsetMillis: 0, beatLengthMillis: 500),
        RhythmTarget(onsetMillis: 500, beatLengthMillis: 500),
        RhythmTarget(onsetMillis: 1000, beatLengthMillis: 500),
      ],
      [0, 200, 520, 1010],
      calibrationDelayMillis: 0,
    );
    expect(result.matches.map((match) => match.targetIndex), [0, 1, 2]);
    expect(result.missedTargetIndices, isEmpty);
    expect(result.extraOnsetMillis, [200]);
    expect(result.matches.map((match) => match.deviationMillis), [0, 20, 10]);
  });

  test('P01-F005 漏奏后后续起音仍按原谱时刻匹配', () {
    final result = RhythmAlignment.align(
      [
        RhythmTarget(onsetMillis: 0, beatLengthMillis: 500),
        RhythmTarget(onsetMillis: 500, beatLengthMillis: 500),
        RhythmTarget(onsetMillis: 1000, beatLengthMillis: 500),
      ],
      [520, 1010],
      calibrationDelayMillis: 0,
    );
    expect(result.matches.map((match) => match.targetIndex), [1, 2]);
    expect(result.matches.map((match) => match.deviationMillis), [20, 10]);
    expect(result.missedTargetIndices, [0]);
  });

  test('P01-V009 事件复算', () {
    final result = rule.evaluate(
      5,
      5,
      4,
      3,
      [(0, 500), (100, 500), (-200, 500), (500, 500)],
      [true, false],
    );
    expect(result.values, [60, 60, closeTo(200 / 3, 1e-8), 80, 50]);
    expect(result.total, 63.3);
  });
  test('聚合及满分', () {
    expect(rule.combine([100, 80, 60, 80, 90]), 82);
    expect(rule.evaluate(2, 2, 2, 2, [(0, 500), (0, 500)], [true]).total, 100);
  });
  test('缺少维度不出总分', () {
    expect(rule.evaluate(1, 0, 0, 0, [], []).total, isNull);
  });
  test('非法输入', () {
    expect(() => Rubric('v', [10, 20, 20, 20, 20]), throwsArgumentError);
    expect(() => rule.evaluate(1, 1, 0, 1, [], []), throwsArgumentError);
    expect(() => rule.evaluate(1, 1, 1, 1, [(0, 0)], []), throwsArgumentError);
  });

  test('P01-F010 按Asia上海时区左闭右开自动归属学期', () {
    expect(
      SemesterCalendar.forUtcMillis(
        DateTime.utc(2026, 1, 31, 15, 59, 59, 999).millisecondsSinceEpoch,
      ),
      '2025秋',
    );
    expect(
      SemesterCalendar.forUtcMillis(
        DateTime.utc(2026, 1, 31, 16).millisecondsSinceEpoch,
      ),
      '2026春',
    );
    expect(
      SemesterCalendar.forUtcMillis(
        DateTime.utc(2026, 8, 1).millisecondsSinceEpoch,
      ),
      '2026秋',
    );
    expect(
      SemesterCalendar.forUtcMillis(
        DateTime.utc(2027, 2, 1).millisecondsSinceEpoch,
      ),
      '2027春',
    );
  });

  test('旧版评分JSON缺少学期和时间时仍可迁移读取', () {
    final record = ScoreRecord.fromJson({
      'sessionId': 'legacy-session',
      'scoreVersion': 'test-1',
      'values': [60, 60, 66.7, 80, 50],
      'total': 63.3,
    });

    expect(record.sessionId, 'legacy-session');
    expect(record.semester, '学期未知');
    expect(record.recordedAtUtcMillis, 0);
    expect(record.total, 63.3);
  });

  test('P01-V010 评分结果保存后可读取', () {
    final storage = <String, String>{};
    final first = ScoreRepository(storage);
    final record = ScoreRecord(
      sessionId: 'session-001',
      semester: '2026-Fall',
      recordedAtUtcMillis: 1000,
      scoreVersion: 'test-1',
      values: [60, 60, 200 / 3, 80, 50],
      total: 63.3,
    );

    first.save(record);
    final second = ScoreRepository(storage);

    expect(second.read('session-001'), record);
    expect(second.read('session-001')!.semester, '2026-Fall');
  });

  test('P01-F010 同会话重复同步只计一次且冲突拒绝覆盖', () {
    final repository = ScoreRepository();
    final original = ScoreRecord(
      sessionId: 'sync-session',
      semester: '2026-Fall',
      recordedAtUtcMillis: 1000,
      scoreVersion: 'v1',
      values: [60, 70, 80, 90, 50],
      total: 70,
    );
    final conflict = ScoreRecord(
      sessionId: 'sync-session',
      semester: '2026-Fall',
      recordedAtUtcMillis: 1000,
      scoreVersion: 'v1',
      values: [61, 70, 80, 90, 50],
      total: 70.2,
    );

    repository.save(original);
    repository.save(original);

    expect(repository.allRecords, [original]);
    expect(() => repository.save(conflict), throwsStateError);
    expect(repository.allRecords, [original]);
  });

  test('P01-F011 强化清单按错误率排序、分类并保留循环区间', () {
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
      PracticeAttempt(
        scoreVersion: 'other-piece',
        startMeasure: 8,
        endMeasure: 9,
        scaleTag: 'C大调音阶',
        rhythmTag: '附点节奏',
        hasError: true,
      ),
    ];

    final plan = ReinforcementPlan.fromAttempts(
      attempts,
      scoreVersion: 'piece-v1',
      startMeasure: 8,
      endMeasure: 13,
    );

    expect(plan.startMeasure, 8);
    expect(plan.endMeasure, 13);
    expect(plan.items.map((item) => item.startMeasure).toList(), [8, 12]);
    expect(plan.items.first.errorRate, 0.75);
    expect(plan.items.first.errorCount, 3);
    expect(plan.items.first.attemptCount, 4);
    expect(plan.items.first.scaleTag, 'C大调音阶');
    expect(plan.items.first.rhythmTag, '附点节奏');
    expect(plan.items.last.errorRate, 0.25);
    expect(plan.items.last.scaleTag, 'G大调音阶');
    expect(
      () => ReinforcementPlan.fromAttempts(
        attempts,
        scoreVersion: 'piece-v1',
        startMeasure: 13,
        endMeasure: 8,
      ),
      throwsArgumentError,
    );
  });

  test('P01-F011 强化计划文件仓储重建后保留筛选项和弱项结果', () {
    final directory = Directory.systemTemp.createTempSync('qinshengyin-plan-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/reinforcement.json');
    final attempts = List.generate(
      4,
      (index) => PracticeAttempt(
        scoreVersion: 'piece-v1',
        startMeasure: 8,
        endMeasure: 9,
        scaleTag: 'C大调音阶',
        rhythmTag: '附点节奏',
        hasError: index < 3,
      ),
    );
    final plan = ReinforcementPlan.fromAttempts(
      attempts,
      scoreVersion: 'piece-v1',
      startMeasure: 8,
      endMeasure: 13,
    );

    ReinforcementPlanRepository.file(file).save(plan);
    final loaded = ReinforcementPlanRepository.file(file).read('piece-v1');

    expect(loaded, isNotNull);
    expect(loaded!.startMeasure, 8);
    expect(loaded.endMeasure, 13);
    expect(loaded.items.single.errorCount, 3);
    expect(loaded.items.single.attemptCount, 4);
    expect(loaded.items.single.scaleTag, 'C大调音阶');
  });

  test('P01-F010 按学期筛选成长统计并按维度计算均值和样本数', () {
    final repository = ScoreRepository();
    repository.save(
      ScoreRecord(
        sessionId: 'fall-1',
        semester: '2026-Fall',
        recordedAtUtcMillis: 1000,
        scoreVersion: 'v1',
        values: [60, 80, 70, 90, 50],
        total: 70,
      ),
    );
    repository.save(
      ScoreRecord(
        sessionId: 'fall-2',
        semester: '2026-Fall',
        recordedAtUtcMillis: 2000,
        scoreVersion: 'v1',
        values: [80, null, 90, 70, 60],
        total: null,
      ),
    );
    repository.save(
      ScoreRecord(
        sessionId: 'spring-1',
        semester: '2027-Spring',
        recordedAtUtcMillis: 3000,
        scoreVersion: 'v1',
        values: [10, 20, 30, 40, 50],
        total: 30,
      ),
    );

    final report = GrowthReport.fromRecords(
      '2026-Fall',
      repository.allRecords,
      (record) => record.semester,
    );

    expect(report.sessionCount, 2);
    expect(report.dimensionMeans, [70, 80, 80, 80, 55]);
    expect(report.dimensionSampleCounts, [2, 1, 2, 2, 2]);
  });

  test('P01-V011 文件仓储重建实例后仍可读取评分', () {
    final directory = Directory.systemTemp.createTempSync('qinshengyin-test-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/scores.json');
    final record = ScoreRecord(
      sessionId: 'session-file',
      semester: '2026-Fall',
      recordedAtUtcMillis: 3000,
      scoreVersion: 'test-1',
      values: [60, 60, 200 / 3, 80, 50],
      total: 63.3,
    );

    ScoreRepository.file(file).save(record);
    final second = ScoreRepository.file(file);

    expect(second.read('session-file'), record);
  });
}
