import 'package:flutter_test/flutter_test.dart';
import 'package:neom_audio_player/utils/casete_listen_clock.dart';
import 'package:neom_audio_player/utils/casete_playback_validator.dart';

class _TestClock {
  Duration now = Duration.zero;
  void pass(int seconds) => now += Duration(seconds: seconds);
}

class _ManualStopwatch extends Fake implements Stopwatch {
  _ManualStopwatch(this.clock);
  final _TestClock clock;
  Duration _banked = Duration.zero;
  Duration? _since;

  @override
  bool get isRunning => _since != null;
  @override
  Duration get elapsed =>
      _banked + (_since == null ? Duration.zero : clock.now - _since!);
  @override
  void start() => _since ??= clock.now;
  @override
  void stop() {
    if (_since == null) return;
    _banked += clock.now - _since!;
    _since = null;
  }

  @override
  void reset() {
    _banked = Duration.zero;
    if (_since != null) _since = clock.now;
  }
}

void main() {
  group('CasetePlaybackValidator', () {
    test('rejects muted, zero, and short skip bursts (< 30s on standard tracks)', () {
      expect(
        CasetePlaybackValidator.evaluate(
          rawSeconds: 120,
          totalTrackDurationSeconds: 200,
          isMuted: true,
        ).isValid,
        isFalse,
      );
      expect(
        CasetePlaybackValidator.evaluate(
          rawSeconds: 12,
          totalTrackDurationSeconds: 200,
        ).verifiedSeconds,
        0,
      );
      expect(
        CasetePlaybackValidator.evaluate(
          rawSeconds: 30,
          totalTrackDurationSeconds: 200,
        ).verifiedSeconds,
        30,
      );
    });

    test('allows short interlude tracks (< 30s) once heard in full (>= 8s)', () {
      expect(
        CasetePlaybackValidator.evaluate(
          rawSeconds: 14,
          totalTrackDurationSeconds: 15,
        ).verifiedSeconds,
        0,
      );
      expect(
        CasetePlaybackValidator.evaluate(
          rawSeconds: 15,
          totalTrackDurationSeconds: 15,
        ).verifiedSeconds,
        15,
      );
    });

    test('caps overnight repeat-loop windows relative to track duration and 2h hard ceiling', () {
      // 3-minute song left looping for 5 hours -> capped at minWindowCapSeconds (1800s)
      final songCap = CasetePlaybackValidator.evaluate(
        rawSeconds: 18000,
        totalTrackDurationSeconds: 180,
      );
      expect(songCap.verifiedSeconds, CasetePlaybackValidator.minWindowCapSeconds);
      expect(songCap.wasCapped, isTrue);

      // 45-minute audiobook chapter -> cap scales up to 2x (5400s), <= 7200s
      final chapterRes = CasetePlaybackValidator.evaluate(
        rawSeconds: 2700,
        totalTrackDurationSeconds: 2700,
      );
      expect(chapterRes.verifiedSeconds, 2700);
      expect(chapterRes.wasCapped, isFalse);

      // 3-hour raw window -> capped at hard 2-hour ceiling (7200s)
      final hardCap = CasetePlaybackValidator.evaluate(
        rawSeconds: 10800,
        totalTrackDurationSeconds: 5000,
      );
      expect(hardCap.verifiedSeconds, CasetePlaybackValidator.maxSecondsPerWindow);
      expect(hardCap.wasCapped, isTrue);
    });
  });

  group('CaseteListenClock mute anti-farming', () {
    test('pauses counting immediately when muted and resumes when unmuted', () {
      final time = _TestClock();
      final clock = CaseteListenClock(
        stopwatchFactory: () => _ManualStopwatch(time),
      );

      clock.switchTo('track_1');
      clock.setAudible(true);
      time.pass(45);

      // User mutes volume -> time MUST NOT accrue while muted!
      clock.setMuted(true);
      expect(clock.isEffectivelyAudible, isFalse);
      time.pass(600);
      expect(clock.elapsedSeconds, 45);

      // User unmutes -> resumes cleanly
      clock.setMuted(false);
      expect(clock.isEffectivelyAudible, isTrue);
      time.pass(15);
      expect(clock.takeWindow(), (itemId: 'track_1', seconds: 60));
    });
  });
}
