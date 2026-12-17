import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../utils/app_logger.dart';
import '../../models.dart';
import '../player_base.dart';
import '../video_rect_support.dart';
import 'tizen_captions.dart';

/// Public Tizen.Multimedia.Player in the C# TV host. No mpv library is loaded.
class PlayerTizen extends PlayerBase with VideoRectSupport {
  PlayerTizen({this.audioOnly = false});
  final bool audioOnly;
  static const _methods = MethodChannel('com.plezy/tizen_player');
  static const _events = EventChannel('com.plezy/tizen_player/events');
  // The embedder's own channel, the one flutter-tizen's tizen_window_manager wraps.
  static const _window = MethodChannel('tizen/internal/window');

  // After a standby the platform never reported, the lifecycle still says resumed
  // while the TV may have woken behind its own launcher. A remote key reaching
  // Flutter needs this window to hold focus, so it is the proof the app is in front.
  static bool _raiseHeld = false;
  static bool _raiseOwed = false;

  // The host's video window holds the remote, as last reported: its first map on the TV takes
  // it from Flutter's window, focus skip or not, and the keys then reach neither.
  static bool _videoFocused = false;

  /// Defer raising the controls over the video until a key or a resume shows
  /// the app is in front again.
  static void holdRaiseUntilInput() {
    if (_raiseHeld) return;
    appLogger.d('Tizen: holding the controls raise until a key or a resume');
    _raiseHeld = true;
    HardwareKeyboard.instance.addHandler(_releaseRaiseOnKey);
  }

  static bool _releaseRaiseOnKey(KeyEvent event) {
    releaseRaiseHold();
    return false;
  }

  /// The app is known to be in front: raise now if a mapped video window is owed one, or holds
  /// the remote. A resume can hand the remote back to the video window rather than to Flutter's.
  static void releaseRaiseHold() {
    if (_raiseHeld) {
      appLogger.d('Tizen: released the controls raise${_raiseOwed ? ', raising' : ''}');
      _raiseHeld = false;
      HardwareKeyboard.instance.removeHandler(_releaseRaiseOnKey);
    }
    if (_raiseOwed || _videoFocused) {
      _raiseOwed = false;
      _raiseControls();
    }
  }

  /// Raise Flutter's window and give it the remote, unless that could take the screen from the
  /// TV launcher: never from the background, where Home would show nothing, and after a standby
  /// the platform never reported only once a key or a resume shows the app is in front.
  static void _raiseWhenInFront() {
    final lifecycle = SchedulerBinding.instance.lifecycleState;
    if (lifecycle == AppLifecycleState.hidden || lifecycle == AppLifecycleState.paused) return;
    if (_raiseHeld) {
      _raiseOwed = true;
      return;
    }
    _raiseControls();
  }

  // Activate, not raise: a raise restacks and leaves the remote with whichever window has it.
  static void _raiseControls() {
    appLogger.d('Tizen: activating the controls over the video');
    unawaited(
      _window
          .invokeMethod<void>('activateWindow')
          .catchError((Object e) => appLogger.w('Tizen: could not raise the controls over the video', error: e)),
    );
  }

  @override
  MethodChannel get methodChannel => _methods;
  @override
  EventChannel get eventChannel => _events;
  @override
  String get logPrefix => 'Tizen';
  @override
  String get playerType => 'tizen';
  @override
  bool get nativeDisposeIsStaleGuarded => true;
  @override
  bool get supportsSecondarySubtitles => false;
  @override
  bool get providesNativeStats => true;

  int _session = 0;
  int _subtitleGeneration = 0;
  bool _opened = false;
  double _volume = 100, _rate = 1;
  String _bufferTier = 'auto';
  int _displayMode = 0;
  int? _width, _height;
  Duration? _pendingSeek;
  Future<void>? _seekWork;

  // The TV's player says how full its buffer is, not that it waits, and plays on
  // under 100 %: flutter-tizen's own video plugins start a wait only at 5 %, and
  // another Samsung TV app (pley-media-server/pley) measured it. What tells a
  // wait is the position: a stall is one standing still while it plays.
  // ponytail: 1.5 s as pley's PlaybackWatch has it, counted in the host's 250 ms
  // reads; resize from a device trace.
  static const _stallReads = 6;
  int? _lastPositionMs;
  int _stillReads = 0;
  // ponytail: whether a channel's position runs on this TV is unverified, and one
  // that never moved would hold the spinner up for good; watch channels too once
  // a device trace shows it does.
  bool _live = false;
  final caption = ValueNotifier<String>('');
  Timer? _captionTimer;
  int _activatedSession = 0;
  HttpClient? _captionClient;
  List<TizenCue> _cues = const [];
  final List<Map<String, Object?>> _nativeTracks = [];
  final List<SubtitleTrack> _external = [];

  Future<T?> _call<T>(String method, [Map<String, Object?> args = const {}, int? session]) async {
    final watch = Stopwatch()..start();
    try {
      return await invoke<T>(method, {'instanceId': nativeInstanceId, 'session': session ?? _session, ...args});
    } finally {
      _logIfSlow(method, watch);
    }
  }

  // The host answers on the TV's main thread, which the UI isolate shares: a
  // slow answer may have held the whole app, remote included, as long.
  static void _logIfSlow(String method, Stopwatch watch) {
    if (watch.elapsedMilliseconds >= 1000) appLogger.i('Tizen: $method answered after ${watch.elapsedMilliseconds} ms');
  }

  @override
  void handlePlayerEvent(String name, Map? data) {
    // A key the host saw went to another window of the app, past Flutter's: the remote is lost
    // to the controls. A key reaching the app at all shows it is in front, held raise or not.
    if (!disposed && name == 'tizen' && data?['event'] == 'strayKey') {
      final key = data?['key'] as String? ?? '';
      // Never a key that types something: a PIN is entered with them.
      appLogger.i('Tizen: a remote key${key.length > 1 ? ' ($key)' : ''} missed the controls, giving them the remote');
      if (_raiseHeld) {
        _raiseHeld = false;
        HardwareKeyboard.instance.removeHandler(_releaseRaiseOnKey);
      }
      _raiseOwed = false;
      _raiseControls();
      return;
    }
    // One video window serves every open, so its focus is never a stale session's.
    if (!disposed && name == 'tizen' && data?['event'] == 'focused') {
      _videoFocused = data?['value'] == true;
      final lifecycle = SchedulerBinding.instance.lifecycleState;
      if (_videoFocused) {
        appLogger.i('Tizen: the video window took the remote ($lifecycle${_raiseHeld ? ', raise held' : ''})');
        _raiseWhenInFront();
      } else {
        appLogger.d('Tizen: the video window let the remote go');
      }
      return;
    }
    if (disposed || name != 'tizen' || data?['instanceId'] != nativeInstanceId || data?['session'] != _session) return;
    switch (data?['event']) {
      case 'shown':
        // The host mapped its video window, which stacks above Flutter's and hides the controls.
        final lifecycle = SchedulerBinding.instance.lifecycleState;
        appLogger.d('Tizen: video window shown ($lifecycle${_raiseHeld ? ', raise held' : ''})');
        _raiseWhenInFront();
      case 'ready':
        _width = data?['width'] as int?;
        _height = data?['height'] as int?;
        _nativeTracks
          ..clear()
          ..addAll((data?['tracks'] as List? ?? []).whereType<Map>().map((t) => Map<String, Object?>.from(t)));
        _publishTracks();
        handlePropertyChange('duration', (data?['durationMs'] as num? ?? 0) / 1000);
        handlePropertyChange('paused-for-cache', false);
        setSeekable(true);
        super.handlePlayerEvent('file-loaded', null);
        // Prepared is loaded, as mpv's restart after a paused load: without it
        // a paused open (TV suspend restore) never leaves the loading screen.
        super.handlePlayerEvent('playback-restart', null);
      case 'position':
        // The remote has been lost while a video started, map or no map: give it to the
        // controls again once the open is playing.
        if (_activatedSession != _session) {
          _activatedSession = _session;
          _raiseWhenInFront();
        }
        final ms = data?['positionMs'] as int? ?? 0;
        _stillReads = ms == _lastPositionMs ? _stillReads + 1 : 0;
        _lastPositionMs = ms;
        final stalled = !_live && state.playing && _stillReads >= _stallReads;
        if (stalled != state.buffering) {
          if (stalled) appLogger.i('Tizen: standing still at $ms ms, taken as a stall');
          handlePropertyChange('paused-for-cache', stalled);
        }
        handlePropertyChange('time-pos', ms / 1000);
        if (_cues.isNotEmpty) {
          // ponytail: bounded 2 MiB text file; a cue interval index if measured scans become costly.
          caption.value = _cues.where((c) => c.start <= ms && ms < c.end).map((c) => c.text).join('\n');
        }
      case 'playing':
        final playing = data?['value'] == true;
        // A pause is not a stall, and a resume has its time to move. A play that
        // changes nothing leaves a stall standing.
        if (playing != state.playing) _stillReads = 0;
        if (!playing && state.buffering) handlePropertyChange('paused-for-cache', false);
        handlePropertyChange('pause', !playing);
        if (playing) super.handlePlayerEvent('playback-restart', null);
      case 'blocked':
        appLogger.i('Tizen: the TV player held the main thread ${data?['ms']} ms (${data?['call']})');
      case 'bufferingRefused':
        appLogger.w('Tizen: the TV refused the Playback Buffer tier and keeps its own buffering');
      case 'audio':
        updateSelectedAudioTrack(data?['id']);
      case 'subtitle':
        if (state.track.subtitle?.id.startsWith('sub:') != true) return;
        _captionTimer?.cancel();
        caption.value = (data?['text'] as String? ?? '').replaceAll(RegExp(r'<[^>]*>'), '');
        final generation = _subtitleGeneration;
        _captionTimer = Timer(Duration(milliseconds: (data?['durationMs'] as int? ?? 3000).clamp(0, 60000)), () {
          if (!disposed && generation == _subtitleGeneration) caption.value = '';
        });
      case 'completed':
        if (state.buffering) handlePropertyChange('paused-for-cache', false);
        handlePropertyChange('pause', true);
        super.handlePlayerEvent('end-file', {'reason': 'eof'});
        _clearCaption();
      case 'error':
        handlePropertyChange('paused-for-cache', false);
        handlePropertyChange('pause', true);
        // Only enum-like error codes from the bridge, never native exception text.
        final code = data?['code'];
        final safeCode = code is String && RegExp(r'^[A-Za-z0-9_]{1,80}$').hasMatch(code) ? code : 'playback';
        super.handlePlayerEvent('end-file', {
          'reason': 'error',
          'message': 'Tizen player: $safeCode',
          if (safeCode == 'ConnectionFailed') 'cause': PlayerError.connectionFailed,
        });
    }
  }

  void _publishTracks() {
    handlePropertyChange('track-list', [
      ..._nativeTracks,
      for (final track in _external)
        {
          'id': track.id,
          'type': 'sub',
          'external': true,
          'external-filename': track.uri,
          'title': track.title,
          'lang': track.language,
        },
    ]);
  }

  /// Plex sends its client identity (`X-Plex-Client-Identifier`, `-Product`,
  /// `-Version`, ...) as headers on every request, which the native player
  /// cannot send. PMS reads any `X-Plex-*` value from the query string too, so
  /// on a Plex URL (one that already carries `X-Plex-Token`) the identity
  /// headers move into that same URL's query. `Accept*` headers describe API
  /// answers, not media bytes, and are dropped there. Nothing moves to another
  /// origin, no token is added to a URL, and a value the URL already names is
  /// left as it is. Any other URL is returned unchanged.
  static Media withPlexHeadersInQuery(Media media) {
    final headers = media.headers;
    if (headers == null || headers.isEmpty) return media;
    final uri = Uri.tryParse(media.uri);
    if (uri == null || !uri.queryParameters.containsKey('X-Plex-Token')) return media;
    final query = Map<String, String>.from(uri.queryParameters);
    final rest = <String, String>{};
    for (final entry in headers.entries) {
      final name = entry.key.toLowerCase();
      if (name.startsWith('x-plex-') && name != 'x-plex-token') {
        query.putIfAbsent(entry.key, () => entry.value);
      } else if (!['accept', 'accept-charset', 'accept-language'].contains(name)) {
        rest[entry.key] = entry.value;
      }
    }
    return Media(
      uri.replace(queryParameters: query).toString(),
      headers: rest,
      start: media.start,
    );
  }

  /// Native APIs support only Cookie/User-Agent. Use Jellyfin's existing query
  /// token URLs, and only elide a *redundant matching* token header. Cookies and
  /// all other headers fail closed rather than creating a partially-authenticated
  /// session. No token is moved to a different URI/origin.
  static String? userAgentFor(Media media) {
    final uri = Uri.parse(media.uri);
    if (!['http', 'https', 'file'].contains(uri.scheme) || uri.userInfo.isNotEmpty) {
      throw const FormatException('Unsupported Tizen media URL');
    }
    String? agent;
    for (final entry in (media.headers ?? const <String, String>{}).entries) {
      final name = entry.key.toLowerCase();
      if (name == 'user-agent') {
        agent = entry.value;
        continue;
      }
      final token =
          uri.queryParameters['api_key'] ?? uri.queryParameters['X-Emby-Token'] ?? uri.queryParameters['X-Plex-Token'];
      if (['x-emby-token', 'x-plex-token'].contains(name) && token != null && token == entry.value) continue;
      throw UnsupportedError('Tizen playback requires URL-based authentication; unsupported header: $name');
    }
    return agent;
  }

  @override
  Future<void> open(
    Media media, {
    bool play = true,
    bool isLive = false,
    List<SubtitleTrack>? externalSubtitles,
    Duration? timelineDuration,
    Duration timelineOffset = Duration.zero,
  }) async {
    if (disposed) throw StateError('Player disposed');
    final source = withPlexHeadersInQuery(media);
    final agent = userAgentFor(source);
    final startPosition = source.start ?? timelineOffset;
    final session = ++_session;
    _pendingSeek = null;
    _live = isLive;
    _lastPositionMs = null;
    _stillReads = 0;
    _clearCaption();
    _external
      ..clear()
      ..addAll(externalSubtitles ?? []);
    _nativeTracks.clear();
    clearTracks();
    setExternalSubtitleMetadata(externalSubtitles);
    configureTimeline(duration: timelineDuration, offset: timelineOffset);
    takeSourceOwnership();
    resetPlaybackProgress(startPosition);
    handlePropertyChange('pause', true);
    handlePropertyChange('paused-for-cache', true);
    super.handlePlayerEvent('start-file', null);
    _opened = true;
    try {
      await _call<void>('open', {
        'url': source.uri,
        'userAgent': agent,
        'startMs': sourcePositionFor(startPosition).inMilliseconds,
        'play': play,
        'audioOnly': audioOnly,
        'volume': _volume,
        'rate': _rate,
        'displayMode': _displayMode,
        // A channel has no media ahead to wait for.
        'bufferTier': isLive ? 'auto' : _bufferTier,
      }, session).timeout(const Duration(seconds: 45));
    } catch (_) {
      if (!disposed && session == _session) {
        handlePropertyChange('paused-for-cache', false);
        super.handlePlayerEvent('end-file', {'reason': 'error', 'message': 'Tizen could not open this stream'});
        await stop();
      }
      throw const PlayerInitializationException();
    }
  }

  @override
  Future<void> play() => _call<void>('play');
  @override
  Future<void> pause() => _call<void>('pause');
  @override
  Future<void> stop() async {
    final oldSession = _session++;
    _pendingSeek = null;
    _clearCaption();
    handlePropertyChange('pause', true);
    handlePropertyChange('paused-for-cache', false);
    setSeekable(false);
    if (_opened) {
      _opened = false;
      await _call<void>('stop', const {}, oldSession);
    }
  }

  @override
  Future<void> seek(Duration position) => runSeek(position, () {
    _clearCaption(clearCues: false);
    _pendingSeek = position;
    return _seekWork ??= _drainSeeks().whenComplete(() => _seekWork = null);
  });
  Future<void> _drainSeeks() async {
    while (!disposed && _pendingSeek != null) {
      final target = _pendingSeek!;
      final session = _session;
      _pendingSeek = null;
      await _call<void>('seek', {'positionMs': sourcePositionFor(target).inMilliseconds.clamp(0, 2147483647)}, session);
      if (session == _session && !disposed) publishPlayheadRelocation(target);
    }
  }

  static int _nativeIndex(String id, String type) {
    if (!id.startsWith('$type:')) throw ArgumentError('Expected native $type track ID');
    final index = int.tryParse(id.substring(type.length + 1));
    if (index == null || index < 0) throw ArgumentError('Invalid native track ID');
    return index;
  }

  @override
  Future<void> selectAudioTrack(AudioTrack track) async {
    if (track == AudioTrack.auto) return; // Native default selection, not index zero.
    await _call<void>('selectAudioTrack', {'index': _nativeIndex(track.id, 'audio')});
    if (!disposed) updateSelectedAudioTrack(track.id);
  }

  @override
  Future<void> selectSubtitleTrack(SubtitleTrack track) async {
    _clearCaption();
    final generation = _subtitleGeneration;
    final session = _session;
    final external = track.uri != null && track.isExternal;
    final index = track == SubtitleTrack.off || external ? -1 : _nativeIndex(track.id, 'sub');
    await _call<void>('selectSubtitleTrack', {'index': index});
    if (disposed || session != _session || generation != _subtitleGeneration) return;
    updateSelectedSubtitleTrack(track.id);
    if (external) {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      _captionClient = client;
      try {
        final cues = await loadTizenCaptions(Uri.parse(track.uri!), client);
        if (cues.isEmpty) throw const FormatException('No supported text cues');
        if (!disposed && session == _session && generation == _subtitleGeneration) _cues = cues;
      } catch (_) {
        if (!disposed && session == _session && generation == _subtitleGeneration) {
          updateSelectedSubtitleTrack(SubtitleTrack.off.id);
          throw const FormatException('Tizen text subtitles unavailable; select server burn-in');
        }
      } finally {
        client.close(force: true);
        if (identical(_captionClient, client)) _captionClient = null;
      }
    }
  }

  void _clearCaption({bool clearCues = true}) {
    _subtitleGeneration++;
    _captionTimer?.cancel();
    _captionClient?.close(force: true);
    _captionClient = null;
    if (clearCues) _cues = const [];
    if (!disposed) caption.value = '';
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0, 100);
    if (_opened) await _call<void>('setVolume', {'volume': _volume});
    setVolumeState(_volume);
  }

  @override
  Future<void> setRate(double rate) async {
    if (!rate.isFinite || rate < 0.5 || rate > 2) throw ArgumentError('Tizen playback rate must be 0.5–2');
    _rate = rate;
    if (_opened) await _call<void>('setRate', {'rate': rate});
    setRateState(rate);
  }

  @override
  Future<bool> setVisible(bool visible, {bool restoreOnWindowVisible = false}) async {
    if (!_opened || audioOnly) return false;
    await _call<void>('setVisible', {'visible': visible});
    return true;
  }

  @override
  Future<void> setVideoRect({
    required int left,
    required int top,
    required int right,
    required int bottom,
    required double devicePixelRatio,
  }) => _call<void>('setVideoRect', {'left': left, 'top': top, 'right': right, 'bottom': bottom});
  @override
  Future<void> setBoxFitMode(int mode) async {
    if (mode < 0 || mode > 2) throw ArgumentError('Invalid display mode');
    _displayMode = mode;
    if (_opened) await _call<void>('setDisplayMode', {'mode': mode});
  }

  @override
  Future<Map<String, dynamic>> getStats() async => {
    'videoWidth': _width,
    'videoHeight': _height,
    'playerType': 'tizen',
  };
  @override
  Future<String?> getProperty(String name) async => switch (name) {
    'pause' => state.playing ? 'no' : 'yes',
    'time-pos' => '${currentPosition.inMilliseconds / 1000}',
    'duration' => '${state.duration.inMilliseconds / 1000}',
    'width' || 'dwidth' => _width?.toString(),
    'height' || 'dheight' => _height?.toString(),
    _ => null,
  };
  @override
  Future<void> setProperty(String name, String value) async {
    switch (name) {
      case 'pause':
        await (value == 'yes' ? pause() : play());
      case 'sub-visibility':
        if (value == 'no') await selectSubtitleTrack(SubtitleTrack.off);
      // The Playback Buffer setting's tier, by the name PlayerAndroid takes it.
      // The host turns it into the TV's wait for media, with every open.
      case 'exo-buffer-tier':
        _bufferTier = value;
      default:
        throw UnsupportedError('mpv option $name is unavailable on Tizen');
    }
  }

  @override
  Future<void> command(List<String> args) async => throw UnsupportedError('mpv commands are unavailable on Tizen');
  @override
  Future<void> dispose({bool preserveDisplayMode = false}) async {
    if (disposed) return;
    _session++;
    _pendingSeek = null;
    _clearCaption();
    final watch = Stopwatch()..start();
    await super.dispose(preserveDisplayMode: preserveDisplayMode);
    _logIfSlow('dispose', watch);
    caption.dispose();
  }
}
