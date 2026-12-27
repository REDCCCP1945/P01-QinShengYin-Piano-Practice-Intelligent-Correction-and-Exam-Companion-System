import 'dart:convert';

class ScoreEvent {
  final int measure;
  final int onsetQuarterUnits;
  final int durationQuarterUnits;
  final int divisions;
  final int? keyNumber;
  final int? fingering;
  final bool isRest;
  final String partId;

  const ScoreEvent({
    required this.measure,
    required this.onsetQuarterUnits,
    required this.durationQuarterUnits,
    required this.divisions,
    required this.keyNumber,
    required this.fingering,
    required this.isRest,
    required this.partId,
  });
}

class ImportedScore {
  final String title;
  final Map<String, String> parts;
  final List<ScoreEvent> events;

  List<int>? targetsAt(int ms, int bpm, {Set<int>? measures}) {
    if (ms < 0 || bpm <= 0) throw ArgumentError('时间或速度无效');
    final keys = <int>{};
    var ended = true;
    for (final e in events) {
      final position = ms * bpm * e.divisions;
      if (position >= (e.onsetQuarterUnits + e.durationQuarterUnits) * 60000) {
        continue;
      }
      ended = false;
      if (position >= e.onsetQuarterUnits * 60000) {
        measures?.add(e.measure);
        if (!e.isRest) keys.add(e.keyNumber!);
      }
    }
    return ended ? null : keys.toList();
  }

  ImportedScore({
    required this.title,
    required Map<String, String> parts,
    required List<ScoreEvent> events,
  }) : parts = Map.unmodifiable(parts),
       events = List.unmodifiable(events);
}

class MusicXmlImporter {
  static ImportedScore parse(String source) {
    if (source.trim().isEmpty ||
        source.contains('<!DOCTYPE') ||
        source.contains('<!ENTITY')) {
      throw const FormatException('空谱面或含有禁止的 XML 声明');
    }
    final document = _XmlParser(source).parse();
    if (document.name != 'score-partwise') {
      throw const FormatException('仅支持 MusicXML score-partwise');
    }
    final partList = document.children
        .where((node) => node.name == 'part-list')
        .toList();
    final scoreParts = partList.isEmpty
        ? <_XmlNode>[]
        : partList.single.children
              .where((node) => node.name == 'score-part')
              .toList();
    if (scoreParts.isEmpty) throw const FormatException('谱面缺少声部定义');
    final parts = <String, String>{};
    for (final part in scoreParts) {
      final id = part.attributes['id'];
      final name = part.children
          .where((node) => node.name == 'part-name')
          .firstOrNull
          ?.text
          .trim();
      if (id == null ||
          id.isEmpty ||
          name == null ||
          name.isEmpty ||
          parts.containsKey(id)) {
        throw const FormatException('声部定义无效或重复');
      }
      parts[id] = name;
    }
    final scoreTitle = document.children
        .where((node) => node.name == 'work')
        .firstOrNull
        ?.children
        .where((node) => node.name == 'work-title')
        .firstOrNull
        ?.text
        .trim();
    final events = <ScoreEvent>[];
    final partNodes = document.children
        .where((node) => node.name == 'part')
        .toList();
    final seenParts = <String>{};
    for (final part in partNodes) {
      final partId = part.attributes['id'];
      if (partId == null ||
          !parts.containsKey(partId) ||
          !seenParts.add(partId)) {
        throw const FormatException('曲谱声部引用无效或重复');
      }
      var divisions = 1;
      var scale = 1;
      var measureNumber = 0;
      var measureStart = 0;
      var cursor = 0;
      for (final measure in part.children.where(
        (node) => node.name == 'measure',
      )) {
        measureNumber++;
        final explicitNumber = measure.attributes['number'];
        final parsedNumber = explicitNumber == null
            ? measureNumber
            : int.tryParse(explicitNumber);
        if (parsedNumber == null || parsedNumber <= 0) {
          throw const FormatException('小节编号无效');
        }
        measureStart = measureStart < cursor ? cursor : measureStart;
        cursor = measureStart;
        var furthest = cursor;
        int? chordStart;
        for (final child in measure.children) {
          if (child.name == 'attributes') {
            final value = child.children
                .where((node) => node.name == 'divisions')
                .firstOrNull
                ?.text
                .trim();
            if (value != null) {
              final parsed = int.tryParse(value);
              if (parsed == null || parsed <= 0) {
                throw const FormatException('divisions 必须为正整数');
              }
              final factor = parsed ~/ divisions.gcd(parsed);
              if (divisions > 2147483647 ~/ factor) {
                throw const FormatException('合并后的时间分辨率过高');
              }
              divisions *= factor;
              scale = divisions ~/ parsed;
              cursor *= factor;
              measureStart *= factor;
              furthest *= factor;
              if (chordStart != null) chordStart *= factor;
            }
          } else if (child.name == 'backup' || child.name == 'forward') {
            final duration = _integerChild(child, 'duration');
            if (duration < 0) {
              throw const FormatException('backup/forward 时值不能为负数');
            }
            chordStart = null;
            final delta = duration * scale;
            cursor += child.name == 'backup' ? -delta : delta;
            if (cursor < measureStart) {
              throw const FormatException('backup 超出小节起点');
            }
            if (cursor > furthest) furthest = cursor;
          } else if (child.name == 'note') {
            final duration = _integerChild(child, 'duration') * scale;
            if (duration <= 0) throw const FormatException('音符时值必须为正整数');
            final isRest = child.children.any((node) => node.name == 'rest');
            final pitch = child.children
                .where((node) => node.name == 'pitch')
                .firstOrNull;
            final keyNumber = isRest ? null : _midiKey(pitch);
            final chord = child.children.any((node) => node.name == 'chord');
            if (!chord) {
              chordStart = isRest ? null : cursor;
            } else if (isRest ||
                chordStart == null ||
                duration > cursor - chordStart) {
              throw const FormatException('和弦缺少起始音或时值无效');
            }
            final notations = child.children
                .where((node) => node.name == 'notations')
                .firstOrNull;
            final fingeringText = notations?.children
                .where((node) => node.name == 'technical')
                .expand((node) => node.children)
                .where((node) => node.name == 'fingering')
                .firstOrNull
                ?.text
                .trim();
            final fingering = fingeringText == null
                ? null
                : int.tryParse(fingeringText);
            if (fingeringText != null &&
                (fingering == null || fingering < 1 || fingering > 5)) {
              throw const FormatException('指法必须为1至5');
            }
            final voice = child.children
                .where((node) => node.name == 'voice')
                .firstOrNull
                ?.text
                .trim();
            final staff = child.children
                .where((node) => node.name == 'staff')
                .firstOrNull
                ?.text
                .trim();
            final eventPart =
                '$partId${voice == null ? '' : ':v$voice'}${staff == null ? '' : ':s$staff'}';
            events.add(
              ScoreEvent(
                measure: parsedNumber,
                onsetQuarterUnits: chordStart ?? cursor,
                durationQuarterUnits: duration,
                divisions: divisions,
                keyNumber: keyNumber,
                fingering: fingering,
                isRest: isRest,
                partId: eventPart,
              ),
            );
            if (!chord) {
              cursor += duration;
            }
            if (cursor > furthest) furthest = cursor;
          }
        }
        measureStart = furthest;
        cursor = furthest;
      }
    }
    if (seenParts.length != parts.length || events.isEmpty) {
      throw const FormatException('谱面声部不完整或没有音符事件');
    }
    return ImportedScore(
      title: scoreTitle?.isNotEmpty == true ? scoreTitle! : '未命名曲谱',
      parts: parts,
      events: events,
    );
  }

  static int _integerChild(_XmlNode node, String name) {
    final text = node.children
        .where((child) => child.name == name)
        .firstOrNull
        ?.text
        .trim();
    final value = text == null ? null : int.tryParse(text);
    if (value == null) throw FormatException('$name 必须为整数');
    return value;
  }

  static int _midiKey(_XmlNode? pitch) {
    if (pitch == null) throw const FormatException('非休止音符缺少 pitch');
    final step = pitch.children
        .where((node) => node.name == 'step')
        .firstOrNull
        ?.text
        .trim();
    final octaveText = pitch.children
        .where((node) => node.name == 'octave')
        .firstOrNull
        ?.text
        .trim();
    final alterText =
        pitch.children
            .where((node) => node.name == 'alter')
            .firstOrNull
            ?.text
            .trim() ??
        '0';
    const semitones = {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11};
    final octave = octaveText == null ? null : int.tryParse(octaveText);
    final alter = int.tryParse(alterText);
    if (step == null ||
        !semitones.containsKey(step) ||
        octave == null ||
        alter == null) {
      throw const FormatException('pitch 无效');
    }
    final key = (octave + 1) * 12 + semitones[step]! + alter;
    if (key < 21 || key > 108) throw const FormatException('键号超出钢琴范围');
    return key;
  }
}

class _XmlNode {
  final String name;
  final Map<String, String> attributes;
  final List<_XmlNode> children = [];
  final StringBuffer _text = StringBuffer();
  _XmlNode(this.name, this.attributes);
  String get text => _text.toString();
}

class _XmlParser {
  final String source;
  int index = 0;
  _XmlParser(this.source);

  _XmlNode parse() {
    final stack = <_XmlNode>[];
    _XmlNode? root;
    while (index < source.length) {
      if (source.startsWith('<!--', index)) {
        final end = source.indexOf('-->', index + 4);
        if (end < 0) throw const FormatException('XML 注释未闭合');
        index = end + 3;
      } else if (source.startsWith('<?', index)) {
        final end = source.indexOf('?>', index + 2);
        if (end < 0) throw const FormatException('XML 声明未闭合');
        index = end + 2;
      } else if (source.startsWith('</', index)) {
        final end = source.indexOf('>', index + 2);
        if (end < 0 || stack.isEmpty) throw const FormatException('XML 结束标签无效');
        final name = source.substring(index + 2, end).trim();
        if (stack.last.name != name) throw const FormatException('XML 标签不匹配');
        stack.removeLast();
        index = end + 1;
      } else if (source[index] == '<') {
        final end = _tagEnd(index + 1);
        var body = source.substring(index + 1, end).trim();
        final selfClosing = body.endsWith('/');
        if (selfClosing) body = body.substring(0, body.length - 1).trimRight();
        final match = RegExp(
          r'^([A-Za-z_][A-Za-z0-9_.:-]*)(.*)$',
          dotAll: true,
        ).firstMatch(body);
        if (match == null) throw const FormatException('XML 起始标签无效');
        final attributes = _attributes(match.group(2)!);
        final node = _XmlNode(match.group(1)!, attributes);
        if (stack.isEmpty) {
          if (root != null) throw const FormatException('XML 含多个根节点');
          root = node;
        } else {
          stack.last.children.add(node);
        }
        if (!selfClosing) stack.add(node);
        index = end + 1;
      } else {
        final end = source.indexOf('<', index);
        final next = end < 0 ? source.length : end;
        if (stack.isEmpty && source.substring(index, next).trim().isNotEmpty) {
          throw const FormatException('XML 根节点外存在文本');
        }
        if (stack.isNotEmpty) {
          stack.last._text.write(_decode(source.substring(index, next)));
        }
        index = next;
      }
    }
    if (root == null || stack.isNotEmpty) {
      throw const FormatException('XML 文档不完整');
    }
    return root;
  }

  int _tagEnd(int start) {
    String? quote;
    for (var i = start; i < source.length; i++) {
      final char = source[i];
      if (quote != null) {
        if (char == quote) quote = null;
      } else if (char == '"' || char == "'") {
        quote = char;
      } else if (char == '>') {
        return i;
      }
    }
    throw const FormatException('XML 起始标签未闭合');
  }

  Map<String, String> _attributes(String source) {
    final result = <String, String>{};
    var rest = source.trim();
    final pattern = RegExp(
      r'''^([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*("([^"]*)"|'([^']*)')(.*)$''',
      dotAll: true,
    );
    while (rest.isNotEmpty) {
      final match = pattern.firstMatch(rest);
      if (match == null || result.containsKey(match.group(1))) {
        throw const FormatException('XML 属性无效或重复');
      }
      result[match.group(1)!] = _decode(match.group(3) ?? match.group(4)!);
      rest = match.group(5)!.trim();
    }
    return result;
  }
}

String _decode(String input) {
  return input.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#\d+|amp|lt|gt|quot|apos);'),
    (match) {
      final entity = match.group(1)!;
      switch (entity) {
        case 'amp':
          return '&';
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
        default:
          final code = entity.startsWith('#x')
              ? int.parse(entity.substring(2), radix: 16)
              : int.parse(entity.substring(1));
          return String.fromCharCode(code);
      }
    },
  );
}

ImportedScore parseMusicXmlBytes(List<int> bytes) {
  return MusicXmlImporter.parse(utf8.decode(bytes));
}
