import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:sint/sint.dart';
import 'package:neom_sound/neom_sound.dart';
import 'package:neom_commons/ui/widgets/paywall_sheet.dart';
import 'package:neom_commons/utils/app_utilities.dart';
import 'package:neom_commons/utils/auth_guard.dart';
import 'package:neom_commons/utils/constants/translations/app_translation_constants.dart';
import 'package:neom_core/app_config.dart';
import 'package:neom_core/data/api/app_platform_api.dart';
import 'package:neom_core/data/firestore/public_catalog_read_policy.dart';
import 'package:neom_core/utils/enums/app_in_use.dart';
import 'package:neom_core/data/implementations/app_hive_controller.dart';
import 'package:neom_core/utils/neom_error_logger.dart';
import 'package:neom_core/domain/model/ad_market_policy.dart';
import 'package:neom_core/domain/model/audio_ad_break_spec.dart';
import 'package:neom_core/domain/model/casete/casete_session.dart';
import 'package:neom_core/domain/repository/casete_session_repository.dart';
import 'package:neom_core/data/implementations/release_ownership_resolver.dart';
import 'package:neom_core/utils/consumption_audience_policy.dart';
import 'package:neom_core/utils/enums/ad_placement.dart';
import 'package:neom_core/utils/neom_ad_registry.dart';
import 'package:neom_core/domain/use_cases/audio_handler_service.dart';
import 'package:neom_core/domain/use_cases/login_service.dart';
import 'package:neom_core/domain/use_cases/media_player_service.dart';
import 'package:neom_core/domain/use_cases/user_service.dart';
import 'package:neom_core/utils/constants/core_constants.dart';
import 'package:neom_core/utils/core_utilities.dart';
import 'package:neom_core/utils/enums/app_hive_box.dart';
import 'package:neom_core/utils/enums/app_media_source.dart';
import 'package:neom_core/utils/enums/auth_status.dart';
import 'package:neom_core/utils/enums/subscription_level.dart';
import 'package:neom_core/utils/enums/user_role.dart';
import 'package:neom_core/utils/platform/core_io.dart';
import 'package:neom_sound/data/implementations/equalizer_controller.dart';
import 'package:neom_sound/domain/use_cases/equalizer_service.dart';
import 'package:rxdart/rxdart.dart' as rx;

import 'data/implementations/android_equalizer_bridge.dart';
import 'data/implementations/casete_hive_controller.dart';
import 'data/implementations/player_hive_controller.dart';
import 'data/implementations/playlist_hive_controller.dart';
import 'domain/models/queue_state.dart';
import 'utils/audio_cache_policy.dart';
import 'utils/audio_player_stats.dart';
import 'utils/audio_quality_swap.dart';
import 'utils/casete_listen_clock.dart';
import 'utils/casete_playback_validator.dart';
import 'utils/casete_session_fields.dart';
import 'utils/constants/audio_player_constants.dart';
import 'utils/constants/audio_player_translation_constants.dart';
import 'utils/mappers/media_item_mapper.dart';
import 'utils/media_url_resolver_registry.dart';
import 'utils/neom_audio_utilities.dart';
import 'utils/playback_access_policy.dart';
import 'utils/playback_error_recovery.dart';
import 'utils/audio_cache_store.dart';
import 'domain/use_cases/ephemeral_audio_service.dart';

/// Central audio handler for the Open Neom audio module.
///
/// Wraps a single [AudioPlayer] (from `just_audio`) under the
/// [BaseAudioHandler] / [QueueHandler] / [SeekHandler] mixins so that
/// playback survives the foreground service, the lock-screen notification,
/// headset buttons, wearables and Android Auto via the `audio_service`
/// package.
///
/// **Single-player invariant.** This class owns exactly one set-once player
/// instance, constructed in the body of [NeomAudioHandler] (a
/// mutually-exclusive `kIsWeb` branch picks the appropriate constructor —
/// with or without [AndroidEqualizer]). Track switches always go through
/// `setAudioSource(s)` on that single player, which atomically
/// stops the previous source before the new one starts. The
/// `single_player_invariant_test.dart` suite enforces this guarantee at
/// build time so two tracks can never play on top of each other.
///
/// Register it as a fenix singleton in your root binding:
/// ```dart
/// Bind.lazyPut(() => NeomAudioHandler(), fenix: true);
/// Bind.lazyPut<AudioHandlerService>(() => Sint.find<NeomAudioHandler>(), fenix: true);
/// ```
class NeomAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements AudioHandlerService {
  // Getters, not static finals: the label is read by accessibility services
  // and must follow the current language, not the one active at first use.
  static MediaControl get likeControl => MediaControl(
    androidIcon: 'drawable/ic_action_like',
    label: AudioPlayerTranslationConstants.likeTrack.tr,
    action: MediaAction.fastForward,
  );
  static MediaControl get unlikeControl => MediaControl(
    androidIcon: 'drawable/ic_action_unlike',
    label: AudioPlayerTranslationConstants.unlikeTrack.tr,
    action: MediaAction.rewind,
  );

  int? count;
  Timer? _sleepTimer;
  final RxBool isLoadingAudio = false.obs;
  Timer? _caseteBeaconTimer;
  bool? _lastPersonalAccessAllowed;
  final Rxn<DateTime> sleepTimerEndTime = Rxn<DateTime>();

  AndroidEqualizer? _androidEqualizer;
  late final AudioPlayer player;
  MediaItem? currentMediaItem;
  EphemeralAudioGrant? _ephemeralGrant;
  Timer? _ephemeralExpiry;
  Future<void>? _ephemeralStopping;
  int _ephemeralGeneration = 0;
  bool _preparingEphemeral = false;
  late final Future<void> _startup;
  final bool restoreLastQueue;
  static const _ephemeralFlag = 'ephemeralPlayback';

  bool _isEphemeral(MediaItem? item) => item?.extras?[_ephemeralFlag] == true;

  static bool isAdMediaItem(MediaItem? item) =>
      item?.extras?[AudioAdBreakSpec.extraIsAdKey] == true;

  /// Public-domain & open-licensed tracks play freely without consuming trial
  /// quota and are strictly excluded from Casete royalty pool calculations so
  /// 100% of member payouts stay with independent artists.
  static bool isPublicDomainMediaItem(MediaItem? item) {
    if (item == null) return false;
    final extras = item.extras;
    if (extras == null) return false;
    if (extras['isPublicDomain'] == true) return true;
    final source = extras['source']?.toString() ?? '';
    if (source == AppMediaSource.publicDomain.name ||
        source == AppMediaSource.jamendo.name) {
      return true;
    }
    return extras['ownerId']?.toString() == 'neom_public_domain';
  }

  /// Friendly attribution snackbar copy when a user taps the author/creator of
  /// a public-domain work (which has no platform profile).
  static String publicDomainCreditMessage(String? authorName) {
    final clean = (authorName ?? '').trim();
    if (clean.isNotEmpty && clean.toLowerCase() != 'null') {
      return 'Obra de dominio público. Gracias a $clean por compartir este legado.';
    }
    return 'Obra de dominio público. Gracias a quien la creó por compartir este legado.';
  }

  AudioAdBreakSpec? get currentAdBreakSpec =>
      AudioAdBreakSpec.fromMediaItemExtras(
        (currentMediaItem ?? mediaItem.value)?.extras,
      );

  bool get canSkipCurrentAd {
    final item = currentMediaItem ?? mediaItem.value;
    if (!isAdMediaItem(item)) return true;
    final skipAfter =
        (item?.extras?[AudioAdBreakSpec.extraSkipAfterSecondsKey] as num?)
            ?.toInt() ??
        10;
    return player.position.inSeconds >= skipAfter;
  }

  final Set<String> _firedAdMilestones = <String>{};
  final Set<String> _skippedAdItemIds = <String>{};
  int _nonAdTracksPlayedSinceAd = 0;
  DateTime? _lastAudioAdInsertedAt;
  bool _resolvingAudioAd = false;
  int _rewardedAudioUnlocksUsed = 0;
  static const int _maxRewardedAudioUnlocksPerSession = 2;

  Future<void> beginEphemeralAudio(EphemeralAudioGrant grant) async {
    final generation = ++_ephemeralGeneration;
    if (!grant.permits(grant.itemId, grant.uri.toString())) {
      throw StateError('The external audio grant is invalid.');
    }
    _preparingEphemeral = true;
    try {
      await _startup;
    } finally {
      _preparingEphemeral = false;
    }
    if (generation != _ephemeralGeneration) {
      throw StateError('The external audio request was replaced.');
    }
    await stop();
    if (!grant.permits(grant.itemId, grant.uri.toString())) {
      throw StateError('The external audio grant expired during setup.');
    }
    _ephemeralGrant = grant;
    _ephemeralExpiry = Timer(grant.expiresAt.difference(DateTime.now()), () {
      unawaited(stop().catchError((Object _) {}));
    });
  }

  MediaItem decorateEphemeralItem(MediaItem item) {
    final grant = _ephemeralGrant;
    if (grant == null) return item;
    if (!grant.permits(item.id, item.extras?['url']?.toString() ?? '')) {
      throw StateError('The item does not match the external audio grant.');
    }
    return item.copyWith(extras: {...?item.extras, _ephemeralFlag: true});
  }

  String connectionType = AppTranslationConstants.wifi;

  final List<String> refreshLinks = [];
  bool jobRunning = false;

  PlayerHiveController playerHiveController = PlayerHiveController();
  final PlaylistHiveController _playlistHiveController =
      PlaylistHiveController();
  bool _currentItemLiked = false;

  bool stopForegroundService = true;

  final rx.BehaviorSubject<List<MediaItem>> _recentSubject =
      rx.BehaviorSubject.seeded(<MediaItem>[]);

  UserService get userServiceImpl => Sint.find<UserService>();

  /// Measures what is actually heard, per item. See [CaseteListenClock].
  final CaseteListenClock _listenClock = CaseteListenClock();

  /// The item [_listenClock] is measuring: the one a closed window belongs to.
  MediaItem? _clockItem;

  /// Whether the open window began with an account that can persist
  /// activity. A window opened as a guest is never saved, even if the user
  /// signs in before it closes: that time was heard by nobody's account.
  bool _windowPersistable = false;

  int caseteSessionDuration = 0; //Seconds per session
  int casetePerSession = 0; //Pages per session
  int averageCasete = 0;
  bool isCaseteElegible = true;
  bool isFree = false;
  // Fail closed until the central gate resolves the current session and
  // subscription. These public fields remain as live UI-compatible mirrors.
  bool allowFullAccess = false;
  bool allowFreeTrial = false;
  bool _stoppedByVideo = false;

  @override
  final rx.BehaviorSubject<double> volume = rx.BehaviorSubject.seeded(1.0);
  @override
  final rx.BehaviorSubject<double> speed = rx.BehaviorSubject.seeded(1.0);
  final _mediaItemExpando = Expando<MediaItem>();
  final List<StreamSubscription> _subscriptions = [];

  // Playback error recovery state. The decision policy lives in the pure
  // [PlaybackErrorRecovery] class; the fields below are the wiring state:
  // re-entrancy guard (error bursts coalesce into [_pendingPlaybackError]),
  // connectivity-resume watcher, and snackbar throttling.
  final PlaybackErrorRecovery _errorRecovery = PlaybackErrorRecovery();
  bool _recoveringFromError = false;
  Object? _pendingPlaybackError;
  bool _awaitingConnectivity = false;
  StreamSubscription? _connectivitySubscription;
  DateTime _lastRecoverySnackAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Fresh-URL resolvers registered by modules (expired signed URLs, rotated
  /// CDN links…). Consulted by the recovery flow before a track is retried.
  final MediaUrlResolverRegistry urlResolverRegistry =
      MediaUrlResolverRegistry();

  /// Listeners notified right before audio playback starts so competing local
  /// audio surfaces (such as Read-Aloud narration) can pause cleanly.
  final Map<String, Future<void> Function()> _playbackStartedListeners = {};

  /// Monotonically incremented on play/pause/stop to cancel in-flight async
  /// play preparations when pause/stop arrives mid-load.
  int _playEpoch = 0;

  @override
  void registerUrlResolver(String owner, MediaUrlResolver resolver) =>
      urlResolverRegistry.register(owner, resolver);

  @override
  void unregisterUrlResolver(String owner) =>
      urlResolverRegistry.unregister(owner);

  @override
  void registerPlaybackStartedListener(
    String owner,
    Future<void> Function() onPlaybackStarted,
  ) {
    _playbackStartedListeners[owner] = onPlaybackStarted;
  }

  @override
  void unregisterPlaybackStartedListener(String owner) {
    _playbackStartedListeners.remove(owner);
  }

  Future<void> _notifyPlaybackStartedListeners() async {
    if (_playbackStartedListeners.isEmpty) return;
    final listeners = List<Future<void> Function()>.from(
      _playbackStartedListeners.values,
    );
    for (final listener in listeners) {
      try {
        await listener();
      } catch (e, st) {
        NeomErrorLogger.recordErrorLight(
          e,
          st,
          module: 'neom_audio_player',
          operation: '_notifyPlaybackStartedListeners',
        );
      }
    }
  }

  Future<void> _startAudioPlayback(int playEpoch) async {
    if (playEpoch != _playEpoch) {
      isLoadingAudio.value = false;
      return;
    }
    await _notifyPlaybackStartedListeners();
    if (playEpoch != _playEpoch) {
      isLoadingAudio.value = false;
      return;
    }
    await player.play();
  }

  /// Resolves a local file path from either a `file://` URI or a bare absolute
  /// filesystem path (`/…` on POSIX, `C:\…` on Windows). Returns `''` for
  /// remote (`http`/`https`), `blob:`, or `asset:` sources.
  static String _extractLocalFilePath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('file://')) {
      try {
        return Uri.parse(trimmed).toFilePath();
      } catch (_) {
        return trimmed.substring('file://'.length);
      }
    }
    if (trimmed.startsWith('http://') ||
        trimmed.startsWith('https://') ||
        trimmed.startsWith('blob:') ||
        trimmed.startsWith('asset:')) {
      return '';
    }
    if (trimmed.startsWith('/') ||
        RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed)) {
      return trimmed;
    }
    return '';
  }

  Stream<List<IndexedAudioSource>> get _effectiveSequence =>
      rx.Rx.combineLatest3<
            List<IndexedAudioSource>?,
            List<int>?,
            bool,
            List<IndexedAudioSource>?
          >(
            player.sequenceStream,
            player.shuffleIndicesStream,
            player.shuffleModeEnabledStream,
            (sequence, shuffleIndices, shuffleModeEnabled) {
              if (sequence == null) return [];
              if (!shuffleModeEnabled) return sequence;
              if (shuffleIndices == null) return null;
              if (shuffleIndices.length != sequence.length) return null;
              return shuffleIndices.map((i) => sequence[i]).toList();
            },
          )
          .whereType<List<IndexedAudioSource>>();

  Stream<QueueState> get queueState =>
      rx.Rx.combineLatest3<
            List<MediaItem>,
            PlaybackState,
            List<int>,
            QueueState
          >(
            queue,
            playbackState,
            player.shuffleIndicesStream.whereType<List<int>>(),
            (queue, playbackState, shuffleIndices) => QueueState(
              queue,
              playbackState.queueIndex,
              playbackState.shuffleMode == AudioServiceShuffleMode.all
                  ? shuffleIndices
                  : null,
              playbackState.repeatMode,
            ),
          )
          .where(
            (state) =>
                state.shuffleIndices == null ||
                state.queue.length == state.shuffleIndices!.length,
          );

  NeomAudioHandler({this.restoreLastQueue = true}) {
    // Do NOT attach just_audio's AndroidEqualizer to AudioPipeline when
    // Media3 1.10+ is on the classpath: Media3 lazily assigns audioSessionId
    // (returning C.AUDIO_SESSION_ID_UNSET=0 during ExoPlayer.Builder.build()),
    // causing just_audio's AudioPlayer.equalizerAudioEffectGetParameters() to
    // throw NullPointerException on Equalizer.getNumberOfBands() inside
    // _setPlatformActive(true) and abort every setAudioSources() call on Android.
    player = AudioPlayer();
    _startup = _init();
  }

  Future<void> _init() async {
    AppConfig.logger.t('Starting NeomAudioHandler');

    try {
      await startService();
      // The handler is created before RootBinding in some hosts. Never grant
      // access merely because UserService has not been registered yet; each
      // playback entry point resolves the current entitlement dynamically.
      startFreeTrialTimer();
      startCaseteBeaconTimer();

      // Connect the EqualizerController to the native AndroidEqualizer
      if (defaultTargetPlatform == TargetPlatform.android && !kIsWeb) {
        _connectEqualizer();
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_init',
      );
    }
  }

  /// Bridge the EqualizerController to the native AndroidEqualizer.
  void _connectEqualizer() {
    if (_androidEqualizer == null) return;
    try {
      final eqController = Sint.find<EqualizerService>();
      if (eqController is EqualizerController) {
        eqController.attachBridge(AndroidEqualizerBridge(_androidEqualizer!));
        AppConfig.logger.d(
          'EqualizerController attached to native AndroidEqualizer',
        );
      }
    } catch (e, st) {
      AppConfig.logger.w(
        'EqualizerController not registered yet, EQ bridge skipped',
      );
    }
  }

  Future<void> setListeners() async {
    AppConfig.logger.d('Setting AudioHandler Listeners');

    // Cancel previous subscriptions to prevent duplicates on re-init
    for (var sub in _subscriptions) {
      sub.cancel();
    }
    _subscriptions.clear();

    _subscriptions.add(
      mediaItem.whereType<MediaItem>().listen((item) async {
        if (count != null) {
          count = count! - 1;
          if (count! <= 0) {
            count = null;
            await stop();
          }
        }

        currentMediaItem = item;
        final isPublicDomain = isPublicDomainMediaItem(item);
        isFree = isPublicDomain;
        isCaseteElegible = !isPublicDomain;
        // Every item change passes through here — skips, queue changes and,
        // above all, items that advance on their own, which no transport
        // method sees. The previous item's window closes now or never.
        _moveListenClockTo(item);
        _currentItemLiked =
            !_isEphemeral(item) &&
            await _playlistHiveController.checkPlaylist(
              AppHiveBox.favoriteItems.name,
              item.id,
            );
        setItemInMediaPlayers();

        if (!_isEphemeral(item) &&
            AppConfig.instance.canPersistUserActivity &&
            item.artUri.toString().startsWith(CoreConstants.http)) {
          _recentSubject.add([item]);
        }
      }),
    );

    _subscriptions.add(
      rx.Rx.combineLatest4<int?, List<MediaItem>, bool, List<int>?, MediaItem?>(
        player.currentIndexStream,
        queue,
        player.shuffleModeEnabledStream,
        player.shuffleIndicesStream,
        (index, queue, shuffleModeEnabled, shuffleIndices) {
          final queueIndex = NeomAudioUtilities.getQueueIndex(player, index);
          return (queueIndex != null && queueIndex < queue.length)
              ? queue[queueIndex]
              : null;
        },
      ).whereType<MediaItem>().distinct().listen(mediaItem.add),
    );

    // Listening time counts only while audio is audible and non-muted.
    _listenClock.setMuted(player.volume < CasetePlaybackValidator.minAudibleVolume);
    _subscriptions.add(
      player.volumeStream.listen(
        (vol) => _listenClock.setMuted(
          vol < CasetePlaybackValidator.minAudibleVolume,
        ),
      ),
    );
    _subscriptions.add(
      player.playerStateStream.listen(
        (state) => _listenClock.setAudible(
          state.playing && state.processingState == ProcessingState.ready,
        ),
      ),
    );

    _subscriptions.add(player.playbackEventStream.listen(_broadcastState));
    _subscriptions.add(
      player.shuffleModeEnabledStream.listen(
        (enabled) => _broadcastState(player.playbackEvent),
      ),
    );
    _subscriptions.add(
      player.loopModeStream.listen(
        (event) => _broadcastState(player.playbackEvent),
      ),
    );
    _subscriptions.add(
      player.positionStream.listen(_handleAdPositionTick),
    );

    // Playback error recovery: without this listener a dead URL or a network
    // drop left the user in silence. Errors funnel into _handlePlaybackError,
    // which retries the track, auto-skips it, or pauses with feedback.
    // NOTE: errorStream is a PublishSubject (single-subscription) — re-init
    // is safe because setListeners() cancels every previous subscription.
    _subscriptions.add(
      player.errorStream.listen((error) {
        _handlePlaybackError(error);
      }),
    );

    _subscriptions.add(
      player.processingStateStream.listen((state) async {
        AppConfig.logger.d('Audio Player - Processing Stream: ${state.name}');
        switch (state) {
          case ProcessingState.loading:
            break;
          case ProcessingState.ready:
            // Healthy playback reached: recovery budgets reset so a transient
            // blip does not poison the session, and any connectivity-resume
            // watcher becomes obsolete.
            _errorRecovery.reset();
            _awaitingConnectivity = false;
            _connectivitySubscription?.cancel();
            _connectivitySubscription = null;
            break;
          case ProcessingState.buffering:
            break;
          case ProcessingState.completed:
            await stop();
            player.seek(Duration.zero, index: 0);
          case ProcessingState.idle:
            break;
        }
      }),
    );

    // Broadcast the current queue.
    _subscriptions.add(
      _effectiveSequence
          .map(
            (sequence) =>
                sequence.map((source) => _mediaItemExpando[source]!).toList(),
          )
          .listen(queue.add),
    );

    _setupAudioSessionListeners();
  }

  // ---------------------------------------------------------------------------
  // Audio session: interruptions and headphone unplug
  // ---------------------------------------------------------------------------

  /// Volume to restore after a transient duck (e.g. a navigation prompt).
  double _volumeBeforeDuck = 1.0;

  /// Voice coexistence state (Sesión Compartida WebRTC voice chat over music).
  bool _voiceCoexistenceActive = false;
  double _volumeBeforeVoiceCoexistence = 1.0;

  /// Whether playback was paused *by an interruption* (as opposed to the user),
  /// so it can be resumed when the interruption ends.
  bool _pausedByInterruption = false;

  @override
  Future<void> setVoiceCoexistenceMode(
    bool active, {
    double duckVolume = 0.35,
  }) async {
    if (active) {
      if (!_voiceCoexistenceActive) {
        _volumeBeforeVoiceCoexistence = player.volume > 0 ? player.volume : 1.0;
      }
      _voiceCoexistenceActive = true;
      final clampedDuck = duckVolume.clamp(0.1, 1.0);
      await player.setVolume(clampedDuck);
      if (!kIsWeb) {
        try {
          final session = await AudioSession.instance;
          await session.configure(
            AudioSessionConfiguration(
              avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
              avAudioSessionCategoryOptions:
                  AVAudioSessionCategoryOptions.mixWithOthers |
                  AVAudioSessionCategoryOptions.allowBluetooth |
                  AVAudioSessionCategoryOptions.defaultToSpeaker,
              avAudioSessionMode: AVAudioSessionMode.voiceChat,
              androidAudioAttributes: const AndroidAudioAttributes(
                contentType: AndroidAudioContentType.music,
                usage: AndroidAudioUsage.media,
              ),
              androidAudioFocusGainType:
                  AndroidAudioFocusGainType.gainTransientMayDuck,
              androidWillPauseWhenDucked: false,
            ),
          );
        } catch (e, st) {
          NeomErrorLogger.recordErrorLight(
            e,
            st,
            module: 'neom_audio_player',
            operation: 'setVoiceCoexistenceMode.enable',
          );
        }
      }
      return;
    }

    if (!_voiceCoexistenceActive) return;
    _voiceCoexistenceActive = false;
    await player.setVolume(_volumeBeforeVoiceCoexistence.clamp(0.0, 1.0));
    if (!kIsWeb) {
      try {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration.music());
      } catch (e, st) {
        NeomErrorLogger.recordErrorLight(
          e,
          st,
          module: 'neom_audio_player',
          operation: 'setVoiceCoexistenceMode.disable',
        );
      }
    }
  }

  /// Reacts to the OS audio session: phone calls, other apps taking focus, and
  /// headphones being unplugged.
  ///
  /// Neither `just_audio` nor `audio_service` do this for you — without it a
  /// call plays over the music and unplugging headphones blasts the track
  /// through the speaker, which is the behaviour every music app is judged on.
  Future<void> _setupAudioSessionListeners() async {
    if (kIsWeb) return; // browsers manage focus themselves
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());

      // Headphones/Bluetooth disconnected → pause, never blast the speaker.
      _subscriptions.add(
        session.becomingNoisyEventStream.listen((_) {
          if (player.playing) {
            _pausedByInterruption = false; // user must resume deliberately
            pause();
            AppConfig.logger.d('AudioSession: became noisy — paused playback');
          }
        }),
      );

      // Calls / other apps grabbing focus.
      _subscriptions.add(
        session.interruptionEventStream.listen((event) {
          if (_voiceCoexistenceActive) {
            return;
          }
          if (event.begin) {
            switch (event.type) {
              case AudioInterruptionType.duck:
                _volumeBeforeDuck = player.volume;
                player.setVolume(_volumeBeforeDuck * 0.3);
              case AudioInterruptionType.pause:
              case AudioInterruptionType.unknown:
                if (player.playing) {
                  _pausedByInterruption = true;
                  pause();
                }
            }
          } else {
            switch (event.type) {
              case AudioInterruptionType.duck:
                player.setVolume(_volumeBeforeDuck);
              case AudioInterruptionType.pause:
                // Resume only what we paused, and only for transient events.
                if (_pausedByInterruption) {
                  _pausedByInterruption = false;
                  play();
                }
              case AudioInterruptionType.unknown:
                // Focus may be gone for good — stay paused.
                _pausedByInterruption = false;
            }
          }
        }),
      );
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'setupAudioSession',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Playback authorization
  // ---------------------------------------------------------------------------

  /// Resolves the current entitlement at the moment of the transport action.
  ///
  /// This must stay dynamic: the handler can outlive login/logout and is also
  /// constructed before RootBinding in some hosts. A missing service therefore
  /// means "not ready", never full access.
  Future<PlaybackAccessDecision> _resolvePlaybackAccess(
    PlaybackRequestOrigin origin,
  ) async {
    final config = AppConfig.instance;
    final isAuthenticated = config.canPersistUserActivity;

    var authStatus = config.authStatus;
    final hasLoginService = Sint.isRegistered<LoginService>();
    if (hasLoginService) {
      try {
        authStatus = Sint.find<LoginService>().getAuthStatus();
      } catch (e, st) {
        NeomErrorLogger.recordErrorLight(
          e,
          st,
          module: 'neom_audio_player',
          operation: 'resolvePlaybackAuthStatus',
        );
      }
    }

    // loggedIn without canPersistUserActivity means Firebase or the local user
    // is still loading. It must not be downgraded to a guest entitlement.
    final isSessionReady =
        isAuthenticated ||
        (hasLoginService && authStatus == AuthStatus.notLoggedIn) ||
        (PublicCatalogReadPolicy.enabled && authStatus == AuthStatus.notLoggedIn);

    var hasFullSubscription = false;
    var ownsCurrentTrack = false;
    if (isAuthenticated && Sint.isRegistered<UserService>()) {
      try {
        final u = userServiceImpl.user;
        hasFullSubscription =
            userServiceImpl.subscriptionLevel.value >
                SubscriptionLevel.freemium.value ||
            u.subscriptionId.isNotEmpty ||
            u.userRole.value > UserRole.subscriber.value;
        if (!hasFullSubscription && currentMediaItem != null) {
          ownsCurrentTrack = CaseteSessionFields.listenerOwnsItem(
            extras: currentMediaItem!.extras,
            itemId: currentMediaItem!.id,
            listenerEmail: u.email,
            listenerProfileIds: [
              userServiceImpl.profile.id,
              ...u.profiles.map((p) => p.id),
            ],
            legacyReleaseItemIds: u.releaseItemIds,
          );
        }
      } catch (e, st) {
        NeomErrorLogger.recordErrorLight(
          e,
          st,
          module: 'neom_audio_player',
          operation: 'resolvePlaybackSubscription',
        );
      }
    }

    var hasActiveTrial = false;
    final isPublicDomainItem = isPublicDomainMediaItem(currentMediaItem);
    final publicCatalogPlayback = PublicCatalogReadPolicy.unmeteredPlayback;
    if (isPublicDomainItem) {
      isFree = true;
      isCaseteElegible = false;
    }
    if (!isFree &&
        !isPublicDomainItem &&
        !ownsCurrentTrack &&
        !publicCatalogPlayback &&
        isSessionReady &&
        !hasFullSubscription) {
      try {
        final dailyTrialUsage = await CaseteTrialUsageManager()
            .getDailyTrialUsage();
        final limit = isAuthenticated
            ? AudioPlayerConstants.trialDuration
            : AudioPlayerConstants.guestTrialDuration;
        hasActiveTrial = dailyTrialUsage < limit;
      } catch (e, st) {
        // Quota storage being unavailable cannot turn into unlimited playback.
        NeomErrorLogger.recordErrorLight(
          e,
          st,
          module: 'neom_audio_player',
          operation: 'resolvePlaybackTrial',
        );
      }
    }

    allowFullAccess =
        hasFullSubscription ||
        ownsCurrentTrack ||
        publicCatalogPlayback ||
        isFree;
    allowFreeTrial = hasActiveTrial;

    return PlaybackAccessPolicy.evaluate(
      PlaybackAccessSnapshot(
        isSessionReady: isSessionReady,
        isAuthenticated: isAuthenticated,
        hasFullSubscription: hasFullSubscription || ownsCurrentTrack,
        hasActiveTrial: hasActiveTrial,
        isPubliclyFree: isFree || publicCatalogPlayback || isPublicDomainItem,
      ),
      origin: origin,
    );
  }

  /// Single gate used by every path capable of starting or continuing audio.
  Future<PlaybackAccessDecision> _authorizePlayback(
    PlaybackRequestOrigin origin, {
    bool showFeedback = true,
  }) async {
    if (isAdMediaItem(currentMediaItem)) {
      return const PlaybackAccessDecision.allow(
        PlaybackAccessReason.externalAuthorization,
      );
    }
    final grant = _ephemeralGrant;
    if (grant != null || _isEphemeral(currentMediaItem)) {
      final item = currentMediaItem;
      if (grant != null &&
          item != null &&
          grant.permits(item.id, item.extras?['url']?.toString() ?? '')) {
        return const PlaybackAccessDecision.allow(
          PlaybackAccessReason.externalAuthorization,
        );
      }
      await stop();
      return const PlaybackAccessDecision.deny(
        PlaybackAccessReason.sessionNotReady,
      );
    }
    PlaybackAccessDecision decision;
    try {
      await enforcePersonalStateBoundary();
      decision = await _resolvePlaybackAccess(origin);
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'authorizePlayback',
      );
      decision = const PlaybackAccessDecision.deny(
        PlaybackAccessReason.sessionNotReady,
      );
    }

    if (decision.allowed) return decision;

    // A denied transport request must also stop audio that was already active;
    // returning alone would let a skip/recovery request leave it playing.
    if (player.playing) await pause();
    isLoadingAudio.value = false;

    if (!showFeedback) return decision;
    switch (decision.reason) {
      case PlaybackAccessReason.guestTrialExhausted:
        if (Sint.context != null) {
          AuthGuard.showGuestModal(Sint.context!);
        }
      case PlaybackAccessReason.freemiumTrialExhausted:
        if (origin != PlaybackRequestOrigin.trialTimer &&
            await _offerRewardedAudioUnlock()) {
          return const PlaybackAccessDecision.allow(
            PlaybackAccessReason.activeTrial,
          );
        }
        if (AppConfig.instance.appInUse == AppInUse.g && Sint.context != null) {
          PaywallSheet.showGigMusic(Sint.context!);
        } else {
          AppUtilities.showSnackBar(
            title: AppTranslationConstants.trialEnded.tr,
            message: AppTranslationConstants.trialEndedMessage.tr,
          );
        }
      case PlaybackAccessReason.sessionNotReady:
        AppConfig.logger.d(
          'Playback blocked while authentication/entitlement is resolving.',
        );
      case PlaybackAccessReason.publicContent:
      case PlaybackAccessReason.externalAuthorization:
      case PlaybackAccessReason.fullSubscription:
      case PlaybackAccessReason.activeTrial:
        break;
    }
    return decision;
  }

  Future<bool> _offerRewardedAudioUnlock() async {
    final unlockFn = NeomAdRegistry.showRewardedUnlockFn;
    if (unlockFn == null ||
        !NeomAdRegistry.shouldShowExternalAds ||
        _rewardedAudioUnlocksUsed >= _maxRewardedAudioUnlocksPerSession ||
        Sint.context == null) {
      return false;
    }
    try {
      final rewarded = await unlockFn(
        placement: AdPlacement.playerRewarded,
        contextKeywords: <String>[
          if ((currentMediaItem?.title ?? '').trim().isNotEmpty)
            currentMediaItem!.title.trim(),
          if ((currentMediaItem?.artist ?? '').trim().isNotEmpty)
            currentMediaItem!.artist!.trim(),
        ],
        context: Sint.context,
      );
      if (!rewarded) return false;
      _rewardedAudioUnlocksUsed++;
      CaseteTrialUsageManager().setDailyTrialUsage(-1800);
      allowFreeTrial = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  void _handleAdPositionTick(Duration position) {
    final item = currentMediaItem ?? mediaItem.value;
    if (!isAdMediaItem(item) || !player.playing) return;
    final spec = AudioAdBreakSpec.fromMediaItemExtras(item?.extras);
    if (spec == null) return;

    void fireOnce(String event) {
      final key = '${item!.id}:$event';
      if (_firedAdMilestones.add(key)) {
        NeomAdRegistry.onAudioAdTrackingEventFn?.call(spec, event);
      }
    }

    if (position.inMilliseconds >= 250) {
      fireOnce('impression');
    }

    final totalMs =
        (player.duration ?? Duration(seconds: spec.durationSeconds))
            .inMilliseconds;
    if (totalMs > 0) {
      final ratio = position.inMilliseconds / totalMs;
      if (ratio >= 0.25) fireOnce('firstQuartile');
      if (ratio >= 0.50) fireOnce('midpoint');
      if (ratio >= 0.75) fireOnce('thirdQuartile');
    }

    if (position.inSeconds >= spec.skipAfterSeconds) {
      final unlockKey = '${item!.id}:skipUnlocked';
      if (_firedAdMilestones.add(unlockKey)) {
        _broadcastState(player.playbackEvent);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Playback error recovery
  // ---------------------------------------------------------------------------

  /// Central funnel for every playback failure (dead URL, network drop,
  /// undecodable media). Decides via [PlaybackErrorRecovery] whether to retry
  /// the same track, skip it, or give up — and arms a connectivity watcher
  /// when the failure coincides with being offline.
  ///
  /// Re-entrant safe: error bursts (a failing load often emits several events)
  /// coalesce into [_pendingPlaybackError] and are processed sequentially.
  Future<void> _handlePlaybackError(Object error) async {
    final access = await _authorizePlayback(
      PlaybackRequestOrigin.recovery,
      showFeedback: false,
    );
    if (!access.allowed) return;

    if (_recoveringFromError) {
      _pendingPlaybackError = error;
      return;
    }
    _recoveringFromError = true;
    try {
      final itemId = currentMediaItem?.id ?? mediaItem.value?.id ?? '';
      NeomErrorLogger.recordErrorLight(
        error,
        StackTrace.current,
        module: 'neom_audio_player',
        operation: 'playbackError',
      );

      final queueItems = queue.value;
      final currentIndex = queueItems.indexWhere((item) => item.id == itemId);
      final hasNext = currentIndex >= 0 && currentIndex + 1 < queueItems.length;

      final action = _errorRecovery.registerError(itemId, hasNext: hasNext);
      AppConfig.logger.w(
        'Playback error on "$itemId" '
        '(item attempt ${_errorRecovery.sameItemErrors}, '
        'total ${_errorRecovery.totalAttempts}) -> ${action.name}',
      );

      switch (action) {
        case PlaybackRecoveryAction.retrySame:
          if (_errorRecovery.sameItemErrors == 1) {
            _showRecoverySnack(AppTranslationConstants.playbackErrorRetrying);
          }
          // Small linear backoff before re-attempting the failing source.
          await Future.delayed(
            Duration(seconds: _errorRecovery.sameItemErrors),
          );
          // Before blindly reloading the same (possibly stale) URL, ask
          // registered resolvers for a fresh one — or bypass the quality
          // swap when the swapped variant is what 404s.
          var reloaded = await _tryResolveFreshUrl(itemId);
          reloaded = reloaded || await _reloadCurrentItem();
          if (!reloaded) {
            // The reload failed synchronously (no new stream error will fire);
            // feed it back so escalation keeps moving.
            _pendingPlaybackError ??= Exception('Reload failed for $itemId');
          }
          break;
        case PlaybackRecoveryAction.skipNext:
          _showRecoverySnack(AppTranslationConstants.playbackErrorSkipped);
          await skipToNext();
          break;
        case PlaybackRecoveryAction.giveUp:
          _showRecoverySnack(AppTranslationConstants.playbackErrorStopped);
          _errorRecovery.reset();
          if (!await _isOnline()) {
            // Offline: resume automatically as soon as connectivity returns.
            _awaitingConnectivity = true;
            _watchConnectivityForResume();
          }
          await pause();
          break;
      }
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_handlePlaybackError',
      );
    } finally {
      _recoveringFromError = false;
      final pending = _pendingPlaybackError;
      _pendingPlaybackError = null;
      if (pending != null) {
        unawaited(Future.microtask(() => _handlePlaybackError(pending)));
      }
    }
  }

  /// Attempts to obtain a FRESH URL for the failing item and rebuild its
  /// audio source in place. Two paths:
  ///
  /// 1. Registered [MediaUrlResolver]s (modules with a source-specific
  ///    refresh path: expired signed URLs, rotated CDN links…).
  /// 2. Built-in quality-swap bypass: when the configured preferred quality
  ///    rewrote `_96.` to a variant that does not exist server-side, retry
  ///    the original baseline file with [AudioQualitySwap.noSwapFlag] set.
  ///
  /// Returns true when a fresh source was built and playback restarted.
  Future<bool> _tryResolveFreshUrl(String itemId) async {
    final initialAccess = await _authorizePlayback(
      PlaybackRequestOrigin.recovery,
      showFeedback: false,
    );
    if (!initialAccess.allowed) return false;

    try {
      final matches = queue.value.where((e) => e.id == itemId);
      final item = matches.isNotEmpty
          ? matches.first
          : (currentMediaItem?.id == itemId ? currentMediaItem : null);
      if (item == null) return false;

      final extras = item.extras ?? <String, dynamic>{};
      Map<String, dynamic> newExtras;

      final freshUrl = await urlResolverRegistry.resolveFreshUrl(
        itemId,
        extras,
      );
      if (freshUrl != null) {
        AppConfig.logger.i('Fresh URL resolved for "$itemId"');
        newExtras = {...extras, 'url': freshUrl};
      } else {
        final originalUrl = extras['url']?.toString() ?? '';
        final preferredQuality = AppConfig.instance.canPersistUserActivity
            ? playerHiveController.preferredQuality
            : '';
        final canBypassSwap =
            extras[AudioQualitySwap.noSwapFlag] != true &&
            AudioQualitySwap.wouldSwap(originalUrl, preferredQuality);
        if (!canBypassSwap) return false;
        AppConfig.logger.w(
          'Quality-swapped URL failed for "$itemId" — '
          'retrying the original baseline file',
        );
        newExtras = {...extras, AudioQualitySwap.noSwapFlag: true};
      }

      final updated = item.copyWith(extras: newExtras);
      final source = await _itemToSource(updated);
      if (source == null) return false;

      final index = queue.value.indexWhere((e) => e.id == itemId);
      final sequenceLength = player.audioSource?.sequence.length ?? 0;
      if (index >= 0 && index < sequenceLength) {
        // Replace the source IN PLACE so queue order and position survive.
        await player.removeAudioSourceAt(index);
        await player.insertAudioSource(index, source);
        if (currentMediaItem?.id == itemId) currentMediaItem = updated;
        await player.seek(Duration.zero, index: index);
        final access = await _authorizePlayback(
          PlaybackRequestOrigin.recovery,
          showFeedback: false,
        );
        if (!access.allowed) return false;
        await _startAudioPlayback(_playEpoch);
        return true;
      }
      if (currentMediaItem?.id == itemId) {
        currentMediaItem = updated;
        await player.setAudioSource(source);
        final access = await _authorizePlayback(
          PlaybackRequestOrigin.recovery,
          showFeedback: false,
        );
        if (!access.allowed) return false;
        await _startAudioPlayback(_playEpoch);
        return true;
      }
      return false;
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_tryResolveFreshUrl',
      );
      return false;
    }
  }

  /// Re-attempts the current track. When the item is part of a loaded queue
  /// this re-seeks the current index, which forces just_audio to reload that
  /// segment; when the sequence is empty (the item never became a source)
  /// a fresh standalone source is built. Returns false when the reload could
  /// not even be attempted (caller must keep escalating).
  Future<bool> _reloadCurrentItem() async {
    final initialAccess = await _authorizePlayback(
      PlaybackRequestOrigin.recovery,
      showFeedback: false,
    );
    if (!initialAccess.allowed) return false;

    try {
      final item = currentMediaItem;
      if (item == null) return false;

      if (player.audioSource == null ||
          (player.audioSource?.sequence.isEmpty ?? true)) {
        final source = await _itemToSource(item);
        if (source == null) return false;
        await player.setAudioSource(source);
        final access = await _authorizePlayback(
          PlaybackRequestOrigin.recovery,
          showFeedback: false,
        );
        if (!access.allowed) return false;
        await _startAudioPlayback(_playEpoch);
        return true;
      }

      await player.seek(Duration.zero, index: player.currentIndex ?? 0);
      final access = await _authorizePlayback(
        PlaybackRequestOrigin.recovery,
        showFeedback: false,
      );
      if (!access.allowed) return false;
      await _startAudioPlayback(_playEpoch);
      return true;
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_reloadCurrentItem',
      );
      return false;
    }
  }

  Future<bool> _isOnline() async {
    try {
      final results = await Connectivity().checkConnectivity();
      return !results.contains(ConnectivityResult.none);
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_isOnline',
      );
      // Fail-open: assume online so recovery does not stall on platforms
      // where the connectivity plugin is unavailable.
      return true;
    }
  }

  /// One-shot watcher that reloads the failed track once connectivity returns.
  /// Rearmed on every offline give-up; cancelled when playback becomes ready.
  void _watchConnectivityForResume() {
    if (_connectivitySubscription != null) return;
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen(
      (results) async {
        final online = !results.contains(ConnectivityResult.none);
        if (online && _awaitingConnectivity && currentMediaItem != null) {
          _awaitingConnectivity = false;
          AppConfig.logger.i(
            'Connectivity restored — resuming playback recovery',
          );
          await _reloadCurrentItem();
        }
      },
      onError: (Object e, StackTrace st) {
        NeomErrorLogger.recordErrorLight(
          e,
          st,
          module: 'neom_audio_player',
          operation: '_watchConnectivityForResume',
        );
      },
    );
  }

  /// Throttled user feedback: error storms must not queue dozens of snackbars.
  void _showRecoverySnack(String messageKey) {
    final now = DateTime.now();
    if (now.difference(_lastRecoverySnackAt).inSeconds < 4) return;
    _lastRecoverySnackAt = now;
    AppUtilities.showSnackBar(
      title: AppTranslationConstants.error,
      message: messageKey,
    );
  }

  Future<void> loadLastQueue() async {
    if (!restoreLastQueue || _preparingEphemeral || _ephemeralGrant != null) {
      return;
    }
    AppConfig.logger.d('Loading last queue from Hive');
    final ephemeralGeneration = _ephemeralGeneration;

    final canPersist = AppConfig.instance.canPersistUserActivity;
    _lastPersonalAccessAllowed = canPersist;
    await playerHiveController.init();
    if (!canPersist) {
      AppConfig.logger.d(
        'Guest or unloaded user; cached queue restoration skipped.',
      );
      return;
    }

    if (playerHiveController.loadStart) {
      await Future.delayed(
        const Duration(milliseconds: 500),
      ); // Agrega un breve delay para dar tiempo a otros procesos
      if (_preparingEphemeral ||
          _ephemeralGrant != null ||
          ephemeralGeneration != _ephemeralGeneration) {
        return;
      }
      final List lastQueueList = playerHiveController.lastQueueList;
      if (lastQueueList.isNotEmpty) {
        final List<MediaItem> lastQueue = lastQueueList
            .map((e) => MediaItemMapper.fromJSON(e as Map))
            .toList();

        if (lastQueue.isNotEmpty) {
          try {
            final sources = await _itemsToSources(lastQueue);
            if (_preparingEphemeral ||
                _ephemeralGrant != null ||
                ephemeralGeneration != _ephemeralGeneration) {
              return;
            }
            final lastIndex = playerHiveController.lastIndex;
            // Load straight at the saved position. Loading index 0 and then
            // seeking started a second source at every app start — with the
            // full-file cache, a second whole download.
            await player.setAudioSources(
              sources,
              initialIndex: lastIndex >= 0 && lastIndex < sources.length
                  ? lastIndex
                  : 0,
              initialPosition: Duration(seconds: playerHiveController.lastPos),
            );
          } catch (e, st) {
            NeomErrorLogger.recordError(
              e,
              st,
              module: 'neom_audio_player',
              operation: 'loadLastQueue',
            );
          }
        }
      }
    }
  }

  Future<void> gotoLastIndexAndPosition() async {
    final int lastIndex = playerHiveController.lastIndex;
    final int lastPos = playerHiveController.lastPos;
    if (lastIndex != 0 || lastPos > 0) {
      await player.seek(Duration(seconds: lastPos), index: lastIndex);
    }
  }

  /// Broadcasts the current state to all clients.
  Timer? _broadcastDebounceTimer;
  bool? _lastBroadcastPlaying;

  void _broadcastState(PlaybackEvent event) {
    final playing = player.playing;
    // Bypass debounce for play/pause changes (needs immediate UI feedback)
    if (_lastBroadcastPlaying != playing) {
      _broadcastDebounceTimer?.cancel();
      _broadcastDebounceTimer = null;
      _lastBroadcastPlaying = playing;
      if (playing && Sint.isRegistered<MediaPlayerService>()) {
        Sint.find<MediaPlayerService>().pauseAllVideos();
      }
      _doBroadcastState(event);
      return;
    }
    // Debounce other rapid calls (e.g. buffering updates)
    _broadcastDebounceTimer?.cancel();
    _broadcastDebounceTimer = Timer(const Duration(milliseconds: 50), () {
      _doBroadcastState(event);
    });
  }

  void _doBroadcastState(PlaybackEvent event) {
    try {
      final playing = player.playing;
      bool liked = _currentItemLiked;
      final adPlaying = isAdMediaItem(currentMediaItem);
      final ephemeral =
          _ephemeralGrant != null || _isEphemeral(currentMediaItem);
      final controls = <MediaControl>[
        if (!ephemeral) ...[
          if (liked) unlikeControl else likeControl,
          MediaControl.skipToPrevious,
        ],
        if (playing) MediaControl.pause else MediaControl.play,
        if (!ephemeral || (adPlaying && canSkipCurrentAd))
          MediaControl.skipToNext,
        MediaControl.stop,
      ];
      final queueIndex = NeomAudioUtilities.getQueueIndex(
        player,
        event.currentIndex,
      );

      playbackState.add(
        playbackState.value.copyWith(
          controls: controls,
          systemActions: adPlaying
              ? const <MediaAction>{}
              : ephemeral
              ? const {MediaAction.seek}
              : NeomAudioUtilities.mediaActions,
          androidCompactActionIndices: ephemeral
              ? List<int>.generate(
                  controls.length.clamp(0, 2),
                  (index) => index,
                )
              : playerHiveController.preferredCompactNotificationButtons
                    .where((index) => index >= 0 && index < controls.length)
                    .take(3)
                    .toList(),
          processingState: const {
            ProcessingState.idle: AudioProcessingState.idle,
            ProcessingState.loading: AudioProcessingState.loading,
            ProcessingState.buffering: AudioProcessingState.buffering,
            ProcessingState.ready: AudioProcessingState.ready,
            ProcessingState.completed: AudioProcessingState.completed,
          }[player.processingState]!,
          playing: playing,
          updatePosition: player.position,
          bufferedPosition: player.bufferedPosition,
          speed: player.speed,
          queueIndex: queueIndex,
        ),
      );
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_doBroadcastState',
      );
    }
  }

  Future<void> refreshLink(Map newData) async {
    AppConfig.logger.i(
      'Audio Player refreshLink | received new link for ${newData['title']}',
    );
    final MediaItem newItem = MediaItemMapper.fromJSON(newData);

    final index = queue.value.indexWhere((e) => e.id == newItem.id);
    final sequenceLength = player.audioSource?.sequence.length ?? 0;
    if (index >= 0 && index < sequenceLength) {
      // Replace the stale source IN PLACE (previously this appended a
      // duplicate at the end of the queue, leaving the dead one behind).
      final source = await _itemToSource(newItem);
      if (source != null) {
        AppConfig.logger.i('player | replacing refreshed item at index $index');
        await player.removeAudioSourceAt(index);
        await player.insertAudioSource(index, source);
        return;
      }
    }

    AppConfig.logger.i('player | inserting refreshed item');
    addQueueItem(newItem);
  }

  Future<AudioSource?> _itemToSource(MediaItem mediaItem) async {
    AudioSource? audioSource;
    AppConfig.logger.d(
      "Moving mediaItem ${mediaItem.title} to audioSource for Music Player ",
    );
    try {
      if (isAdMediaItem(mediaItem)) {
        final adUrl = mediaItem.extras?['url']?.toString().trim() ?? '';
        if (adUrl.isEmpty) return null;
        if (adUrl.startsWith('packages/') || adUrl.startsWith('assets/')) {
          audioSource = kIsWeb
              ? AudioSource.uri(Uri.base.resolve('/assets/$adUrl'))
              : AudioSource.uri(Uri.parse('asset:///$adUrl'));
        } else if (adUrl.startsWith('asset:///')) {
          final assetKey = adUrl.substring('asset:///'.length);
          audioSource = kIsWeb
              ? AudioSource.uri(Uri.base.resolve('/assets/$assetKey'))
              : AudioSource.uri(Uri.parse(adUrl));
        } else {
          audioSource = AudioSource.uri(Uri.parse(adUrl));
        }
        _mediaItemExpando[audioSource] = mediaItem;
        return audioSource;
      }
      final grant = _ephemeralGrant;
      if (grant != null || _isEphemeral(mediaItem)) {
        final url = mediaItem.extras?['url']?.toString() ?? '';
        if (grant == null || !grant.permits(mediaItem.id, url)) {
          throw StateError('The external audio grant is no longer valid.');
        }
        // Never apply quality rewrites, personal downloads or whole-file cache
        // to a scoped URL. Every retry must match the original grant exactly.
        audioSource = AudioSource.uri(grant.uri);
        _mediaItemExpando[audioSource] = decorateEphemeralItem(mediaItem);
        return audioSource;
      }
      if (mediaItem.artUri.toString().startsWith('file:')) {
        final rawUrl = mediaItem.extras?['url']?.toString() ?? '';
        final localPath = _extractLocalFilePath(rawUrl);
        audioSource = AudioSource.uri(
          localPath.isNotEmpty ? Uri.file(localPath) : Uri.file(rawUrl),
          tag: mediaItem.id,
        );
      } else {
        // Offline-first resolution: a valid downloaded file wins. When the
        // entry is stale (file deleted, zero-length, corrupted partial) the
        // Hive record is removed and playback FALLS BACK to the network —
        // previously any missing/offline entry left audioSource null and the
        // track died in silence.
        bool offlineResolved = false;
        final canUsePersonalPlaybackState =
            AppConfig.instance.canPersistUserActivity;
        final isPublicDomain = isPublicDomainMediaItem(mediaItem);

        // Direct local-file resolution (e.g. local audiobooks or offline
        // downloaded tracks on mobile/desktop). Safe for both guests and
        // signed-in users.
        if (!kIsWeb) {
          final rawLocalPath =
              mediaItem.extras?['localPath']?.toString().trim() ?? '';
          final rawUrl = mediaItem.extras?['url']?.toString().trim() ?? '';
          final candidatePath = _extractLocalFilePath(rawLocalPath).isNotEmpty
              ? _extractLocalFilePath(rawLocalPath)
              : _extractLocalFilePath(rawUrl);
          if (candidatePath.isNotEmpty) {
            final localFile = File(candidatePath);
            if (localFile.existsSync() && localFile.lengthSync() > 0) {
              audioSource = AudioSource.uri(
                Uri.file(candidatePath),
                tag: mediaItem.id,
              );
              offlineResolved = true;
            }
          }
        }

        if (!offlineResolved &&
            !kIsWeb &&
            ((canUsePersonalPlaybackState && playerHiveController.useDownload) ||
                isPublicDomain)) {
          AppConfig.logger.d("Looking for files from downloads");
          final downloadsBox = await AppHiveController().getBox(
            AppHiveBox.downloads.name,
          );
          if (downloadsBox.containsKey(mediaItem.id)) {
            final path = downloadsBox.get(mediaItem.id)['path'].toString();
            final file = File(path);
            if (path.isNotEmpty && file.existsSync() && file.lengthSync() > 0) {
              audioSource = AudioSource.uri(Uri.file(path), tag: mediaItem.id);
              offlineResolved = true;
            } else {
              AppConfig.logger.w(
                'Stale download entry for ${mediaItem.title} '
                '(path: $path) — removing it and falling back to network',
              );
              await downloadsBox.delete(mediaItem.id);
            }
          }
        }
        if (!offlineResolved) {
          String audioUrl = '';
          if (mediaItem.extras!['url'] != null &&
              mediaItem.extras!['url'].toString().isNotEmpty) {
            audioUrl = mediaItem.extras!['url'].toString();
            // The quality rewrite may point to a variant that does not exist
            // server-side; the recovery flow sets noQualitySwap on the item
            // to retry the original baseline file. Never rewrite public-domain
            // or local/blob URLs.
            final skipQualitySwap =
                isPublicDomain ||
                audioUrl.startsWith('blob:') ||
                audioUrl.startsWith('file:') ||
                mediaItem.extras?[AudioQualitySwap.noSwapFlag] == true;
            if (!skipQualitySwap) {
              audioUrl = AudioQualitySwap.apply(
                audioUrl,
                canUsePersonalPlaybackState
                    ? playerHiveController.preferredQuality
                    : '',
              );
            }
          }

          if (!audioUrl.startsWith('blob:') &&
              AudioCachePolicy.canCacheFully(
                isWeb: kIsWeb,
                canPersistUserActivity: canUsePersonalPlaybackState,
                subscriptionLevel: _currentSubscriptionLevel(),
                cacheSetting: playerHiveController.cacheSong,
                isInternalUrl: CoreUtilities.isInternal(audioUrl),
              )) {
            final cached = LockCachingAudioSource(Uri.parse(audioUrl));
            // Keeps songs the listener actually plays at the back of the
            // eviction line (AudioCacheStore.enforceLimit).
            unawaited(cached.cacheFile.then(AudioCacheStore.markPlayed));
            audioSource = cached;
          } else {
            audioSource = AudioSource.uri(Uri.parse(audioUrl), tag: mediaItem.id);
          }
        }
      }

      if (audioSource != null) {
        _mediaItemExpando[audioSource] = mediaItem;
      } else {
        AppConfig.logger.w('No audio source created for ${mediaItem.title}');
      }
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_itemToSource',
      );
    }

    return audioSource;
  }

  /// The listener's subscription, or null while it is unknown. Unknown
  /// streams: a full-file cache is only granted on a known subscription.
  SubscriptionLevel? _currentSubscriptionLevel() {
    if (!Sint.isRegistered<UserService>()) return null;
    try {
      return userServiceImpl.subscriptionLevel;
    } catch (_) {
      return null;
    }
  }

  Future<AudioSource?> _itemToSourceWithRetry(
    MediaItem mediaItem, {
    int maxRetries = 2,
  }) async {
    AudioSource? source = await _itemToSource(mediaItem);
    int attempt = 0;
    while (source == null && attempt < maxRetries) {
      attempt++;
      AppConfig.logger.w('Retry $attempt/$maxRetries for ${mediaItem.title}');
      await Future.delayed(const Duration(seconds: 1));
      source = await _itemToSource(mediaItem);
    }
    if (source == null) {
      AppConfig.logger.e(
        'Failed to create audio source for ${mediaItem.title} after $maxRetries retries',
      );
    }
    return source;
  }

  Future<List<AudioSource>> _itemsToSources(List<MediaItem> mediaItems) async {
    final List<AudioSource> sources = [];

    try {
      for (final element in mediaItems) {
        AudioSource? src = await _itemToSource(element);
        if (src != null) sources.add(src);
      }
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_itemsToSources',
      );
    }
    return sources;
  }

  @override
  Future<void> onTaskRemoved() async {
    final bool stopForegroundService =
        PlayerHiveController().stopForegroundService;
    if (stopForegroundService) {
      await stop();
    }
  }

  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) async {
    switch (parentMediaId) {
      case AudioService.recentRootId:
        return _recentSubject.value;
      default:
        return queue.value;
    }
  }

  @override
  rx.ValueStream<Map<String, dynamic>> subscribeToChildren(
    String parentMediaId,
  ) {
    switch (parentMediaId) {
      case AudioService.recentRootId:
        final stream = _recentSubject.map((_) => <String, dynamic>{});
        return _recentSubject.hasValue
            ? stream.shareValueSeeded(<String, dynamic>{})
            : stream.shareValue();
      default:
        return Stream.value(
          queue.value,
        ).map((_) => <String, dynamic>{}).shareValue();
    }
  }

  Future<void> startService() async {
    if (player.playing) return;

    AppConfig.logger.d('Starting AudioPlayer Service');
    // The full-file cache never evicts on its own; keep it under its cap.
    unawaited(AudioCacheStore.enforceLimit());
    await player.setAudioSources([]);
    await loadLastQueue();
    await setListeners();
  }

  /// Enforces personal playback state boundaries when crossing guest/auth:
  /// - Authenticated -> Guest (logout): stops playback and wipes in-memory
  ///   queue/history so a guest never sees the prior account's personal queue.
  /// - Guest -> Authenticated (login): preserves active playback/queue (such as
  ///   an offline-first public-domain audiobook) so signing in never cuts off
  ///   what the user was listening to, while still resetting the CASETE listen
  ///   clock so pre-login guest minutes are never billed as royalties, and
  ///   immediately persisting the active queue/position to Hive.
  Future<void> enforcePersonalStateBoundary() async {
    final canPersist = AppConfig.instance.canPersistUserActivity;
    final previousCanPersist = _lastPersonalAccessAllowed;
    final sessionChanged =
        previousCanPersist != null && previousCanPersist != canPersist;
    _lastPersonalAccessAllowed = canPersist;

    // Refresh/reset settings before any new queue is materialized. Without
    // this, a handler reused after logout could still read the previous
    // account's download/cache preferences even after its queue was cleared.
    await playerHiveController.init();

    if (!sessionChanged) return;

    // Never attribute pre-transition listening minutes to CASETE royalties.
    _listenClock.clear();
    _clockItem = null;
    _windowPersistable = false;

    final loggingInWithActivePlayback =
        previousCanPersist == false &&
        canPersist &&
        (currentMediaItem != null || queue.value.isNotEmpty);

    if (loggingInWithActivePlayback) {
      await addLastQueue(queue.value);
      await playerHiveController.setLastIndexAndPos(
        player.currentIndex ?? 0,
        player.position.inSeconds,
      );
      AppConfig.logger.d(
        'Preserved active audio playback across guest -> authenticated login.',
      );
      return;
    }

    await player.stop();
    await player.setAudioSources([]);
    currentMediaItem = null;
    mediaItem.add(null);
    queue.add(const <MediaItem>[]);
    _recentSubject.add(const <MediaItem>[]);
    _currentItemLiked = false;
    AppConfig.logger.d(
      'Cleared audio state after crossing the guest/auth boundary.',
    );
  }

  Future<void> addLastQueue(List<MediaItem> queue) async {
    if (!AppConfig.instance.canPersistUserActivity) return;

    if (_ephemeralGrant != null) return;
    queue = queue.where((item) => !_isEphemeral(item)).toList();
    if (queue.isNotEmpty) {
      AppConfig.logger.d('Saving last queue');
      final lastQueue = queue.map((item) {
        return MediaItemMapper.toJSON(item);
      }).toList();
      playerHiveController.setLastQueue(lastQueue);
    }
  }

  Future<void> skipToMediaItem(String id, {int index = 0}) async {
    AppConfig.logger.t('skipToMediaItem $id');

    final queueIndex = queue.value.indexWhere((item) => item.id == id);
    if (queueIndex >= 0) {
      index = queueIndex;
      AppConfig.logger.t(
        'SkipToMediaItem: mediaItem found in queue with Index $index',
      );
      await player.seek(
        Duration.zero,
        index: player.shuffleModeEnabled && index != 0
            ? player.shuffleIndices[index]
            : index,
      );
    } else {
      AppConfig.logger.w('skipToMediaItem: ID $id not found in queue');
    }
  }

  @override
  Future<void> addQueueItem(MediaItem mediaItem) async {
    AppConfig.logger.d('addQueueItem');
    AudioSource? res = await _itemToSource(mediaItem);
    if (res != null) {
      await player.addAudioSource(res);
    }
  }

  @override
  Future<void> addQueueItems(List<MediaItem> mediaItems) async {
    AppConfig.logger.d('addQueueItems');
    final newSources = await _itemsToSources(mediaItems);
    if (newSources.isNotEmpty) {
      await player.addAudioSources(newSources);
    }
  }

  @override
  Future<void> insertQueueItem(int index, MediaItem mediaItem) async {
    AppConfig.logger.d('insertQueueItem');
    AudioSource? res = await _itemToSource(mediaItem);
    if (res != null) {
      final sequenceLength = player.audioSource?.sequence.length ?? 0;
      if (index <= sequenceLength) {
        await player.insertAudioSource(index, res);
      }
    }
  }

  @override
  Future<void> updateQueue(List<MediaItem> newQueue) async {
    AppConfig.logger.d(
      "Updating Music Player Queue with ${newQueue.length} items",
    );
    try {
      final List<AudioSource> sources = await _itemsToSources(newQueue);
      if (sources.length != newQueue.length) {
        throw StateError('The audio queue contains an unavailable source.');
      }
      await player.setAudioSources(sources);
      this.queue.add(newQueue);
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'updateQueue',
      );
      await player.stop();
      await player.setAudioSources([]);
      currentMediaItem = null;
      mediaItem.add(null);
      queue.add(const <MediaItem>[]);
      rethrow;
    }
  }

  @override
  Future<void> updateMediaItem(MediaItem mediaItem) async {
    AppConfig.logger.d('updateMediaItem');
    final index = queue.value.indexWhere((item) => item.id == mediaItem.id);
    if (index != -1 && index < player.sequence.length) {
      _mediaItemExpando[player.sequence[index]] = mediaItem;
    }
  }

  @override
  Future<void> removeQueueItem(MediaItem mediaItem) async {
    AppConfig.logger.d('removeQueueItem');
    final index = queue.value.indexWhere((item) => item.id == mediaItem.id);
    if (index != -1) await removeQueueItemAt(index);
  }

  @override
  Future<void> removeQueueItemAt(int index) async {
    AppConfig.logger.d('removeQueueItemAt at index: $index');
    final sequenceLength = player.audioSource?.sequence.length ?? 0;
    if (index < sequenceLength) {
      await player.removeAudioSourceAt(index);
    }
  }

  @override
  Future<void> moveQueueItem(int currentIndex, int newIndex) async {
    AppConfig.logger.d('moveQueueItem from index: $currentIndex to $newIndex');
    final sequenceLength = player.audioSource?.sequence.length ?? 0;
    if (currentIndex < sequenceLength && newIndex < sequenceLength) {
      await player.moveAudioSource(currentIndex, newIndex);
    }
  }

  @override
  Future<void> skipToNext() async {
    AppConfig.logger.d('skipToNext');
    if (isAdMediaItem(currentMediaItem)) {
      if (!canSkipCurrentAd) return;
      final adId = currentMediaItem!.id;
      _skippedAdItemIds.add(adId);
      final spec = currentAdBreakSpec;
      if (spec != null) {
        NeomAdRegistry.onAudioAdTrackingEventFn?.call(spec, 'skip');
      }
    }
    final access = await _authorizePlayback(PlaybackRequestOrigin.skipNext);
    if (!access.allowed) return;
    if (currentMediaItem == null) return;

    // The skipped item's casete session is saved by the mediaItem listener
    // when the item changes, like any other item change.
    int index = queue.value.indexWhere(
      (item) => item.id == currentMediaItem!.id,
    );
    if (index >= 0 && index + 1 < queue.value.length) {
      MediaItem nextMedia = queue.value.elementAt(index + 1);
      currentMediaItem = nextMedia;
      setItemInMediaPlayers();
      await player.seekToNext();
    }
  }

  /// This is called when the user presses the "like" button.
  @override
  Future<void> fastForward() async {
    AppConfig.logger.d('');
    if (_ephemeralGrant != null || _isEphemeral(mediaItem.value)) return;
    if (!AppConfig.instance.canPersistUserActivity) return;

    if (mediaItem.value?.id != null) {
      await _playlistHiveController.addItemToPlaylist(
        AppHiveBox.favoriteItems.name,
        mediaItem.value!,
      );
      _currentItemLiked = true;
      _broadcastState(player.playbackEvent);
    }
  }

  @override
  Future<void> rewind() async {
    AppConfig.logger.d('rewind');
    if (_ephemeralGrant != null || _isEphemeral(mediaItem.value)) return;
    if (!AppConfig.instance.canPersistUserActivity) return;

    if (mediaItem.value?.id != null) {
      await _playlistHiveController.removeLiked(mediaItem.value!.id);
      _currentItemLiked = false;
      _broadcastState(player.playbackEvent);
    }
  }

  int currentDuration = 0;
  @override
  Future<void> skipToPrevious() async {
    AppConfig.logger.d('skipToPrevious');
    if (isAdMediaItem(currentMediaItem)) return;
    final access = await _authorizePlayback(PlaybackRequestOrigin.skipPrevious);
    if (!access.allowed) return;
    if (currentMediaItem == null) return;

    if (playerHiveController.resetOnSkip) {
      if ((player.position.inSeconds) <= 2) {
        AppConfig.logger.d('skipToPrevious');

        final index = queue.value.indexWhere(
          (item) => item.id == currentMediaItem!.id,
        );
        if (queue.value.isNotEmpty && (index - 1 >= 0)) {
          MediaItem previousMedia = queue.value.elementAt(index - 1);
          currentMediaItem = previousMedia;
          setItemInMediaPlayers();
        }
        await player.seekToPrevious();
      } else {
        AppConfig.logger.d('Reset currentitem');
        await player.seek(Duration.zero);
      }
    } else {
      await player.seekToPrevious();
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (isAdMediaItem(currentMediaItem) && !canSkipCurrentAd) return;
    final access = await _authorizePlayback(
      PlaybackRequestOrigin.skipToQueueItem,
    );
    if (!access.allowed) return;
    await _skipToQueueItemAfterAuthorization(
      index,
      origin: PlaybackRequestOrigin.skipToQueueItem,
    );
  }

  Future<void> _skipToQueueItemAfterAuthorization(
    int index, {
    required PlaybackRequestOrigin origin,
  }) async {
    final playEpoch = ++_playEpoch;
    final playlistLength = player.audioSource?.sequence.length ?? 0;
    if (index < 0 || index >= playlistLength) return;
    await player.seek(
      Duration.zero,
      index: player.shuffleModeEnabled ? player.shuffleIndices[index] : index,
    );
    final access = await _authorizePlayback(origin, showFeedback: false);
    if (!access.allowed) return;
    if (Sint.isRegistered<MediaPlayerService>()) {
      Sint.find<MediaPlayerService>().pauseAllVideos();
    }
    await _startAudioPlayback(playEpoch);
  }

  /// Loads [mediaItem] and starts playback, appending it to the queue when
  /// it is not already there. Required by Jam Session listener sync — the
  /// base implementation in audio_service is a no-op.
  @override
  Future<void> playMediaItem(MediaItem mediaItem) async {
    AppConfig.logger.d('playMediaItem: ${mediaItem.title}');
    final access = await _authorizePlayback(
      PlaybackRequestOrigin.playMediaItem,
    );
    if (!access.allowed) return;

    var index = queue.value.indexWhere((item) => item.id == mediaItem.id);
    if (index < 0) {
      await addQueueItem(mediaItem);
      // queue.value syncs asynchronously from the player sequence; when it
      // has not caught up yet, fall back to the last appended source.
      index = queue.value.indexWhere((item) => item.id == mediaItem.id);
      if (index < 0) {
        index = (player.audioSource?.sequence.length ?? 1) - 1;
      }
    }
    // Already authorized above; avoid a second quota read while preserving the
    // same central gate for direct skipToQueueItem callers.
    await _skipToQueueItemAfterAuthorization(
      index,
      origin: PlaybackRequestOrigin.playMediaItem,
    );
  }

  @override
  Future<void> play() async {
    AppConfig.logger.d('NeomAudioHandler Dispose and Play');
    final playEpoch = ++_playEpoch;

    try {
      final initialAccess = await _authorizePlayback(
        PlaybackRequestOrigin.play,
      );
      if (!initialAccess.allowed || playEpoch != _playEpoch) return;

      if (currentMediaItem != null) {
        isLoadingAudio.value = true;
        if (player.audioSource == null ||
            currentMediaItem!.id != mediaItem.value?.id) {
          AudioSource? audioSource = await _itemToSourceWithRetry(
            currentMediaItem!,
          );
          if (playEpoch != _playEpoch) {
            isLoadingAudio.value = false;
            return;
          }
          if (audioSource != null) {
            await player.setAudioSource(audioSource);
          } else {
            AppConfig.logger.w(
              'Unable to play: no audio source for ${currentMediaItem!.title}',
            );
            isLoadingAudio.value = false;
            // Feed the failure into recovery (retry → skip → pause) instead
            // of leaving the user in silence.
            await _handlePlaybackError(
              Exception('No audio source for ${currentMediaItem!.id}'),
            );
            return;
          }
        }

        setItemInMediaPlayers();
        isLoadingAudio.value = false;
        if (playEpoch != _playEpoch) return;
        if (Sint.isRegistered<MediaPlayerService>()) {
          Sint.find<MediaPlayerService>().pauseAllVideos();
        }
        // Loading/resolving a source can outlive a logout or subscription
        // transition, so check once more immediately before starting audio.
        final access = await _authorizePlayback(
          PlaybackRequestOrigin.play,
          showFeedback: false,
        );
        if (!access.allowed || playEpoch != _playEpoch) return;
        await _startAudioPlayback(playEpoch);
      }
    } catch (e, st) {
      isLoadingAudio.value = false;
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'play',
      );
    }
  }

  @override
  Future<void> pause() async {
    AppConfig.logger.d('Pause');
    _playEpoch++;
    isLoadingAudio.value = false;
    await player.pause();
    _listenClock.setAudible(false);
    if (_ephemeralGrant != null || _isEphemeral(currentMediaItem)) return;
    // A short listen keeps accumulating across pauses; once it is long
    // enough to count, the window is saved and a new one begins on resume.
    // Fire-and-forget: the Firestore write must not delay the pause.
    if (_listenClock.elapsedSeconds >= AudioPlayerConstants.minCaseteSeconds) {
      _saveListenWindow(_listenClock.takeWindow());
    }

    addLastQueue(queue.value);
    await playerHiveController.setLastIndexAndPos(
      player.currentIndex,
      player.position.inSeconds,
    );
  }

  @override
  Future<void> seek(Duration position) async {
    if (isAdMediaItem(currentMediaItem)) return;
    await player.seek(position);
  }

  @override
  Future<void> stop() async {
    AppConfig.logger.d('Stopping player');
    _playEpoch++;
    isLoadingAudio.value = false;
    final grant = _ephemeralGrant;
    if (grant != null ||
        (_isEphemeral(currentMediaItem) && !isAdMediaItem(currentMediaItem))) {
      return _ephemeralStopping ??= _clearEphemeralAudio(grant).whenComplete(
        () {
          _ephemeralStopping = null;
        },
      );
    }
    _listenClock.setAudible(false);
    _saveListenWindow(_listenClock.takeWindow());
    await player.stop();
    if (playbackState.value.processingState != AudioProcessingState.idle) {
      await playbackState
          .firstWhere(
            (state) => state.processingState == AudioProcessingState.idle,
          )
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () => playbackState.value,
          );
    }

    AppConfig.logger.t(
      'Caching last index ${player.currentIndex} and position ${player.position.inSeconds}',
    );

    await addLastQueue(queue.value);
    if (AppConfig.instance.canPersistUserActivity) {
      AppHiveController().setLastIndexPos(
        lastIndex: player.currentIndex,
        lastPos: player.position.inSeconds,
      );
    }
  }

  Future<void> _clearEphemeralAudio(EphemeralAudioGrant? grant) async {
    grant?.revoke();
    _ephemeralExpiry?.cancel();
    _ephemeralExpiry = null;
    _listenClock.clear();
    _clockItem = null;
    _windowPersistable = false;
    await player.stop();
    await player.setAudioSources([]);
    currentMediaItem = null;
    mediaItem.add(null);
    queue.add(const <MediaItem>[]);
    _recentSubject.add(const <MediaItem>[]);
    _ephemeralGrant = null;
  }

  @override
  Future customAction(String name, [Map<String, dynamic>? extras]) async {
    AppConfig.logger.d('CustomAction $name called');

    switch (name) {
      case 'skipToMediaItem':
        await skipToMediaItem(
          extras!['id'].toString(),
          index: extras['index'] != null
              ? int.parse(extras['index'].toString())
              : 0,
        );
      case 'fastForward':
        if (isAdMediaItem(currentMediaItem)) break;
        try {
          const stepInterval = Duration(seconds: 10);
          Duration newPosition = player.position + stepInterval;
          if (newPosition < Duration.zero) newPosition = Duration.zero;
          if (newPosition > player.duration!) newPosition = player.duration!;
          await player.seek(newPosition);
        } catch (e, st) {
          NeomErrorLogger.recordErrorLight(
            e,
            st,
            module: 'neom_audio_player',
            operation: 'fastForward',
          );
        }
      case 'rewind':
        if (isAdMediaItem(currentMediaItem)) break;
        try {
          const stepInterval = Duration(
            seconds: AudioPlayerConstants.rewindSeconds,
          );
          Duration newPosition = player.position - stepInterval;
          if (newPosition < Duration.zero) newPosition = Duration.zero;
          if (newPosition > player.duration!) newPosition = player.duration!;
          await player.seek(newPosition);
        } catch (e, st) {
          NeomErrorLogger.recordErrorLight(
            e,
            st,
            module: 'neom_audio_player',
            operation: 'rewind',
          );
        }
      case 'refreshLink':
        if (extras?['newData'] != null) {
          await refreshLink(extras!['newData'] as Map);
        }
      case 'sleepTimer':
        _sleepTimer?.cancel();
        if (extras?['time'] != null &&
            extras!['time'].runtimeType == int &&
            extras['time'] > 0 as bool) {
          final minutes = extras['time'] as int;
          sleepTimerEndTime.value = DateTime.now().add(
            Duration(minutes: minutes),
          );
          _sleepTimer = Timer(Duration(minutes: minutes), () async {
            sleepTimerEndTime.value = null;
            await stop();
          });
        } else {
          sleepTimerEndTime.value = null;
        }
      case 'sleepCounter':
        if (extras?['count'] != null &&
            extras!['count'].runtimeType == int &&
            extras['count'] > 0 as bool) {
          count = extras['count'] as int;
        }
      default:
        break;
    }

    return super.customAction(name, extras);
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    final enabled = shuffleMode == AudioServiceShuffleMode.all;
    if (enabled) {
      await player.shuffle();
    }
    playbackState.add(playbackState.value.copyWith(shuffleMode: shuffleMode));
    await player.setShuffleModeEnabled(enabled);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    playbackState.add(playbackState.value.copyWith(repeatMode: repeatMode));
    await player.setLoopMode(LoopMode.values[repeatMode.index]);
  }

  @override
  Future<void> setSpeed(double speed) async {
    this.speed.add(speed);
    await player.setSpeed(speed);
  }

  @override
  Future<void> setVolume(double volume) async {
    this.volume.add(volume);
    await player.setVolume(volume);
  }

  @override
  Future<void> click([MediaButton button = MediaButton.media]) async {
    switch (button) {
      case MediaButton.media:
        _handleMediaActionPressed();
      case MediaButton.next:
        await skipToNext();
      case MediaButton.previous:
        await skipToPrevious();
    }
  }

  late rx.BehaviorSubject<int> _tappedMediaActionNumber;
  Timer? _mediaActionTimer;

  void _handleMediaActionPressed() async {
    if (_mediaActionTimer == null) {
      _tappedMediaActionNumber = rx.BehaviorSubject.seeded(1);
      _mediaActionTimer = Timer(const Duration(milliseconds: 800), () {
        final tappedNumber = _tappedMediaActionNumber.value;
        switch (tappedNumber) {
          case 1:
            if (playbackState.value.playing) {
              pause();
            } else {
              play();
            }
          case 2:
            skipToNext();
          case 3:
            skipToPrevious();
          default:
            break;
        }
        _tappedMediaActionNumber.close();
        _mediaActionTimer?.cancel();
        _mediaActionTimer = null;
      });
    } else {
      final current = _tappedMediaActionNumber.value;
      _tappedMediaActionNumber.add(current + 1);
    }
  }

  Future<void> setItemInMediaPlayers() async {
    if (_isEphemeral(currentMediaItem)) return;
    if (currentMediaItem != null && currentMediaItem?.title != 'null') {
      await AudioPlayerStats.addRecentlyPlayed(currentMediaItem!);
    }
  }

  /// Moves the listen clock to [item], saving the window of the item it
  /// leaves.
  void _moveListenClockTo(MediaItem item) {
    final leaving = _clockItem;
    final leavingPersistable = _windowPersistable;
    final closed = _listenClock.switchTo(item.id);
    _clockItem = item;
    // Same item as before (a metadata refresh): its window stays open.
    if (closed == null && leaving != null && leaving.id == item.id) return;

    if (leaving != null && isAdMediaItem(leaving) && leaving.id != item.id) {
      if (!_skippedAdItemIds.remove(leaving.id)) {
        final spec = AudioAdBreakSpec.fromMediaItemExtras(leaving.extras);
        if (spec != null && _firedAdMilestones.add('${leaving.id}:complete')) {
          NeomAdRegistry.onAudioAdTrackingEventFn?.call(spec, 'complete');
        }
      }
      unawaited(_removeFinishedAdItem(leaving.id));
    }

    if (!_isEphemeral(item) && (leaving == null || leaving.id != item.id)) {
      _nonAdTracksPlayedSinceAd++;
      unawaited(_maybeScheduleAudioAdBreak(item));
    }

    _windowPersistable = AppConfig.instance.canPersistUserActivity;
    if (closed != null && leavingPersistable && leaving?.id == closed.itemId) {
      unawaited(_persistCaseteWindow(closed, leaving!));
    }
  }

  Future<void> _removeFinishedAdItem(String adItemId) async {
    try {
      final index = queue.value.indexWhere((e) => e.id == adItemId);
      if (index >= 0) {
        await removeQueueItemAt(index);
      }
    } catch (_) {}
  }

  Future<void> _maybeScheduleAudioAdBreak(MediaItem currentTrack) async {
    if (_resolvingAudioAd ||
        _ephemeralGrant != null ||
        !NeomAdRegistry.shouldShowExternalAds ||
        NeomAdRegistry.resolveAudioAdBreakFn == null) {
      return;
    }

    final policy = AdMarketPolicy.current;
    if (!policy.allowAudioMidRoll ||
        policy.isActiveRouteBlocked(() => Sint.currentRoute)) {
      return;
    }
    final tracksPerAd = policy.audioTracksPerAdBreak;
    if (_nonAdTracksPlayedSinceAd < tracksPerAd) return;

    final cooldownSec = policy.audioMinCooldownSeconds;
    final now = DateTime.now();
    if (_lastAudioAdInsertedAt != null &&
        now.difference(_lastAudioAdInsertedAt!).inSeconds < cooldownSec) {
      return;
    }

    _resolvingAudioAd = true;
    try {
      final spec = await NeomAdRegistry.resolveAudioAdBreakFn!(
        placement: AdPlacement.playerAudioMidRoll,
        contextKeywords: <String>[
          if (currentTrack.title.trim().isNotEmpty) currentTrack.title.trim(),
          if ((currentTrack.artist ?? '').trim().isNotEmpty)
            currentTrack.artist!.trim(),
          if ((currentTrack.album ?? '').trim().isNotEmpty)
            currentTrack.album!.trim(),
        ],
      );
      if (spec == null || !spec.hasPlayableAudio || _ephemeralGrant != null) {
        return;
      }

      final currentIndex =
          queue.value.indexWhere((e) => e.id == currentTrack.id);
      if (currentIndex < 0) return;
      if (currentIndex + 1 < queue.value.length &&
          isAdMediaItem(queue.value[currentIndex + 1])) {
        return;
      }

      final adItem = MediaItem(
        id: 'neom_ad_${spec.id}_${DateTime.now().millisecondsSinceEpoch}',
        title: spec.title,
        artist: spec.advertiser,
        album: 'Anuncio patrocinado',
        duration: Duration(seconds: spec.durationSeconds),
        artUri: spec.companionImgUrl.isNotEmpty
            ? Uri.tryParse(spec.companionImgUrl)
            : currentTrack.artUri,
        extras: spec.toMediaItemExtras(),
      );

      await insertQueueItem(currentIndex + 1, adItem);
      _nonAdTracksPlayedSinceAd = 0;
      _lastAudioAdInsertedAt = DateTime.now();
    } catch (e, st) {
      NeomErrorLogger.recordErrorLight(
        e,
        st,
        module: 'neom_audio_player',
        operation: '_maybeScheduleAudioAdBreak',
      );
    } finally {
      _resolvingAudioAd = false;
    }
  }

  /// Fire-and-forget save of the current item's window. [window] has already
  /// been taken, which opened a new one for the same item.
  void _saveListenWindow(CaseteListenWindow? window) {
    final item = _clockItem;
    final persistable = _windowPersistable;
    _windowPersistable = AppConfig.instance.canPersistUserActivity;
    if (!persistable || window == null || item == null) return;
    if (item.id != window.itemId) return;
    unawaited(_persistCaseteWindow(window, item));
  }

  /// Saves one listening window of [item] as a casete session.
  ///
  /// The window is already closed by the caller, so nothing here depends on
  /// which item is current: the session belongs to the item that was heard,
  /// even when the save runs after the player has moved on.
  Future<void> _persistCaseteWindow(
    CaseteListenWindow window,
    MediaItem item,
  ) async {
    if (_isEphemeral(item) || isPublicDomainMediaItem(item)) return;
    AppConfig.logger.t("CASETE ALG: Tracking casete session.");

    // Signed out while the window was open: the account that heard it is
    // gone, and the one now present (if any) did not.
    if (!AppConfig.instance.canPersistUserActivity) {
      AppConfig.logger.d(
        "CASETE ALG: Guest or unloaded user; session not persisted.",
      );
      return;
    }

    final itemId = window.itemId;
    if (itemId.isEmpty) return;

    if (!isCaseteElegible) {
      AppConfig.logger.w("CASETE ALG: Not eligible. Session not saved.");
      return;
    }

    final int trackDurationSec = item.duration?.inSeconds ?? 0;
    final validation = CasetePlaybackValidator.evaluate(
      rawSeconds: window.seconds,
      totalTrackDurationSeconds: trackDurationSec,
    );
    if (!validation.isValid) {
      AppConfig.logger.d(
        "CASETE ALG: ${window.seconds}s rejected (${validation.rejectionReason}). Not saved.",
      );
      return;
    }
    final int secondsListened = validation.verifiedSeconds;

    // Every account's listening is recorded — creators see their whole
    // audience — but only a paying member who owns no release funds
    // royalties. An author's listening, of their own work or anyone's,
    // is statistics: counted in the pool it would lower the value per
    // second, their own earnings included.
    final user = userServiceImpl.user;
    final profileIds = [
      userServiceImpl.profile.id,
      ...user.profiles.map((p) => p.id),
    ];
    final isAuthor =
        CaseteSessionFields.listenerOwnsItem(
          extras: item.extras,
          itemId: itemId,
          listenerEmail: user.email,
          listenerProfileIds: profileIds,
          legacyReleaseItemIds: user.releaseItemIds,
        ) ||
        await ReleaseOwnershipResolver().ownsAnyReleaseItem(
          email: user.email,
          profileIds: profileIds,
          legacyReleaseItemIds: user.releaseItemIds,
        );
    final audience = ConsumptionAudiencePolicy.classify(
      isAuthor: isAuthor,
      level: userServiceImpl.subscriptionLevel,
    );

    final int createdTime = DateTime.now().millisecondsSinceEpoch;
    final caseteSession = CaseteSession(
      // One document per window. A shared id let two overlapping saves (a
      // pause followed by a skip) write one item's session over another's.
      id: '${itemId}_$createdTime',
      createdTime: createdTime,
      itemId: itemId,
      itemName: item.title,
      ownerEmail: CaseteSessionFields.ownerEmail(item.extras),
      ownerProfileId:
          item.extras?['ownerProfileId']?.toString() ??
          item.extras?['ownerId']?.toString() ??
          '',
      listenerEmail: user.email,
      casete: secondsListened,
      totalDuration: item.duration?.inSeconds ?? 0,
      subscriptionLevel: userServiceImpl.subscriptionLevel,
      isTest: AppPlatformApi.isEnabled
          ? user.userRole.value > UserRole.subscriber.value
          : (kDebugMode || user.userRole != UserRole.subscriber),
      audience: audience,
    );

    try {
      await Sint.find<CaseteSessionRepository>().insert(caseteSession);
      AppConfig.logger.i(
        "CASETE ALG: ${audience.name} session saved: "
        "$secondsListened seconds for ${item.title}",
      );
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'persistCaseteWindow',
      );
    }
  }

  Timer? _freeTrialTimer;

  void startCaseteBeaconTimer() {
    // No-op. Session is persisted at natural session boundaries (pause/skip/stop/completion).
  }

  Future<void> startFreeTrialTimer() async {
    if (_freeTrialTimer?.isActive ?? false) return;

    _freeTrialTimer = Timer.periodic(
      const Duration(seconds: AudioPlayerConstants.minCaseteSeconds),
      (Timer timer) async {
        if (!player.playing || isAdMediaItem(currentMediaItem)) return;

        final access = await _authorizePlayback(
          PlaybackRequestOrigin.trialTimer,
        );
        if (access.reason == PlaybackAccessReason.activeTrial &&
            player.playing) {
          CaseteTrialUsageManager().increaseDailyTrialUsage(
            AudioPlayerConstants.minCaseteSeconds,
          );
        }
      },
    );
    AppConfig.logger.d(
      'Free trial timer is active: ${_freeTrialTimer?.isActive}',
    );
  }

  final RxBool _isPlaying = false.obs;

  @override
  bool get isPlaying => _isPlaying.value = player.playing;

  @override
  bool get stoppedByVideo => _stoppedByVideo;

  @override
  set stoppedByVideo(bool value) {
    _stoppedByVideo = value;
  }
}
