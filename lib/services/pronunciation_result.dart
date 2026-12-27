class SoundMistake {
  final String expected;
  final String? heard;

  const SoundMistake(this.expected, this.heard);

  factory SoundMistake.fromJson(Map<String, dynamic> json) {
    return SoundMistake(json['expected'].toString(), json['heard']?.toString());
  }

  static List<SoundMistake> listFrom(dynamic json) {
    return (json as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(SoundMistake.fromJson)
        .toList();
  }
}

/// The score of one word of the target, e.g. "breakfast" in "I eat breakfast".
class WordResult {
  final String word;
  final int score;

  /// What the child said for this word, spelled from the sounds ("koo-ching").
  final String heard;

  /// True when it sounded like a different word, so it got 0.
  final bool different;
  final List<SoundMistake> mistakes;

  const WordResult({
    required this.word,
    required this.score,
    required this.heard,
    required this.different,
    required this.mistakes,
  });

  factory WordResult.fromJson(Map<String, dynamic> json) {
    return WordResult(
      word: json['word'].toString(),
      score: (json['score'] as num? ?? 0).round().clamp(0, 100),
      heard: json['heard']?.toString() ?? '',
      different: json['different'] == true,
      mistakes: SoundMistake.listFrom(json['mistakes']),
    );
  }
}

class PronunciationResult {
  static PronunciationResult? latest;

  final String target;
  final int score;
  final List<SoundMistake> mistakes;
  final List<WordResult> words;

  /// Everything the child said, spelled from the sounds.
  final String heardSpelled;

  const PronunciationResult({
    required this.target,
    required this.score,
    required this.mistakes,
    this.words = const [],
    this.heardSpelled = '',
  });

  factory PronunciationResult.fromJson(String target, Map<String, dynamic> json) {
    return PronunciationResult(
      target: target,
      score: (json['score'] as num? ?? 0).round().clamp(0, 100),
      mistakes: SoundMistake.listFrom(json['mistakes']),
      words: (json['words'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(WordResult.fromJson)
          .toList(),
      heardSpelled: json['heard_spelled']?.toString() ?? '',
    );
  }

  bool get isSentence => words.length > 1;

  /// The child said something else (KUCING for CAT): every word got 0.
  bool get isDifferentWord => words.isNotEmpty && words.every((w) => w.different);

  String? get tip {
    if (mistakes.isEmpty) return null;
    final first = mistakes.first;
    if (first.heard == null) return "Don't forget the ${first.expected} sound! 👂";
    return 'Try the ${first.expected} sound. It sounded like ${first.heard}. 👄';
  }

  String get summary {
    return mistakes
        .map((m) => m.heard == null ? '${m.expected} missing' : '${m.expected} → ${m.heard}')
        .join(', ');
  }
}