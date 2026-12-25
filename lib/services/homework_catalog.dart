import 'package:flutter/material.dart';
import 'package:talkiepal/beginner/alphabets.dart';
import 'package:talkiepal/beginner/numbers_page.dart';
import 'package:talkiepal/games/balloon/pop_balloon_game.dart';
import 'package:talkiepal/games/feed_dino_game.dart';
import 'package:talkiepal/games/minimal_pairs_game.dart';
import 'package:talkiepal/games/rocket/voice_rocket_game.dart';
import 'package:talkiepal/games/sound_matcher_game.dart';
import 'package:talkiepal/games/yes_no_game.dart';
import 'package:talkiepal/practice/ai_practice_page.dart';
import 'package:talkiepal/practice/ai_question_page.dart';
import 'package:talkiepal/practice/ai_sound_page.dart';
import 'package:talkiepal/services/exercise_service.dart';
import 'package:talkiepal/services/study_content_service.dart';

class HomeworkActivity {
  const HomeworkActivity(this.level, this.topic, this.open);
  final String level;
  final String topic;
  final Widget Function() open;
}

abstract final class HomeworkCatalog {
  static const levels = <String, String>{
    'beginner': 'Beginner',
    'pre_intermediate': 'Pre-Intermediate',
    'intermediate': 'Intermediate',
    'special_sound': 'Special Sound',
    'game': 'Game',
  };

  static String normalizeLevel(Object? level) =>
      (level ?? '').toString().toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');

  static String normalizeTopic(Object? topic) =>
      (topic ?? '').toString().trim().toLowerCase();

  static bool matches(String level, String topic, Map<String, dynamic> session) {
    final kind = level == 'game' ? 'game' : 'practice';
    return session['kind'] == kind &&
        normalizeLevel(session['level']) == normalizeLevel(level) &&
        normalizeTopic(session['topic']) == normalizeTopic(topic);
  }

  static List<PracticeExercise> _words(List<StudyWord> words) => [
    for (final w in words) PracticeExercise(word: w.word, emoji: w.emoji),
  ];

  static List<HomeworkActivity> activities() {
    final list = <HomeworkActivity>[
      HomeworkActivity('beginner', 'Alphabets', () => const PracticeAlphabetsPage()),
      HomeworkActivity('beginner', 'Numbers', () => const PracticeNumbers1To10Page()),
      for (final s in StudyContentService.menuFor('beginner'))
        HomeworkActivity('beginner', s.title, () => AiPracticePage(
          level: 'beginner', levelLabel: 'Beginner', topic: s.title,
          topicEmoji: s.emoji, topicHint: s.hint, suggestedWords: _words(s.words),
        )),
      for (final s in StudyContentService.menuFor('pre_intermediate'))
        HomeworkActivity('pre_intermediate', s.title, () => AiPracticePage(
          level: 'pre_intermediate', levelLabel: 'Pre Intermediate', topic: s.title,
          topicEmoji: s.emoji, topicHint: s.hint, suggestedWords: _words(s.words),
        )),
      for (final s in StudyContentService.menuFor('intermediate'))
        HomeworkActivity('intermediate', s.title, () => AiQuestionPage(
          topic: s.title, topicHint: s.hint,
          exampleQuestions: [for (final q in s.questions) [q.question, q.answer, ...q.wrong]],
        )),
      for (final s in StudyContentService.menuFor('special_sound')) ...[
        HomeworkActivity('special_sound', 'Sound ${s.title}', () => AiSoundPage(
          sound: s.title, isSentence: false, soundHint: s.hint, suggestedWords: _words(s.words),
        )),
        HomeworkActivity('special_sound', 'Mini Challenge ${s.title}', () => AiSoundPage(
          sound: s.title, isSentence: true, soundHint: s.hint, suggestedWords: _words(s.sentences),
        )),
      ],
      HomeworkActivity('game', 'Feed the Dino', () => const FeedDinoGame()),
      HomeworkActivity('game', 'Minimal Pairs', () => const MinimalPairsGame()),
      HomeworkActivity('game', 'Sound Matcher', () => const SoundMatcherGame()),
      HomeworkActivity('game', 'Yes or No', () => const YesNoGame()),
      HomeworkActivity('game', 'Pop the Balloon', () => const PopBalloonGame()),
      HomeworkActivity('game', 'Voice Rocket', () => const VoiceRocketGame()),
    ];
    final unique = <String, HomeworkActivity>{};
    for (final item in list) {
      if (item.topic.trim().isNotEmpty && item.topic.length <= 160) {
        unique.putIfAbsent('${item.level}|${normalizeTopic(item.topic)}', () => item);
      }
    }
    return unique.values.toList();
  }

  static HomeworkActivity? find(String level, String topic) {
    for (final activity in activities()) {
      if (activity.level == level && normalizeTopic(activity.topic) == normalizeTopic(topic)) {
        return activity;
      }
    }
    return null;
  }

  static DateTime today() {
    final now = DateTime.now().toUtc().add(const Duration(hours: 8));
    return DateTime(now.year, now.month, now.day);
  }

  /// The selected day is inclusive, using Malaysia time.
  static DateTime dueBoundary(DateTime day) =>
      DateTime.utc(day.year, day.month, day.day + 1).subtract(const Duration(hours: 8));

  static String formatDue(DateTime exclusiveBoundary) {
    final day = exclusiveBoundary.toUtc().add(const Duration(hours: 8)).subtract(const Duration(days: 1));
    return '${day.day.toString().padLeft(2, '0')}/${day.month.toString().padLeft(2, '0')}/${day.year}';
  }
}
