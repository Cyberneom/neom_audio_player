/// Anti-fraud and credibility rules for CASETE audio listening sessions.
///
/// Mirrors `NupaleReadingValidator` for audio playback (music on Gigmeout and
/// audiolecturas on EMXI):
/// 1. Muted playback (`volume < minAudibleVolume`) NEVER accrues listening time.
/// 2. Short accidental skips (< 30s, or full duration for short tracks >= 8s)
///    do not create royalty-bearing sessions.
/// 3. Single listening windows are capped relative to track duration and an
///    absolute 2-hour hard ceiling (`maxSecondsPerWindow = 7200`) to stop
///    overnight repeat-loop farming.
class CasetePlaybackValidator {
  const CasetePlaybackValidator._();

  /// Minimum player volume considered genuinely audible (below = muted).
  static const double minAudibleVolume = 0.01;

  /// Standard minimum listening seconds for a royalty-eligible audio stream
  /// (industry 30-second threshold).
  static const int minQualifiedSeconds = 30;

  /// Floor for very short tracks (e.g., interludes / micro-chapters under 30s).
  static const int shortTrackMinSeconds = 8;

  /// Soft baseline cap for a single window (30 minutes) before track-length
  /// scaling applies (audiobook chapters can exceed 30 minutes).
  static const int minWindowCapSeconds = 1800;

  /// Hard upper ceiling on credited seconds per single session window (2 hours).
  static const int maxSecondsPerWindow = 7200;

  /// Evaluates [rawSeconds] heard in one listening window against
  /// [totalTrackDurationSeconds] and mute state.
  static CasetePlaybackValidationResult evaluate({
    required int rawSeconds,
    int totalTrackDurationSeconds = 0,
    bool isMuted = false,
  }) {
    if (isMuted || rawSeconds <= 0) {
      return const CasetePlaybackValidationResult(
        verifiedSeconds: 0,
        rawSeconds: 0,
        wasCapped: false,
        rejectionReason: 'muted_or_zero',
      );
    }

    final int effectiveMin = (totalTrackDurationSeconds > 0 &&
            totalTrackDurationSeconds < minQualifiedSeconds)
        ? totalTrackDurationSeconds.clamp(
            shortTrackMinSeconds,
            minQualifiedSeconds,
          )
        : minQualifiedSeconds;

    if (rawSeconds < effectiveMin) {
      return CasetePlaybackValidationResult(
        verifiedSeconds: 0,
        rawSeconds: rawSeconds,
        wasCapped: false,
        rejectionReason: 'below_min_threshold_${effectiveMin}s',
      );
    }

    final int cap = totalTrackDurationSeconds > 0
        ? (totalTrackDurationSeconds * 2).clamp(
            minWindowCapSeconds,
            maxSecondsPerWindow,
          )
        : maxSecondsPerWindow;

    final bool wasCapped = rawSeconds > cap;
    final int verified = wasCapped ? cap : rawSeconds;

    return CasetePlaybackValidationResult(
      verifiedSeconds: verified,
      rawSeconds: rawSeconds,
      wasCapped: wasCapped,
    );
  }
}

/// Immutable validation result returned by [CasetePlaybackValidator.evaluate].
class CasetePlaybackValidationResult {
  final int verifiedSeconds;
  final int rawSeconds;
  final bool wasCapped;
  final String rejectionReason;

  const CasetePlaybackValidationResult({
    required this.verifiedSeconds,
    required this.rawSeconds,
    required this.wasCapped,
    this.rejectionReason = '',
  });

  bool get isValid => verifiedSeconds > 0;
}
