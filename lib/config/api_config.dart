
class ApiConfig {
  // Central backend configuration for TalkiePal.
  // Default: local development using USB and ADB reverse.

  static const String baseUrl = String.fromEnvironment(
    'TALKIEPAL_API_URL',
    defaultValue: 'http://127.0.0.1:8000',
  );

  // Health check
  static const String healthUrl = '$baseUrl/health';

  // Parent AI
  static const String chatUrl = '$baseUrl/chat';

  // Therapist AI
  static const String therapistChatUrl =
      '$baseUrl/ai/therapist';

  // AI learning modules
  static const String generateExercisesUrl =
      '$baseUrl/generate-exercises';

  static const String generateQuestionsUrl =
      '$baseUrl/generate-questions';

  static const String generateMinimalPairsUrl =
      '$baseUrl/generate-minimal-pairs';

  // Admin Backend
  static const String adminBaseUrl = baseUrl;

  // Speech recognition
  static const String speechUrl =
      '$baseUrl/speech/transcribe';

  // Supabase authentication
  static const String supabaseAuthUrl =
      '$baseUrl/auth/enable-supabase';

  // Agora video call
  static String agoraTokenUrl(String appointmentId) {
    return '$baseUrl/agora/token/'
        '${Uri.encodeComponent(appointmentId)}';
  }
}
