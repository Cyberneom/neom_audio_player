import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flip_card/flip_card.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_lyric/flutter_lyric.dart';
import 'package:sint/sint.dart';
import 'package:neom_commons/utils/app_utilities.dart';
import 'package:neom_commons/utils/constants/app_page_id_constants.dart';
import 'package:neom_commons/utils/constants/translations/common_translation_constants.dart';
import 'package:neom_commons/utils/share_utilities.dart';
import 'package:neom_commons/utils/text_utilities.dart';
import 'package:neom_core/app_config.dart';
import 'package:neom_core/data/firestore/itemlist_firestore.dart';
import 'package:neom_core/utils/neom_error_logger.dart';
import 'package:neom_core/data/firestore/profile_firestore.dart';
import 'package:neom_core/data/firestore/user_firestore.dart';
import 'package:neom_core/domain/model/app_media_item.dart';
import 'package:neom_core/domain/model/app_profile.dart';
import 'package:neom_core/domain/model/app_release_item.dart';
import 'package:neom_core/domain/model/playable_item.dart';
import 'package:neom_core/domain/model/app_user.dart';
import 'package:neom_core/domain/model/item_list.dart';
import 'package:neom_core/domain/use_cases/audio_player_invoker_service.dart';
import 'package:neom_core/domain/use_cases/user_service.dart';
import 'package:neom_core/utils/constants/app_route_constants.dart';
import 'package:neom_core/utils/enums/app_media_source.dart';
import 'package:neom_core/utils/validator.dart';
import 'package:sliding_up_panel/sliding_up_panel.dart';
import '../../data/implementations/player_hive_controller.dart';
import '../../domain/models/media_lyrics.dart';
import '../../domain/use_cases/audio_player_service.dart';
import '../../neom_audio_handler.dart';
import '../../utils/constants/audio_player_route_constants.dart';
import '../../utils/audio_item_source_availability.dart';
import '../../utils/enums/lyrics_source.dart';
import '../../utils/enums/lyrics_type.dart';
import '../../utils/mappers/media_item_mapper.dart';
import 'lyrics/lyrics.dart';

class AudioPlayerController extends SintController
    implements AudioPlayerService {
  UserService get userServiceImpl => Sint.find<UserService>();
  dynamic audioHandler;
  StreamSubscription? _mediaItemSub;
  StreamSubscription? _isLoadingAudioSub;

  AppUser user = AppUser();
  AppProfile profile = AppProfile();

  Rxn<MediaItem> mediaItem = Rxn<MediaItem>();
  Rx<AppMediaItem> appMediaItem = AppMediaItem().obs;
  Rx<AppReleaseItem> appReleaseItem = AppReleaseItem().obs;
  bool isValidItem = false;

  RxString mediaItemTitle = ''.obs;
  RxString mediaItemArtist = ''.obs;
  RxString mediaItemAlbum = ''.obs;

  RxBool isLoading = true.obs;
  RxBool isLoadingAudio = true.obs;
  RxBool isButtonDisabled = false.obs;
  RxBool isSharePopupShown = false.obs;
  bool reproduceItem = true;

  bool offline = false;
  Itemlist? personalPlaylist;
  Itemlist? releaseItemlist;

  bool getLyricsOnline = false;
  final PanelController panelController = PanelController();

  GlobalKey<FlipCardState> onlineCardKey = GlobalKey<FlipCardState>();
  final Duration time = Duration.zero;
  int mediaItemDuration = 10;

  @override
  void onInit() {
    super.onInit();
    AppConfig.logger.t('onInit MediaPlayer Controller');

    try {
      if (AppConfig.instance.canPersistUserActivity) {
        user = userServiceImpl.user;
        profile = userServiceImpl.profile;
      }

      if (Sint.arguments != null && Sint.arguments.isNotEmpty) {
        final arg = Sint.arguments[0];
        if (arg is PlayableItem) {
          initPlayableItem(arg);
        } else if (arg is String) {
          ///VERIFY IF USEFUL
          ///appMediaItemId = arguments[0];???
        }

        if (Sint.arguments.length > 1) {
          reproduceItem = Sint.arguments[1] as bool;
        }
      }

      getItemPlaylist();
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'AudioPlayerController.onInit',
      );
    }
  }

  /// Unified initializer: accepts any PlayableItem.
  void initPlayableItem(PlayableItem item) {
    if (item is AppReleaseItem) {
      initReleaseItem(item);
    } else if (item is AppMediaItem) {
      initAppMediaItem(item);
    }
  }

  @override
  void initReleaseItem(AppReleaseItem item) {
    AppConfig.logger.i('Initializing release item ${item.name}');
    appReleaseItem.value = item;
    if (appReleaseItem.value.ownerName.contains(' - ')) {
      appReleaseItem.value.name = TextUtilities.getMediaName(
        appReleaseItem.value.ownerName,
      );
      appReleaseItem.value.ownerName = TextUtilities.getArtistName(
        appReleaseItem.value.ownerName,
      );
    }
    updateReleaseItemValues();
  }

  @override
  void initAppMediaItem(AppMediaItem item) {
    AppConfig.logger.i('Initializing release item ${item.name}');
    appMediaItem.value = item;
    updateMediaItemValues();
  }

  @override
  void onReady() {
    super.onReady();
    isLoading.value = false;
    final PlayableItem? requestedItem = appReleaseItem.value.id.isNotEmpty
        ? appReleaseItem.value
        : appMediaItem.value.id.isNotEmpty
        ? appMediaItem.value
        : null;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        Sint.find<AudioPlayerInvokerService>().getOrInitAudioHandler().then((
          handler,
        ) async {
          audioHandler = handler;
          var waitingForRequested = requestedItem != null;
          if (audioHandler != null) {
            if (audioHandler.currentMediaItem != null &&
                (requestedItem == null ||
                    audioHandler.currentMediaItem.id == requestedItem.id)) {
              setMediaItem(item: audioHandler.currentMediaItem);
            }
            _mediaItemSub = audioHandler.mediaItem.listen((item) {
              if (item != null) {
                if (waitingForRequested && item.id != requestedItem?.id) return;
                waitingForRequested = false;
                setMediaItem(item: item);
              } else if (!waitingForRequested) {
                _clearCurrentItem();
              }
            });
            _isLoadingAudioSub = audioHandler.isLoadingAudio.listen((loading) {
              isLoadingAudio.value = loading;
            });
          }
          final alreadyPlaying =
              requestedItem == null ||
              (audioHandler?.currentMediaItem?.id == requestedItem.id &&
                  audioHandler?.currentMediaItem?.extras?['url'] ==
                      audioItemSource(requestedItem));

          if (reproduceItem && !alreadyPlaying) {
            await Sint.find<AudioPlayerInvokerService>().init(
              items: [requestedItem],
              index: 0,
            );
          }
          isLoadingAudio.value = false;
        });

        getLyricsOnline = PlayerHiveController().getLyricsOnline;
      } catch (e, st) {
        NeomErrorLogger.recordError(
          e,
          st,
          module: 'neom_audio_player',
          operation: 'AudioPlayerController.onReady',
        );
      }
    });
  }

  @override
  void onClose() {
    _lyricsRequestId++;
    _mediaItemSub?.cancel();
    _isLoadingAudioSub?.cancel();
    lyricsReaderModel?.dispose();
    lyricsReaderModel = null;
    dragging.dispose();
    tapped.dispose();
    doubleTapped.dispose();
    done.dispose();
    lyricsSource.dispose();
    super.onClose();
    appMediaItem.value = AppMediaItem();
    isLoading.value = true;
    update();
  }

  @override
  void clear() {}

  @override
  Future<void> getItemPlaylist() async {
    if (AppConfig.instance.canPersistUserActivity) {
      if (profile.itemlists?.isEmpty ?? true) {
        profile.itemlists = await ItemlistFirestore().getByOwnerId(profile.id);
      }

      for (Itemlist list in profile.itemlists?.values ?? {}) {
        if (list.appReleaseItems?.firstWhereOrNull(
              (item) => item.id == appMediaItem.value.id,
            ) !=
            null) {
          personalPlaylist = list;
          break;
        }
        if (list.appMediaItems?.firstWhereOrNull(
              (item) => item.id == appMediaItem.value.id,
            ) !=
            null) {
          personalPlaylist = list;
          break;
        }
      }
    }

    for (Itemlist list in AppConfig.instance.releaseItemlists.values) {
      if (list.appReleaseItems?.firstWhereOrNull(
            (item) => item.id == appMediaItem.value.id,
          ) !=
          null) {
        releaseItemlist = list;
        break;
      }
      if (list.appMediaItems?.firstWhereOrNull(
            (item) => item.id == appMediaItem.value.id,
          ) !=
          null) {
        releaseItemlist = list;
        break;
      }
    }
  }

  void _clearCurrentItem() {
    mediaItem.value = null;
    appMediaItem.value = AppMediaItem();
    appReleaseItem.value = AppReleaseItem();
    personalPlaylist = null;
    releaseItemlist = null;
    isValidItem = false;
    isLoadingAudio.value = false;
    update([AppPageIdConstants.mediaPlayer]);
  }

  @override
  void gotoPlaylistPlayer() {
    getItemPlaylist();
    // Navigates to PlaylistPlayerPage which lives in `neom_audio_platform`.
    Sint.toNamed(
      AudioPlayerRouteConstants.playlistPlayer,
      arguments: {'itemlist': releaseItemlist},
    );
  }

  @override
  void setMediaItem({MediaItem? item, AppMediaItem? appItem}) {
    AppConfig.logger.i(
      'Setting new mediaitem ${item?.title} or ${appItem?.name}',
    );
    if (item != null && item.title != 'null') {
      mediaItem.value = item;
      appMediaItem.value = appItem ?? MediaItemMapper.toAppMediaItem(item);
    } else if (appItem != null) {
      mediaItem.value = MediaItemMapper.fromAppMediaItem(item: appItem);
      appMediaItem.value = appItem;
    }

    updateMediaItemValues();
    if (flipped && mediaLyrics.mediaId != appMediaItem.value.id) {
      unawaited(fetchLyrics());
    }
    update();
  }

  @override
  void updateReleaseItemValues() {
    final name = appReleaseItem.value.name.trim();
    final owner = appReleaseItem.value.ownerName.trim();
    final meta = appReleaseItem.value.metaName?.trim() ?? '';

    mediaItemTitle.value = (name.isEmpty || name == 'null')
        ? 'Lanzamiento'
        : name;
    mediaItemArtist.value = (owner.isEmpty || owner == 'null') ? '' : owner;
    mediaItemAlbum.value = (meta.isEmpty || meta == 'null') ? '' : meta;

    if (mediaItemTitle.value.contains(' - ')) {
      mediaItemTitle.value = TextUtilities.getMediaName(
        appReleaseItem.value.name,
      );
      if (appReleaseItem.value.ownerName.isEmpty) {
        mediaItemArtist.value = TextUtilities.getArtistName(
          appReleaseItem.value.name,
        );
      }
    }

    if (mediaItem.value == null) {
      mediaItem.value = MediaItemMapper.fromAppReleaseItem(
        item: appReleaseItem.value,
      );
    }

    isValidItem = mediaItem.value != null;
  }

  @override
  void updateMediaItemValues() {
    final name = appMediaItem.value.name.trim();
    final owner = appMediaItem.value.ownerName.trim();
    final album = appMediaItem.value.album.trim();

    mediaItemTitle.value = (name.isEmpty || name == 'null')
        ? 'Lanzamiento'
        : name;
    mediaItemArtist.value = (owner.isEmpty || owner == 'null') ? '' : owner;
    mediaItemAlbum.value = (album.isEmpty || album == 'null') ? '' : album;

    if (mediaItemTitle.value.contains(' - ')) {
      mediaItemTitle.value = TextUtilities.getMediaName(
        appMediaItem.value.name,
      );
      if (appMediaItem.value.ownerName.isEmpty) {
        mediaItemArtist.value = TextUtilities.getArtistName(
          appMediaItem.value.name,
        );
      }
    }

    if (mediaItem.value == null) {
      mediaItem.value = MediaItemMapper.fromAppMediaItem(
        item: appMediaItem.value,
      );
    }

    isValidItem = mediaItem.value != null;
  }

  @override
  void toggleLyricsCard() {
    onlineCardKey.currentState?.toggleCard();
    setFlipped(!flipped);
    update([AppPageIdConstants.mediaPlayer]);
  }

  @override
  void setFlipped(bool value) {
    flipped = value;
    if (flipped && mediaLyrics.mediaId != appMediaItem.value.id) {
      fetchLyrics();
    }
    update([AppPageIdConstants.mediaPlayer]);
  }

  @override
  Future<void> sharePopUp() async {
    if (!isSharePopupShown.value) {
      isSharePopupShown.value = true;
      final AppMediaItem item = MediaItemMapper.toAppMediaItem(
        mediaItem.value!,
      );
      await ShareUtilities.shareAppWithMediaItem(item).whenComplete(() {
        Timer(const Duration(milliseconds: 600), () {
          isSharePopupShown.value = false;
        });
      });
    }
    update([AppPageIdConstants.mediaPlayer]);
  }

  @override
  void goToTimeline(BuildContext context) {
    Sint.back();
    update();
  }

  final ValueNotifier<bool> dragging = ValueNotifier<bool>(false);
  final ValueNotifier<bool> tapped = ValueNotifier<bool>(false);
  final ValueNotifier<int> doubleTapped = ValueNotifier<int>(0);
  final ValueNotifier<bool> done = ValueNotifier<bool>(false);
  final ValueNotifier<String> lyricsSource = ValueNotifier<String>('');

  MediaLyrics mediaLyrics = MediaLyrics();

  final LyricPreset lyricUI = LyricPresets.aurora;
  LyricController? lyricsReaderModel;
  bool flipped = false;

  LyricController get ensureLyricsController =>
      lyricsReaderModel ??= LyricController();

  static final RegExp _lrcTimestampRe = RegExp(
    r'\[\d{1,3}:\d{2}(?:[.:]\d{1,3})?\]',
  );

  int _lyricsRequestId = 0;

  @override
  Future<void> fetchLyrics() async {
    if (isClosed) return;
    final reqId = ++_lyricsRequestId;
    final current = appMediaItem.value;
    AppConfig.logger.i('Fetching lyrics for ${current.name}');
    done.value = false;
    lyricsSource.value = '';
    final String appMediaItemLyric =
        current.lyrics.isNotEmpty || (current.description?.isNotEmpty ?? false)
        ? (current.lyrics.isNotEmpty
              ? current.lyrics
              : current.description ?? '')
        : '';

    MediaLyrics resolved;
    if (appMediaItemLyric.isNotEmpty || offline) {
      final cleanText = appMediaItemLyric.replaceAll('&nbsp;', '').trim();
      final isSynced = _lrcTimestampRe.hasMatch(cleanText);
      resolved = MediaLyrics(
        mediaId: current.id,
        lyrics: cleanText,
        source: LyricsSource.internal,
        type: isSynced ? LyricsType.lrc : LyricsType.text,
      );
    } else {
      final rawUrl = current.url.trim();
      resolved = await Lyrics.getLyrics(
        id: current.id,
        title: current.name,
        artist: current.ownerName.toString(),
        audioUrl: rawUrl.startsWith('http') ? rawUrl : null,
        language: (current.language?.isNotEmpty ?? false)
            ? current.language
            : null,
      );
    }

    if (isClosed || reqId != _lyricsRequestId) return;

    mediaLyrics = resolved;
    lyricsSource.value = mediaLyrics.source.name;
    final lyricController = ensureLyricsController;
    if (mediaLyrics.lyrics.isEmpty || mediaLyrics.type != LyricsType.lrc) {
      lyricController.clear();
    } else {
      try {
        lyricController.load(mediaLyrics.lyrics);
        if (lyricController.document == null ||
            lyricController.document!.lines.isEmpty) {
          mediaLyrics.type = LyricsType.text;
          lyricController.clear();
        }
      } catch (e, st) {
        NeomErrorLogger.recordError(
          e,
          st,
          module: 'neom_audio_player',
          operation: 'AudioPlayerController.fetchLyrics.loadLrc',
        );
        mediaLyrics.type = LyricsType.text;
        lyricController.clear();
      }
    }
    done.value = true;
  }

  @override
  void goToOwnerProfile() async {
    if (NeomAudioHandler.isPublicDomainMediaItem(mediaItem.value) ||
        appMediaItem.value.mediaSource == AppMediaSource.publicDomain) {
      final creator =
          (mediaItem.value?.artist?.trim().isNotEmpty ?? false)
              ? mediaItem.value!.artist
              : appMediaItem.value.ownerName;
      AppUtilities.showSnackBar(
        message: NeomAudioHandler.publicDomainCreditMessage(creator),
      );
      return;
    }

    AppConfig.logger.i('goToOwnerProfile for ${appMediaItem.value.ownerId}');

    String ownerId = appMediaItem.value.ownerId ?? '';

    try {
      if (profile.id == ownerId || user.email == ownerId) {
        Sint.toNamed(AppRouteConstants.profile);
      } else {
        bool isEmail = Validator.isEmail(ownerId);

        if (isEmail) {
          AppUser? bookUser = await UserFirestore().getByEmail(ownerId);
          List<AppProfile> bookUserProfiles = await ProfileFirestore()
              .retrieveByUserId(bookUser?.id ?? '');
          ownerId = bookUserProfiles.isNotEmpty
              ? bookUserProfiles.first.id
              : '';
        }

        if (ownerId.isNotEmpty && ownerId.length > 5) {
          Sint.toNamed(AppRouteConstants.matePath(ownerId), arguments: ownerId);
        } else {
          AppUtilities.showSnackBar(
            message: CommonTranslationConstants.noItemOwnerFound.tr,
          );
        }
      }
    } catch (e, st) {
      NeomErrorLogger.recordError(
        e,
        st,
        module: 'neom_audio_player',
        operation: 'goToOwnerProfile',
      );
    }
  }

  @override
  bool isOffline() {
    return !(mediaItem.value?.extras!['url'].toString() ?? '').startsWith(
      'http',
    );
  }

  @override
  void setIsLoadingAudio(bool loading) {
    isLoadingAudio.value = loading;
  }
}
