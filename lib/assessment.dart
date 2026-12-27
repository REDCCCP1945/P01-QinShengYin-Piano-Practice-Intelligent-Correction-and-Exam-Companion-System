import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

// 延时单位为采样点；零残差单列为 null，不使用有限分贝值替代。
({double? beforeDb, double? afterDb, bool improved}) compareSnr(
  List<int> clean,
  List<int> mixed,
  List<int> filtered, {
  int inputDelay = 0,
  int outputDelay = 0,
}) {
  if (inputDelay < 0 ||
      outputDelay < 0 ||
      mixed.length - inputDelay != clean.length ||
      filtered.length - outputDelay != clean.length) {
    throw ArgumentError('对齐后必须覆盖同一完整净参考');
  }
  double signal = 0, before = 0, after = 0;
  for (var i = 0; i < clean.length; i++) {
    final x = clean[i],
        y = mixed[i + inputDelay],
        z = filtered[i + outputDelay];
    if (min(x, min(y, z)) < -32768 || max(x, max(y, z)) > 32767) {
      throw ArgumentError('PCM16越界');
    }
    signal += x * x;
    before += (y - x) * (y - x);
    after += (z - x) * (z - x);
  }
  if (signal == 0) {
    throw ArgumentError('净参考无有效信号');
  }
  double? db(double error) =>
      error == 0 ? null : 10 * log(signal / error) / ln10;
  return (beforeDb: db(before), afterDb: db(after), improved: after < before);
}

class RoomCalibration {
  void updatePcm16(
    String user,
    String room,
    int rate,
    List<int> pcm, {
    required bool allowed,
    required bool interrupted,
  }) {
    if (!allowed || interrupted) {
      throw StateError('拒权或中断');
    }
    if (rate < 8000 || rate % 100 != 0 || pcm.length != rate * 5) {
      throw ArgumentError('需要完整五秒单声道及整数10毫秒帧');
    }
    for (final v in pcm) {
      if (v < -32768 || v > 32767) {
        throw ArgumentError('PCM16越界');
      }
      if (v == -32768 || v == 32767) {
        throw StateError('削波');
      }
    }
    final size = rate ~/ 100;
    final frames = List.generate(
      500,
      (i) => _spectrum(pcm, i * size, size).bands,
    );
    update(
      user,
      room,
      rate,
      frames,
      size,
      allowed: allowed,
      clipped: false,
      interrupted: interrupted,
    );
  }

  Stream<({int offset, List<int> raw, List<int> pcm, String path})>
  filterStream(
    String user,
    String room,
    int rate,
    Stream<List<int>> chunks,
  ) async* {
    if (rate < 8000 || rate % 100 != 0) {
      throw ArgumentError('需要整数10毫秒帧');
    }
    final size = rate ~/ 100;
    var offset = 0;
    var pending = <int>[];
    await for (final chunk in chunks) {
      for (final sample in chunk) {
        pending.add(sample);
        if (pending.length < size) continue;
        final raw = List<int>.unmodifiable(pending);
        pending = <int>[];
        final filtered = filterFrame(user, room, rate, raw);
        yield (
          offset: offset,
          raw: raw,
          pcm: filtered.pcm,
          path: filtered.path,
        );
        offset += size;
      }
    }
    if (pending.isNotEmpty) {
      throw StateError('采集结束时不足完整10毫秒帧');
    }
  }

  ({String path, List<int> pcm}) filterFrame(
    String user,
    String room,
    int rate,
    List<int> pcm,
  ) {
    if (rate < 8000 ||
        rate % 100 != 0 ||
        pcm.length != rate ~/ 100 ||
        pcm.any((v) => v < -32768 || v > 32767)) {
      throw ArgumentError('需要10毫秒单声道PCM16');
    }
    final noise = read(user, room, rate);
    if (noise == null || noise.length != 8) {
      return (path: '无匹配指纹，原声直通', pcm: List<int>.unmodifiable(pcm));
    }
    final frame = _spectrum(pcm, 0, pcm.length);
    final gains = List.generate(
      8,
      (i) => frame.bands[i] == 0
          ? 0.0
          : sqrt(max(0.0, 1 - noise[i] / frame.bands[i])),
    );
    final n = frame.re.length;
    // 镜像频点采用同一增益，共轭后复用正变换还原实信号。
    for (var k = 0; k < n; k++) {
      final gain = gains[min(7, min(k, n - k) * 16 ~/ n)];
      frame.re[k] *= gain;
      frame.im[k] *= -gain;
    }
    _fft(frame.re, frame.im);
    return (
      path: '房间谱减',
      pcm: List.generate(
        pcm.length,
        (i) => (frame.re[i] * 32768 / n).round().clamp(-32768, 32767),
      ),
    );
  }

  static void _fft(List<double> re, List<double> im) {
    final n = re.length;
    final cosines = List.generate(n, (i) => cos(2 * pi * i / n));
    final sines = List.generate(n, (i) => sin(2 * pi * i / n));
    for (int i = 0, j = 0; i < n; i++) {
      if (i < j) {
        final x = re[i], y = im[i];
        re[i] = re[j];
        im[i] = im[j];
        re[j] = x;
        im[j] = y;
      }
      int bit = n >> 1;
      while (bit > 0 && (j & bit) != 0) {
        j ^= bit;
        bit >>= 1;
      }
      j ^= bit;
    }
    for (int width = 2; width <= n; width *= 2) {
      final half = width ~/ 2;
      for (int base = 0; base < n; base += width) {
        for (int k = 0; k < half; k++) {
          final a = base + k, b = a + half, t = k * (n ~/ width);
          final x = re[b] * cosines[t] + im[b] * sines[t],
              y = im[b] * cosines[t] - re[b] * sines[t];
          re[b] = re[a] - x;
          im[b] = im[a] - y;
          re[a] += x;
          im[a] += y;
        }
      }
    }
  }

  static ({List<double> bands, List<double> re, List<double> im}) _spectrum(
    List<int> pcm,
    int offset,
    int size,
  ) {
    final n = 1 << ((size - 1).bitLength);
    final re = List.generate(
          n,
          (i) => i < size ? pcm[offset + i] / 32768 : 0.0,
        ),
        im = List.filled(n, 0.0);
    _fft(re, im);
    // 单边谱按八个等宽频带汇总，补零不计入原始帧长。
    final bands = List.filled(8, 0.0);
    for (int k = 0; k <= n ~/ 2; k++) {
      bands[min(7, k * 16 ~/ n)] +=
          (re[k] * re[k] + im[k] * im[k]) *
          (k == 0 || k == n ~/ 2 ? 1 : 2) /
          (n * size);
    }
    return (bands: bands, re: re, im: im);
  }

  final File? _file;
  RoomCalibration() : _file = null;
  RoomCalibration.file(File file) : _file = file {
    if (!file.existsSync()) return;
    for (final row in jsonDecode(file.readAsStringSync()) as List) {
      final key = (row['user'] as String, row['room'] as String);
      final rate = row['rate'] as int;
      final powers = List<double>.unmodifiable(
        (row['powers'] as List).cast<num>().map((x) => x.toDouble()),
      );
      if (rate <= 0 ||
          powers.isEmpty ||
          powers.any((x) => !x.isFinite || x < 0) ||
          _rooms.containsKey(key)) {
        throw const FormatException('房间指纹无效');
      }
      _rooms[key] = (rate, powers);
    }
  }
  static Future<RoomCalibration> forApplication() async {
    final path = await const MethodChannel('cn.qinshengyin/storage')
        .invokeMethod<String>('getApplicationFilesPath');
    if (path == null || path.isEmpty) throw StateError('无法定位私有目录');
    return RoomCalibration.file(File('$path/room-fingerprints-v1.json'));
  }

  var _rooms = <(String, String), (int, List<double>)>{};
  void _commit(Map<(String, String), (int, List<double>)> next) {
    final file = _file;
    if (file != null) {
      final data = [
        for (final e in next.entries)
          {
            'user': e.key.$1,
            'room': e.key.$2,
            'rate': e.value.$1,
            'powers': e.value.$2,
          },
      ];
      File('${file.path}.tmp')
        ..writeAsStringSync(jsonEncode(data), flush: true)
        ..renameSync(file.path);
    }
    _rooms = next;
  }

  List<double>? read(String user, String room, int rate) {
    final entry = _rooms[(user, room.trim())];
    return entry != null && entry.$1 == rate ? entry.$2 : null;
  }

  void clear(String user, String room) {
    _commit({..._rooms}..remove((user, room.trim())));
  }

  void update(
    String user,
    String room,
    int rate,
    List<List<double>> frames,
    int samplesPerFrame, {
    required bool allowed,
    required bool clipped,
    required bool interrupted,
  }) {
    if (!allowed || clipped || interrupted) throw StateError('未获授权、削波或中断');
    final name = room.trim();
    if (user.trim().isEmpty ||
        name.isEmpty ||
        name.runes.length > 40 ||
        rate <= 0 ||
        samplesPerFrame <= 0 ||
        frames.isEmpty ||
        frames.length * samplesPerFrame != 5 * rate) {
      throw ArgumentError('房间或五秒采样长度无效');
    }
    final bands = frames.first.length;
    if (bands == 0 ||
        frames.any(
          (frame) =>
              frame.length != bands || frame.any((v) => !v.isFinite || v < 0),
        )) {
      throw ArgumentError('频带功率无效');
    }
    final powers = List<double>.generate(bands, (i) {
      final values = frames.map((frame) => frame[i]).toList()..sort();
      final mid = values.length ~/ 2;
      if (values.length.isOdd) return values[mid];
      final low = values[mid - 1];
      return low + (values[mid] - low) / 2;
    });
    _commit({
      ..._rooms,
      (user, name): (rate, List<double>.unmodifiable(powers)),
    });
  }
}

class SemesterCalendar {
  static String forUtcMillis(int utcMillis) {
    final local = DateTime.fromMillisecondsSinceEpoch(
      utcMillis,
      isUtc: true,
    ).add(const Duration(hours: 8));
    if (local.month >= 2 && local.month < 8) return '${local.year}春';
    if (local.month >= 8) return '${local.year}秋';
    return '${local.year - 1}秋';
  }
}

class ScoreRecord {
  final String sessionId;
  final String semester;
  final int recordedAtUtcMillis;
  final String scoreVersion;
  final List<double?> values;
  final double? total;

  ScoreRecord({
    required this.sessionId,
    String? semester,
    required this.recordedAtUtcMillis,
    required this.scoreVersion,
    required List<double?> values,
    required this.total,
  }) : semester =
           semester ?? SemesterCalendar.forUtcMillis(recordedAtUtcMillis),
       values = List.unmodifiable(values) {
    if (sessionId.trim().isEmpty ||
        this.semester.trim().isEmpty ||
        recordedAtUtcMillis < 0 ||
        scoreVersion.trim().isEmpty ||
        this.values.length != 5 ||
        this.values.any(
          (value) =>
              value != null && (!value.isFinite || value < 0 || value > 100),
        ) ||
        (total != null && (!total!.isFinite || total! < 0 || total! > 100))) {
      throw ArgumentError('评分记录字段不合法');
    }
  }

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'semester': semester,
    'recordedAtUtcMillis': recordedAtUtcMillis,
    'scoreVersion': scoreVersion,
    'values': values,
    'total': total,
  };

  factory ScoreRecord.fromJson(Map<String, dynamic> json) {
    final rawValues = json['values'] as List<dynamic>;
    return ScoreRecord(
      sessionId: json['sessionId'] as String,
      semester:
          json['semester'] as String? ??
          (json['recordedAtUtcMillis'] == null ? '学期未知' : null),
      recordedAtUtcMillis: json['recordedAtUtcMillis'] as int? ?? 0,
      scoreVersion: json['scoreVersion'] as String,
      values: rawValues.map((value) => (value as num?)?.toDouble()).toList(),
      total: (json['total'] as num?)?.toDouble(),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ScoreRecord &&
      other.sessionId == sessionId &&
      other.semester == semester &&
      other.recordedAtUtcMillis == recordedAtUtcMillis &&
      other.scoreVersion == scoreVersion &&
      _sameValues(other.values, values) &&
      other.total == total;

  @override
  int get hashCode => Object.hashAll([
    sessionId,
    semester,
    recordedAtUtcMillis,
    scoreVersion,
    total,
    ...values,
  ]);

  static bool _sameValues(List<double?> left, List<double?> right) {
    if (left.length != right.length) return false;
    for (int i = 0; i < left.length; i++) {
      if (left[i] != right[i]) return false;
    }
    return true;
  }
}

class LibraryPiece {
  final String id;
  final String title;
  final int level;
  final String version;
  final String source;
  final String? musicXml;

  LibraryPiece({
    required this.id,
    required this.title,
    required this.level,
    required this.version,
    required this.source,
    this.musicXml,
  }) {
    if (id.trim().isEmpty ||
        title.trim().isEmpty ||
        level <= 0 ||
        version.trim().isEmpty ||
        source.trim().isEmpty) {
      throw ArgumentError('曲目字段不合法');
    }
  }
}

class PieceLibrary {
  final List<LibraryPiece> _pieces;

  PieceLibrary(Iterable<LibraryPiece> pieces)
    : _pieces = List.unmodifiable(pieces) {
    final keys = <(String, String)>{};
    for (final p in _pieces) {
      if (!keys.add((p.id, p.version))) throw ArgumentError('曲谱版本重复');
    }
  }

  PieceLibrary adding(LibraryPiece piece) => PieceLibrary([..._pieces, piece]);

  static Future<PieceLibrary> forApplication() async => load(await _catalog());
  Future<void> saveLocal() async => save(await _catalog());

  static Future<File> _catalog() async {
    final path = await const MethodChannel('cn.qinshengyin/storage')
        .invokeMethod<String>('getApplicationFilesPath');
    if (path == null || path.isEmpty) throw StateError('无法定位曲库');
    return File('$path/library.json');
  }

  static Future<PieceLibrary> load(File file) async {
    if (!await file.exists()) return PieceLibrary([]);
    final rows = jsonDecode(await file.readAsString()) as List;
    return PieceLibrary(
      rows.map(
        (row) => LibraryPiece(
          id: row['id'],
          title: row['title'],
          level: row['level'],
          version: row['version'],
          source: row['source'],
          musicXml: row['musicXml'],
        ),
      ),
    );
  }

  Future<void> save(File file) async {
    final data = [
      for (final p in _pieces)
        {
          'id': p.id,
          'title': p.title,
          'level': p.level,
          'version': p.version,
          'source': p.source,
          'musicXml': p.musicXml,
        },
    ];
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(data), flush: true);
    await temp.rename(file.path);
  }

  List<int> get levels => List.unmodifiable(
    _pieces.map((piece) => piece.level).toSet().toList()..sort(),
  );

  List<LibraryPiece> byLevel(int level) => List.unmodifiable(
    _pieces.where((piece) => piece.level == level).toList()
      ..sort((left, right) => left.title.compareTo(right.title)),
  );

  LibraryPiece? open(String id, String version) {
    for (final piece in _pieces) {
      if (piece.id == id && piece.version == version) return piece;
    }
    return null;
  }
}

class ScoreRepository {
  static const _channel = MethodChannel('cn.qinshengyin/storage');
  final Map<String, String>? _storage;
  final File? _file;

  ScoreRepository([Map<String, String>? storage])
    : _storage = storage ?? <String, String>{},
      _file = null;

  ScoreRepository.file(File file) : _storage = null, _file = file;

  static Future<ScoreRepository> forApplication() async {
    final path = await _channel.invokeMethod<String>('getApplicationFilesPath');
    return ScoreRepository.file(File('$path/scores.json'));
  }

  void save(ScoreRecord record) {
    final encoded = jsonEncode(record.toJson());
    final existing = read(record.sessionId);
    if (existing != null) {
      if (existing == record) return;
      throw StateError('同一会话的评分记录冲突，拒绝覆盖');
    }
    if (_storage != null) {
      _storage[record.sessionId] = encoded;
      return;
    }
    final values = _readFile();
    values[record.sessionId] = encoded;
    final file = _file!;
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(jsonEncode(values));
  }

  ScoreRecord? read(String sessionId) {
    final values = _storage ?? _readFile();
    final encoded = values[sessionId];
    if (encoded == null) return null;
    return ScoreRecord.fromJson(jsonDecode(encoded) as Map<String, dynamic>);
  }

  ScoreRecord? readLatest() {
    final values = _storage ?? _readFile();
    if (values.isEmpty) return null;
    return read(values.keys.last);
  }

  List<ScoreRecord> get allRecords {
    final values = _storage ?? _readFile();
    return values.values
        .map(
          (encoded) =>
              ScoreRecord.fromJson(jsonDecode(encoded) as Map<String, dynamic>),
        )
        .toList(growable: false);
  }

  Map<String, String> _readFile() {
    final file = _file!;
    if (!file.existsSync()) return <String, String>{};
    final decoded = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    return decoded.map((key, value) => MapEntry(key, value as String));
  }
}

class GrowthReport {
  final String semester;
  final int sessionCount;
  final List<double?> dimensionMeans;
  final List<int> dimensionSampleCounts;
  final List<ScoreRecord> recordsByTime;

  GrowthReport._(
    this.semester,
    this.sessionCount,
    List<double?> dimensionMeans,
    List<int> dimensionSampleCounts,
    List<ScoreRecord> recordsByTime,
  ) : dimensionMeans = List.unmodifiable(dimensionMeans),
      dimensionSampleCounts = List.unmodifiable(dimensionSampleCounts),
      recordsByTime = List.unmodifiable(recordsByTime);

  factory GrowthReport.fromRecords(
    String semester,
    Iterable<ScoreRecord> records,
    String Function(ScoreRecord) semesterOf,
  ) {
    final selected =
        records.where((record) => semesterOf(record) == semester).toList()
          ..sort(
            (a, b) => a.recordedAtUtcMillis.compareTo(b.recordedAtUtcMillis),
          );
    final sums = List<double>.filled(5, 0);
    final counts = List<int>.filled(5, 0);
    for (final record in selected) {
      for (var i = 0; i < 5; i++) {
        final value = record.values[i];
        if (value == null) continue;
        sums[i] += value;
        counts[i]++;
      }
    }
    return GrowthReport._(
      semester,
      selected.length,
      List<double?>.generate(
        5,
        (i) => counts[i] == 0 ? null : sums[i] / counts[i],
      ),
      counts,
      selected,
    );
  }
}

class RhythmTempoSegment {
  final double startBeat;
  final double beatsPerMinute;

  const RhythmTempoSegment({
    required this.startBeat,
    required this.beatsPerMinute,
  });
}

class RhythmTarget {
  final int onsetMillis;
  final int beatLengthMillis;
  final List<int> keyNumbers;

  RhythmTarget({
    required this.onsetMillis,
    required this.beatLengthMillis,
    List<int> keyNumbers = const [],
  }) : keyNumbers = List.unmodifiable(keyNumbers) {
    if (onsetMillis < 0 ||
        beatLengthMillis <= 0 ||
        keyNumbers.any((key) => key < 21 || key > 108)) {
      throw ArgumentError('谱面起点、拍长或键号不合法');
    }
  }

  static RhythmTarget atBeatPosition(
    double beatPosition,
    List<RhythmTempoSegment> segments, {
    List<int> keyNumbers = const [],
  }) {
    if (!beatPosition.isFinite || beatPosition < 0 || segments.isEmpty) {
      throw ArgumentError('拍位或速度分段不合法');
    }
    final ordered = List<RhythmTempoSegment>.of(segments)
      ..sort((left, right) => left.startBeat.compareTo(right.startBeat));
    if (ordered.first.startBeat != 0 ||
        ordered.any(
          (segment) =>
              !segment.startBeat.isFinite ||
              !segment.beatsPerMinute.isFinite ||
              segment.beatsPerMinute <= 0 ||
              segment.startBeat < 0,
        ) ||
        ordered.asMap().entries.any(
          (entry) =>
              entry.key > 0 &&
              entry.value.startBeat == ordered[entry.key - 1].startBeat,
        )) {
      throw ArgumentError('速度分段必须从第0拍开始且拍点、速度有效');
    }
    var elapsedMillis = 0.0;
    for (var index = 0; index < ordered.length; index++) {
      final segment = ordered[index];
      if (beatPosition <= segment.startBeat) break;
      final segmentEnd = index + 1 < ordered.length
          ? ordered[index + 1].startBeat
          : beatPosition;
      final end = min(beatPosition, segmentEnd);
      if (end > segment.startBeat) {
        elapsedMillis +=
            (end - segment.startBeat) * 60000 / segment.beatsPerMinute;
      }
      if (beatPosition <= segmentEnd) break;
    }
    final activeSegment = ordered.lastWhere(
      (segment) => segment.startBeat <= beatPosition,
    );
    return RhythmTarget(
      onsetMillis: elapsedMillis.round(),
      beatLengthMillis: (60000 / activeSegment.beatsPerMinute).round(),
      keyNumbers: keyNumbers,
    );
  }
}

class RhythmMatch {
  final int targetIndex;
  final int originalOnsetMillis;
  final int correctedOnsetMillis;
  final int deviationMillis;
  final int beatLengthMillis;
  final List<int> playedKeyNumbers;
  final double keyDissimilarity;

  RhythmMatch({
    required this.targetIndex,
    required this.originalOnsetMillis,
    required this.correctedOnsetMillis,
    required this.deviationMillis,
    required this.beatLengthMillis,
    required List<int> playedKeyNumbers,
    required this.keyDissimilarity,
  }) : playedKeyNumbers = List.unmodifiable(playedKeyNumbers);
}

class RhythmAlignmentResult {
  final List<RhythmMatch> matches;
  final List<int> missedTargetIndices;
  final List<int> extraOnsetMillis;
  final double totalCost;

  RhythmAlignmentResult({
    required List<RhythmMatch> matches,
    required List<int> missedTargetIndices,
    required List<int> extraOnsetMillis,
    required this.totalCost,
  }) : matches = List.unmodifiable(matches),
       missedTargetIndices = List.unmodifiable(missedTargetIndices),
       extraOnsetMillis = List.unmodifiable(extraOnsetMillis);
}

class RhythmAlignment {
  static RhythmAlignmentResult align(
    List<RhythmTarget> targets,
    List<int> onsetMillis, {
    required int calibrationDelayMillis,
    List<List<int>> playedKeyGroups = const [],
  }) {
    if (targets.any(
          (target) => target.onsetMillis < 0 || target.beatLengthMillis <= 0,
        ) ||
        onsetMillis.any((onset) => onset < 0) ||
        (onsetMillis.length > 1 &&
            List.generate(
              onsetMillis.length - 1,
              (index) => index,
            ).any((index) => onsetMillis[index] > onsetMillis[index + 1])) ||
        (playedKeyGroups.isNotEmpty &&
            playedKeyGroups.length != onsetMillis.length) ||
        playedKeyGroups.any(
          (group) => group.any((key) => key < 21 || key > 108),
        )) {
      throw ArgumentError('起音和拍长必须为有效、非递减的时间');
    }
    final rows = targets.length + 1;
    final columns = onsetMillis.length + 1;
    final costs = List<List<double>>.generate(
      rows,
      (_) => List<double>.filled(columns, double.infinity),
    );
    final operations = List<List<int>>.generate(
      rows,
      (_) => List<int>.filled(columns, -1),
    );
    costs[0][0] = 0;
    for (var targetIndex = 0; targetIndex < rows; targetIndex++) {
      for (var onsetIndex = 0; onsetIndex < columns; onsetIndex++) {
        final current = costs[targetIndex][onsetIndex];
        if (!current.isFinite) continue;
        if (targetIndex < targets.length &&
            current + 1 < costs[targetIndex + 1][onsetIndex]) {
          costs[targetIndex + 1][onsetIndex] = current + 1;
          operations[targetIndex + 1][onsetIndex] = 1;
        }
        if (onsetIndex < onsetMillis.length &&
            current + 1 < costs[targetIndex][onsetIndex + 1]) {
          costs[targetIndex][onsetIndex + 1] = current + 1;
          operations[targetIndex][onsetIndex + 1] = 2;
        }
        if (targetIndex < targets.length && onsetIndex < onsetMillis.length) {
          final target = targets[targetIndex];
          final deviation =
              onsetMillis[onsetIndex] -
              calibrationDelayMillis -
              target.onsetMillis;
          final playedKeys = playedKeyGroups.isEmpty
              ? const <int>[]
              : playedKeyGroups[onsetIndex];
          final keyDissimilarity = _keyDissimilarity(
            target.keyNumbers,
            playedKeys,
          );
          final matchCost =
              deviation.abs() / target.beatLengthMillis + keyDissimilarity;
          if (current + matchCost < costs[targetIndex + 1][onsetIndex + 1]) {
            costs[targetIndex + 1][onsetIndex + 1] = current + matchCost;
            operations[targetIndex + 1][onsetIndex + 1] = 0;
          }
        }
      }
    }

    final matches = <RhythmMatch>[];
    final missed = <int>[];
    final extras = <int>[];
    var targetIndex = targets.length;
    var onsetIndex = onsetMillis.length;
    while (targetIndex > 0 || onsetIndex > 0) {
      final operation = operations[targetIndex][onsetIndex];
      if (operation == 0) {
        final target = targets[targetIndex - 1];
        final originalOnset = onsetMillis[onsetIndex - 1];
        final correctedOnset = originalOnset - calibrationDelayMillis;
        matches.add(
          RhythmMatch(
            targetIndex: targetIndex - 1,
            originalOnsetMillis: originalOnset,
            correctedOnsetMillis: correctedOnset,
            deviationMillis: correctedOnset - target.onsetMillis,
            beatLengthMillis: target.beatLengthMillis,
            playedKeyNumbers: playedKeyGroups.isEmpty
                ? const <int>[]
                : playedKeyGroups[onsetIndex - 1],
            keyDissimilarity: _keyDissimilarity(
              target.keyNumbers,
              playedKeyGroups.isEmpty
                  ? const <int>[]
                  : playedKeyGroups[onsetIndex - 1],
            ),
          ),
        );
        targetIndex--;
        onsetIndex--;
      } else if (operation == 1) {
        missed.add(targetIndex - 1);
        targetIndex--;
      } else if (operation == 2) {
        extras.add(onsetMillis[onsetIndex - 1]);
        onsetIndex--;
      } else {
        throw StateError('节拍对齐回溯失败');
      }
    }
    return RhythmAlignmentResult(
      matches: matches.reversed.toList(),
      missedTargetIndices: missed.reversed.toList(),
      extraOnsetMillis: extras.reversed.toList(),
      totalCost: costs.last.last,
    );
  }

  static double _keyDissimilarity(List<int> targetKeys, List<int> playedKeys) {
    if (targetKeys.isEmpty && playedKeys.isEmpty) return 0;
    final targetSet = targetKeys.toSet();
    final playedSet = playedKeys.toSet();
    final intersection = targetSet.intersection(playedSet).length;
    final union = targetSet.union(playedSet).length;
    return 1 - intersection / union;
  }
}

class RhythmSectionStability {
  final int measureNumber;
  final int onsetCount;
  final double? populationStandardDeviationMillis;
  final bool isDetermined;
  final bool shouldPracticeSlowly;

  const RhythmSectionStability({
    required this.measureNumber,
    required this.onsetCount,
    required this.populationStandardDeviationMillis,
    required this.isDetermined,
    required this.shouldPracticeSlowly,
  });
}

class RhythmStabilityReport {
  final List<RhythmSectionStability> sections;

  RhythmStabilityReport(List<RhythmSectionStability> sections)
    : sections = List.unmodifiable(sections);

  List<int> get slowPracticeMeasureNumbers => List.unmodifiable(
    sections
        .where((section) => section.shouldPracticeSlowly)
        .map((section) => section.measureNumber),
  );
}

class RhythmStability {
  static RhythmStabilityReport analyze(
    Map<int, List<int>> deviationsByMeasure,
  ) {
    if (deviationsByMeasure.keys.any((measure) => measure <= 0)) {
      throw ArgumentError('小节号必须为正整数');
    }
    final sections = deviationsByMeasure.entries.toList()
      ..sort((left, right) => left.key.compareTo(right.key));
    return RhythmStabilityReport(
      sections.map((entry) {
        final deviations = entry.value;
        if (deviations.length < 2) {
          return RhythmSectionStability(
            measureNumber: entry.key,
            onsetCount: deviations.length,
            populationStandardDeviationMillis: null,
            isDetermined: false,
            shouldPracticeSlowly: false,
          );
        }
        final mean =
            deviations.reduce((sum, value) => sum + value) / deviations.length;
        final variance =
            deviations
                .map((value) => (value - mean) * (value - mean))
                .reduce((sum, value) => sum + value) /
            deviations.length;
        final standardDeviation = sqrt(variance);
        return RhythmSectionStability(
          measureNumber: entry.key,
          onsetCount: deviations.length,
          populationStandardDeviationMillis: standardDeviation,
          isDetermined: true,
          shouldPracticeSlowly: standardDeviation > 80,
        );
      }).toList(),
    );
  }
}

class StrengthWindow {
  final double rms;
  final List<double> envelope;
  final int envelopeSampleIntervalMillis;
  final bool isClipped;

  StrengthWindow({
    required this.rms,
    required this.envelope,
    required this.envelopeSampleIntervalMillis,
    this.isClipped = false,
  }) {
    if (rms < 0 ||
        envelopeSampleIntervalMillis <= 0 ||
        envelope.any((sample) => sample < 0 || sample > 1)) {
      throw ArgumentError('力度窗输入不合法');
    }
  }
}

class StrengthWindowResult {
  final double? loudnessDb;
  final int? riseTimeMillis;
  final bool isReliable;

  const StrengthWindowResult({
    required this.loudnessDb,
    required this.riseTimeMillis,
    required this.isReliable,
  });
}

class StrengthAnalysisReport {
  final List<StrengthWindowResult> windows;
  final List<double> adjacentLoudnessDifferencesDb;
  final double? dynamicRangeDb;

  StrengthAnalysisReport({
    required List<StrengthWindowResult> windows,
    required List<double> adjacentLoudnessDifferencesDb,
    required this.dynamicRangeDb,
  }) : windows = List.unmodifiable(windows),
       adjacentLoudnessDifferencesDb = List.unmodifiable(
         adjacentLoudnessDifferencesDb,
       );
}

class StrengthAnalysis {
  static StrengthWindowResult pcm16At16k(List<int> samples) {
    if (samples.length != 1600) throw ArgumentError('需要100毫秒音频');
    var energy = 0, peak = 0;
    var clipped = false;
    final envelope = <int>[];
    for (var i = 0; i < samples.length; i++) {
      final x = samples[i];
      energy += x * x;
      clipped = clipped || x >= 32767 || x <= -32768;
      peak = max(peak, x.abs());
      if (i % 16 == 15) {
        envelope.add(peak);
        peak = 0;
      }
    }
    final scale = max(1, envelope.reduce(max));
    return analyze([
      StrengthWindow(
        rms: sqrt(energy / samples.length) / 32768,
        envelope: [for (final p in envelope) p / scale],
        envelopeSampleIntervalMillis: 1,
        isClipped: clipped,
      ),
    ]).windows.single;
  }

  static StrengthAnalysisReport analyze(List<StrengthWindow> input) {
    final results = input.map((window) {
      final reliable = !window.isClipped && window.rms > 0;
      if (!reliable) {
        return const StrengthWindowResult(
          loudnessDb: null,
          riseTimeMillis: null,
          isReliable: false,
        );
      }
      final lowIndex = window.envelope.indexWhere((sample) => sample >= 0.1);
      final highIndex = window.envelope.indexWhere((sample) => sample >= 0.9);
      return StrengthWindowResult(
        loudnessDb: 20 * log(window.rms) / ln10,
        riseTimeMillis: lowIndex >= 0 && highIndex >= lowIndex
            ? (highIndex - lowIndex) * window.envelopeSampleIntervalMillis
            : null,
        isReliable: true,
      );
    }).toList();
    final reliableLoudness = results
        .where((result) => result.isReliable)
        .map((result) => result.loudnessDb!)
        .toList();
    final differences = <double>[];
    for (var index = 1; index < reliableLoudness.length; index++) {
      differences.add(
        (reliableLoudness[index] - reliableLoudness[index - 1]).abs(),
      );
    }
    return StrengthAnalysisReport(
      windows: results,
      adjacentLoudnessDifferencesDb: differences,
      dynamicRangeDb: reliableLoudness.length < 2
          ? null
          : reliableLoudness.reduce(max) - reliableLoudness.reduce(min),
    );
  }
}

class PracticeAttempt {
  final String scoreVersion;
  final int startMeasure;
  final int endMeasure;
  final String scaleTag;
  final String rhythmTag;
  final bool hasError;

  PracticeAttempt({
    required this.scoreVersion,
    required this.startMeasure,
    required this.endMeasure,
    required this.scaleTag,
    required this.rhythmTag,
    required this.hasError,
  }) {
    if (scoreVersion.trim().isEmpty ||
        startMeasure <= 0 ||
        endMeasure < startMeasure ||
        scaleTag.trim().isEmpty ||
        rhythmTag.trim().isEmpty) {
      throw ArgumentError('练习记录字段不合法');
    }
  }
}

class ReinforcementItem {
  final int startMeasure;
  final int endMeasure;
  final String scaleTag;
  final String rhythmTag;
  final int errorCount;
  final int attemptCount;

  ReinforcementItem({
    required this.startMeasure,
    required this.endMeasure,
    required this.scaleTag,
    required this.rhythmTag,
    required this.errorCount,
    required this.attemptCount,
  });

  double get errorRate => errorCount / attemptCount;
}

class ReinforcementPlan {
  final String scoreVersion;
  final int startMeasure;
  final int endMeasure;
  final List<ReinforcementItem> items;

  ReinforcementPlan._(
    this.scoreVersion,
    this.startMeasure,
    this.endMeasure,
    List<ReinforcementItem> items,
  ) : items = List.unmodifiable(items);

  factory ReinforcementPlan.fromAttempts(
    Iterable<PracticeAttempt> attempts, {
    required String scoreVersion,
    required int startMeasure,
    required int endMeasure,
  }) {
    if (scoreVersion.trim().isEmpty ||
        startMeasure <= 0 ||
        endMeasure < startMeasure) {
      throw ArgumentError('循环区间不合法');
    }
    final groups = <String, List<PracticeAttempt>>{};
    for (final attempt in attempts) {
      if (attempt.scoreVersion != scoreVersion ||
          attempt.startMeasure < startMeasure ||
          attempt.endMeasure > endMeasure) {
        continue;
      }
      final key =
          '${attempt.startMeasure}|${attempt.endMeasure}|${attempt.scaleTag}|${attempt.rhythmTag}';
      groups.putIfAbsent(key, () => <PracticeAttempt>[]).add(attempt);
    }
    final items =
        groups.values
            .where((group) => group.length >= 2)
            .map(
              (group) => ReinforcementItem(
                startMeasure: group.first.startMeasure,
                endMeasure: group.first.endMeasure,
                scaleTag: group.first.scaleTag,
                rhythmTag: group.first.rhythmTag,
                errorCount: group.where((attempt) => attempt.hasError).length,
                attemptCount: group.length,
              ),
            )
            .toList()
          ..sort((left, right) {
            final errorRateOrder = right.errorRate.compareTo(left.errorRate);
            if (errorRateOrder != 0) return errorRateOrder;
            final sampleOrder = right.attemptCount.compareTo(left.attemptCount);
            if (sampleOrder != 0) return sampleOrder;
            return left.startMeasure.compareTo(right.startMeasure);
          });
    return ReinforcementPlan._(scoreVersion, startMeasure, endMeasure, items);
  }
}

class ReinforcementPlanRepository {
  static const _channel = MethodChannel('cn.qinshengyin/storage');
  final File? _file;
  final Map<String, String> _storage;

  ReinforcementPlanRepository._(this._file, this._storage);

  ReinforcementPlanRepository([Map<String, String>? storage])
    : this._(null, storage ?? <String, String>{});

  ReinforcementPlanRepository.file(File file)
    : this._(file, <String, String>{});

  static Future<ReinforcementPlanRepository> forApplication() async {
    final path = await _channel.invokeMethod<String>('getApplicationFilesPath');
    return ReinforcementPlanRepository.file(
      File('$path/reinforcement-plans.json'),
    );
  }

  void save(ReinforcementPlan plan) {
    final values = _readAll();
    values[plan.scoreVersion] = jsonEncode({
      'scoreVersion': plan.scoreVersion,
      'startMeasure': plan.startMeasure,
      'endMeasure': plan.endMeasure,
      'items': plan.items
          .map(
            (item) => {
              'startMeasure': item.startMeasure,
              'endMeasure': item.endMeasure,
              'scaleTag': item.scaleTag,
              'rhythmTag': item.rhythmTag,
              'errorCount': item.errorCount,
              'attemptCount': item.attemptCount,
            },
          )
          .toList(),
    });
    if (_file == null) {
      _storage
        ..clear()
        ..addAll(values);
      return;
    }
    _file.parent.createSync(recursive: true);
    _file.writeAsStringSync(jsonEncode(values));
  }

  ReinforcementPlan? read(String scoreVersion) {
    final encoded = _readAll()[scoreVersion];
    if (encoded == null) return null;
    final json = jsonDecode(encoded) as Map<String, dynamic>;
    final items = (json['items'] as List<dynamic>).map((raw) {
      final item = raw as Map<String, dynamic>;
      return ReinforcementItem(
        startMeasure: item['startMeasure'] as int,
        endMeasure: item['endMeasure'] as int,
        scaleTag: item['scaleTag'] as String,
        rhythmTag: item['rhythmTag'] as String,
        errorCount: item['errorCount'] as int,
        attemptCount: item['attemptCount'] as int,
      );
    }).toList();
    return ReinforcementPlan._(
      json['scoreVersion'] as String,
      json['startMeasure'] as int,
      json['endMeasure'] as int,
      items,
    );
  }

  Map<String, String> _readAll() {
    if (_file == null) return Map<String, String>.of(_storage);
    if (!_file.existsSync()) return <String, String>{};
    final decoded =
        jsonDecode(_file.readAsStringSync()) as Map<String, dynamic>;
    return decoded.map((key, value) => MapEntry(key, value as String));
  }
}

class PitchComparisonResult {
  final double? cents;
  final int targetKeyNumber;
  final int? detectedKeyNumber;
  final int? semitoneOffset;

  const PitchComparisonResult({
    required this.cents,
    required this.targetKeyNumber,
    required this.detectedKeyNumber,
    required this.semitoneOffset,
  });
}

class PitchComparison {
  static double? yin16k(List<int> pcm) {
    if (pcm.length != 1600) throw ArgumentError('需要100毫秒16kHz音频');
    // 高音每周期仅几个采样点；仅在单正弦递推残差足够小时使用相邻样本估频。
    double power = 0, cross = 0, adjacent = 0;
    for (var i = 1; i < pcm.length - 1; i++) {
      final x = pcm[i], s = pcm[i - 1] + pcm[i + 1];
      power += x * x;
      cross += x * s;
      adjacent += s * s;
    }
    if (power == 0) return null;
    final cosine = cross / (2 * power);
    if (cosine < 0.71 &&
        cosine >= -1 &&
        adjacent - cross * cross / power < 0.0001 * power) {
      final high = acos(cosine) * 16000 / (2 * pi);
      return high <= 4310 ? high : null;
    }
    final diff = List.filled(602, 1.0);
    var total = 0.0;
    for (var lag = 1; lag < diff.length; lag++) {
      var energy = 0.0;
      for (var i = 0; i < 960; i++) {
        final d = pcm[i] - pcm[i + lag];
        energy += d * d;
      }
      total += energy;
      if (total == 0) continue;
      diff[lag] = energy * lag / total;
      final k = lag - 1;
      if (k < 4 ||
          diff[k] >= 0.15 ||
          diff[k] > diff[k - 1] ||
          diff[k] >= diff[lag]) {
        continue;
      }
      final delta =
          (diff[k - 1] - diff[lag]) /
          (2 * (diff[k - 1] + diff[lag] - 2 * diff[k]));
      final hz = 16000 / (k + delta);
      return hz >= 26.7 && hz <= 4310 ? hz : null;
    }
    return null;
  }

  static PitchComparisonResult compare(
    double targetFrequencyHz,
    double? detectedFrequencyHz,
  ) {
    if (!targetFrequencyHz.isFinite || targetFrequencyHz <= 0) {
      throw ArgumentError('目标频率必须为正有限数');
    }
    final targetKeyNumber = (69 + 12 * log(targetFrequencyHz / 440) / ln2)
        .round();
    if (detectedFrequencyHz == null ||
        !detectedFrequencyHz.isFinite ||
        detectedFrequencyHz <= 0) {
      return PitchComparisonResult(
        cents: null,
        targetKeyNumber: targetKeyNumber,
        detectedKeyNumber: null,
        semitoneOffset: null,
      );
    }
    final cents = 1200 * log(detectedFrequencyHz / targetFrequencyHz) / ln2;
    final detectedKeyNumber = (69 + 12 * log(detectedFrequencyHz / 440) / ln2)
        .round();
    return PitchComparisonResult(
      cents: cents,
      targetKeyNumber: targetKeyNumber,
      detectedKeyNumber: detectedKeyNumber,
      semitoneOffset: detectedKeyNumber - targetKeyNumber,
    );
  }
}

class ChordComparisonResult {
  final List<int> correctKeys;
  final List<(int targetKeyNumber, int playedKeyNumber)> matches;
  final List<int> missedKeys;
  final List<int> extraKeys;

  ChordComparisonResult({
    required List<int> correctKeys,
    required List<(int targetKeyNumber, int playedKeyNumber)> matches,
    required List<int> missedKeys,
    required List<int> extraKeys,
  }) : correctKeys = List.unmodifiable(correctKeys),
       matches = List.unmodifiable(matches),
       missedKeys = List.unmodifiable(missedKeys),
       extraKeys = List.unmodifiable(extraKeys);
}

class ChordComparison {
  static ChordComparisonResult compare(
    List<int> targetKeyNumbers,
    List<int> playedKeyNumbers,
  ) {
    if (targetKeyNumbers.any((key) => key < 21 || key > 108) ||
        playedKeyNumbers.any((key) => key < 21 || key > 108)) {
      throw ArgumentError('钢琴键号必须在21至108之间');
    }
    final targets = List<int>.of(targetKeyNumbers);
    final played = List<int>.of(playedKeyNumbers);
    final correctKeys = <int>[];
    for (final key in List<int>.of(targets)) {
      final index = played.indexOf(key);
      if (index < 0) continue;
      correctKeys.add(key);
      targets.remove(key);
      played.removeAt(index);
    }

    targets.sort();
    played.sort();
    final pairs = <(int target, int played)>[];
    if (targets.length <= played.length) {
      final costs = List<List<int>>.generate(
        targets.length + 1,
        (_) => List<int>.filled(played.length + 1, 0),
      );
      for (
        var targetIndex = targets.length - 1;
        targetIndex >= 0;
        targetIndex--
      ) {
        costs[targetIndex][played.length] = 1 << 30;
        for (
          var playedIndex = played.length - 1;
          playedIndex >= 0;
          playedIndex--
        ) {
          costs[targetIndex][playedIndex] = min(
            (targets[targetIndex] - played[playedIndex]).abs() +
                costs[targetIndex + 1][playedIndex + 1],
            costs[targetIndex][playedIndex + 1],
          );
        }
      }
      var targetIndex = 0;
      var playedIndex = 0;
      while (targetIndex < targets.length) {
        final matchCost =
            (targets[targetIndex] - played[playedIndex]).abs() +
            costs[targetIndex + 1][playedIndex + 1];
        if (matchCost <= costs[targetIndex][playedIndex + 1]) {
          pairs.add((targets[targetIndex], played[playedIndex]));
          targetIndex++;
        }
        playedIndex++;
      }
    } else {
      final costs = List<List<int>>.generate(
        played.length + 1,
        (_) => List<int>.filled(targets.length + 1, 0),
      );
      for (
        var playedIndex = played.length - 1;
        playedIndex >= 0;
        playedIndex--
      ) {
        costs[playedIndex][targets.length] = 1 << 30;
        for (
          var targetIndex = targets.length - 1;
          targetIndex >= 0;
          targetIndex--
        ) {
          costs[playedIndex][targetIndex] = min(
            (targets[targetIndex] - played[playedIndex]).abs() +
                costs[playedIndex + 1][targetIndex + 1],
            costs[playedIndex][targetIndex + 1],
          );
        }
      }
      var playedIndex = 0;
      var targetIndex = 0;
      while (playedIndex < played.length) {
        final matchCost =
            (targets[targetIndex] - played[playedIndex]).abs() +
            costs[playedIndex + 1][targetIndex + 1];
        if (matchCost <= costs[playedIndex][targetIndex + 1]) {
          pairs.add((targets[targetIndex], played[playedIndex]));
          playedIndex++;
        }
        targetIndex++;
      }
    }
    final matchedTargets = pairs.map((pair) => pair.$1).toSet();
    final matchedPlayed = pairs.map((pair) => pair.$2).toSet();
    correctKeys.sort();
    return ChordComparisonResult(
      correctKeys: correctKeys,
      matches: pairs,
      missedKeys: targets
          .where((key) => !matchedTargets.contains(key))
          .toList(),
      extraKeys: played.where((key) => !matchedPlayed.contains(key)).toList(),
    );
  }
}

class Rubric {
  final String version;
  final List<int> weights;
  Rubric(this.version, List<int> percentages)
    : weights = List.unmodifiable(percentages) {
    if (version.trim().isEmpty ||
        weights.length != 5 ||
        weights.any((x) => x < 0) ||
        weights.reduce((a, b) => a + b) != 100) {
      throw ArgumentError('五项权重合计应为100且版本不能为空');
    }
  }
  double combine(List<double> scores) {
    if (scores.length != 5 ||
        scores.any((x) => !x.isFinite || x < 0 || x > 100)) {
      throw ArgumentError('各维度应为0至100分');
    }
    double sum = 0;
    for (int i = 0; i < 5; i++) {
      sum += scores[i] * weights[i];
    }
    return (sum / 10).round() / 10;
  }

  ({List<double?> values, double? total}) evaluate(
    int targets,
    int played,
    int paired,
    int correct,
    List<(int, int)> timing,
    List<bool> contrasts,
  ) {
    if (targets <= 0 ||
        played < 0 ||
        paired > min(targets, played) ||
        correct < 0 ||
        correct > paired ||
        timing.length > paired ||
        (paired > 0 && timing.isEmpty)) {
      throw ArgumentError('配对统计不一致');
    }
    double rhythm = 0;
    int fluent = 0;
    for (int i = 0; i < timing.length; i++) {
      final (offset, beat) = timing[i];
      if (beat <= 0) throw ArgumentError('拍长必须为正');
      rhythm += max(0, 1 - offset.abs() / beat);
      if (i > 0 && offset - timing[i - 1].$1 <= beat) fluent++;
    }
    final values = List<double?>.unmodifiable([
      100 * correct / max(targets, played),
      timing.isEmpty ? null : 100 * rhythm / timing.length,
      timing.length < 2 ? null : 100 * fluent / (timing.length - 1),
      100 * paired / targets,
      contrasts.isEmpty
          ? null
          : 100 * contrasts.where((v) => v).length / contrasts.length,
    ]);
    return (
      values: values,
      total: values.contains(null) ? null : combine(values.cast<double>()),
    );
  }
}
