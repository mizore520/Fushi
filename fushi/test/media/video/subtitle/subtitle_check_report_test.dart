// 字幕与声音的整体偏移核对：平移能修的报 shifted，前后半对不到一起的报 drifts。
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/media/video/subtitle/subtitle_check_report.dart';
import 'package:fushi/src/media/video/subtitle_auto_align.dart';

void main() {
  const int bins = 6000;
  const int second = 1000 ~/ kSubtitleAutoAlignBinMs;

  /// 不规则的台词起止，平移多少都不会和自己重合。
  final List<double> lines = () {
    final Random random = Random(7);
    final List<double> out = List<double>.filled(bins, 0);
    for (int i = second * 20; i < bins - second * 20;) {
      final int end = i + 5 + random.nextInt(25);
      out.fillRange(i, end, 1);
      i = end + 10 + random.nextInt(60);
    }
    return out;
  }();

  /// 前半、后半的声音各比台词晚 [first] / [last] 格。
  List<double> audio(int first, int last) => <double>[
    for (int i = 0; i < bins; i++)
      switch (i - (i < bins ~/ 2 ? first : last)) {
        final int j when j >= 0 && j < bins => lines[j],
        _ => 0,
      },
  ];

  Map<String, Object?> verdict(int first, int last) =>
      subtitleTimingVerdict(audio(first, last), lines);

  test('对得上 / 整段偏：前后半一致就不算漂移', () {
    expect(verdict(0, 0)['verdict'], 'aligned');
    for (final int seconds in <int>[3, -3]) {
      final Map<String, Object?> shifted = verdict(
        seconds * second,
        seconds * second,
      );
      expect(shifted['verdict'], 'shifted');
      expect(shifted['offsetMs'], seconds * 1000);
    }
  });

  test('前后半偏得不一样：报漂移，并给出各自的偏移', () {
    for (final (int first, int last) in <(int, int)>[
      (0, 2),
      (3, -2),
      (-3, 1),
      (10, -10),
    ]) {
      expect(verdict(first * second, last * second), <String, Object?>{
        'verdict': 'drifts',
        'firstHalfMs': first * 1000,
        'secondHalfMs': last * 1000,
      });
    }
  });

  test('没有数据：说不清', () {
    expect(subtitleTimingVerdict(<double>[], <double>[])['verdict'], 'unknown');
  });
}
