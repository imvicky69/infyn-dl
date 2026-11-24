import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../library/models/track.dart';
import '../../library/services/music_scanner_service.dart';
import 'recently_played_service.dart';
import 'streaming_proxy_service.dart';
import 'streaming_service.dart';

enum PlayerLoopMode { off, all, one }

/// Central audio playback controller using just_audio.
/// Persists last state (track, queue, position, shuffle, loop) across restarts.
class AudioPlayerService extends ChangeNotifier {
  static AudioPlayerService? _instance;
  static AudioPlayerService get instance =>
      _instance ??= AudioPlayerService._();

  AudioPlayerService._() {
    _initPlayer();
  }

  AudioPlayer? _player;

  Track? _currentTrack;
  List<Track> _queue = [];
  List<Track> _originalQueue = [];
  int _currentIndex = -1;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isPlaying = false;
  bool _isBuffering = false;
  double _volume = 1.0;
  bool _isShuffle = false;
  PlayerLoopMode _loopMode = PlayerLoopMode.off;

  /// True when the current track is being streamed via HTTP (not from local file).
  bool _isStreaming = false;

  /// Guard: true while setAudioSource/setAudioSources is in progress.
  bool _isLoadingSource = false;

  StreamSubscription<PlayerState>? _playerStateSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<Duration?>? _durationSubscription;
  StreamSubscription<double>? _volumeSubscription;
  StreamSubscription<int?>? _currentIndexSubscription;

  Timer? _persistDebounce;

  // Getters
  Track? get currentTrack => _currentTrack;

  @visibleForTesting
  set currentTrack(Track? track) {
    _currentTrack = track;
    notifyListeners();
  }

  List<Track> get queue => List.unmodifiable(_queue);
  int get currentIndex => _currentIndex;
  Duration get position => _position;
  Duration get duration => _duration;
  bool get isPlaying => _isPlaying;
  bool get isBuffering => _isBuffering;
  double get volume => _volume;
  bool get isShuffle => _isShuffle;
  PlayerLoopMode get loopMode => _loopMode;
  bool get hasPrevious => _currentIndex > 0 || _position.inSeconds > 3;
  bool get hasNext =>
      _queue.isNotEmpty &&
      (_currentIndex < _queue.length - 1 || _loopMode == PlayerLoopMode.all);
  bool get isStreaming => _isStreaming;

  void _initPlayer() {
    try {
      final player = AudioPlayer();
      _player = player;

      _playerStateSubscription = player.playerStateStream.listen((state) {
        final wasPlaying = _isPlaying;
        _isPlaying = state.playing;
        _isBuffering = state.processingState == ProcessingState.buffering ||
            state.processingState == ProcessingState.loading;

        if (state.processingState == ProcessingState.completed) {
          if (!_isLoadingSource) {
            final isNearEnd = _duration > Duration.zero &&
                _position >= _duration - const Duration(seconds: 4);
            if (isNearEnd) {
              _handleTrackCompleted();
            } else {
              debugPrint(
                  'AudioPlayerService: Ignoring premature completed (pos: $_position, dur: $_duration)');
            }
          }
        }

        if (wasPlaying != _isPlaying || _isBuffering) {
          notifyListeners();
        }
      });

      _positionSubscription = player.positionStream.listen((pos) {
        _position = pos;
        notifyListeners();
        _scheduleStatePersist();
      });

      _durationSubscription = player.durationStream.listen((dur) {
        if (dur != null && dur != Duration.zero) {
          _duration = dur;
          if (_currentTrack != null) {
            if (_currentTrack!.duration == null ||
                _currentTrack!.duration == Duration.zero) {
              _currentTrack = _currentTrack!.copyWith(duration: dur);
            }
            MusicScannerService.instance
                .updateTrackDuration(_currentTrack!.id, dur);
          }
          notifyListeners();
        }
      });

      _volumeSubscription = player.volumeStream.listen((vol) {
        _volume = vol.clamp(0.0, 1.0);
        notifyListeners();
      });

      _currentIndexSubscription = player.currentIndexStream.listen((index) {
        if (index != null && index >= 0 && index < _queue.length) {
          if (_currentIndex != index || _currentTrack?.id != _queue[index].id) {
            _currentIndex = index;
            _currentTrack = _queue[index];
            _isStreaming = !_currentTrack!.isLocal;
            _duration = _currentTrack!.duration ?? Duration.zero;
            _position = Duration.zero;
            RecentlyPlayedService.instance.addTrack(_currentTrack!);
            notifyListeners();
            _scheduleStatePersist();
            _preResolveUpcoming();
          }
        }
      });

      _restoreLastState();
    } catch (e) {
      debugPrint('AudioPlayerService initialization error: $e');
    }
  }

  // ── State persistence ────────────────────────────────────────────────────

  static const String _kLastTrackJson = 'player_last_track_json';
  static const String _kLastQueueJson = 'player_last_queue_json';
  static const String _kLastTrackId = 'player_last_track_id';
  static const String _kLastQueueIds = 'player_last_queue_ids';
  static const String _kLastPosition = 'player_last_position_ms';
  static const String _kLastShuffle = 'player_last_shuffle';
  static const String _kLastLoop = 'player_last_loop';
  static const String _kLastIndex = 'player_last_index';

  void _scheduleStatePersist() {
    if (_currentTrack == null) return;
    _persistDebounce?.cancel();
    _persistDebounce = Timer(const Duration(seconds: 3), _persistState);
  }

  Future<void> _persistState() async {
    if (_currentTrack == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _kLastTrackJson, jsonEncode(_currentTrack!.toJson()));
      await prefs.setString(_kLastTrackId, _currentTrack!.id);
      await prefs.setString(
          _kLastQueueJson, jsonEncode(_queue.map((t) => t.toJson()).toList()));
      await prefs.setStringList(
          _kLastQueueIds, _queue.map((t) => t.id).toList());
      await prefs.setInt(_kLastPosition, _position.inMilliseconds);
      await prefs.setBool(_kLastShuffle, _isShuffle);
      await prefs.setInt(_kLastLoop, _loopMode.index);
      await prefs.setInt(_kLastIndex, _currentIndex);
    } catch (e) {
      debugPrint('AudioPlayerService._persistState error: $e');
    }
  }

  Future<void> _restoreLastState() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      Track? restoredTrack;
      final lastTrackJsonStr = prefs.getString(_kLastTrackJson);
      if (lastTrackJsonStr != null && lastTrackJsonStr.isNotEmpty) {
        try {
          final decoded = jsonDecode(lastTrackJsonStr);
          if (decoded is Map<String, dynamic>) {
            restoredTrack = Track.fromJson(decoded);
          }
        } catch (_) {}
      }

      final positionMs = prefs.getInt(_kLastPosition) ?? 0;
      final shuffle = prefs.getBool(_kLastShuffle) ?? false;
      final loopIndex = prefs.getInt(_kLastLoop) ?? 0;
      final savedIndex = prefs.getInt(_kLastIndex) ?? 0;

      List<Track> restoredQueue = [];
      final queueJsonStr = prefs.getString(_kLastQueueJson);
      if (queueJsonStr != null && queueJsonStr.isNotEmpty) {
        try {
          final List<dynamic> decodedList = jsonDecode(queueJsonStr);
          restoredQueue = decodedList
              .map((item) => Track.fromJson(Map<String, dynamic>.from(item)))
              .where((t) => t.id.isNotEmpty && t.title.isNotEmpty)
              .toList();
        } catch (_) {}
      }

      if (restoredTrack == null) {
        final lastTrackId = prefs.getString(_kLastTrackId);
        if (lastTrackId == null) return;
        final allTracks = MusicScannerService.instance.tracksNotifier.value;
        restoredTrack = allTracks.where((t) => t.id == lastTrackId).firstOrNull;
        if (restoredTrack == null) return;
      }

      _isShuffle = shuffle;
      _loopMode = PlayerLoopMode
          .values[loopIndex.clamp(0, PlayerLoopMode.values.length - 1)];
      _currentTrack = restoredTrack;
      _position = Duration(milliseconds: positionMs);
      _duration = restoredTrack.duration ?? Duration.zero;

      if (restoredQueue.isNotEmpty) {
        _originalQueue = List<Track>.from(restoredQueue);
        _queue = List<Track>.from(restoredQueue);
        _currentIndex = savedIndex.clamp(0, _queue.length - 1);
      } else {
        _originalQueue = [restoredTrack];
        _queue = [restoredTrack];
        _currentIndex = 0;
      }

      // Restore local tracks only — streaming tracks need fresh CDN URL
      if (restoredTrack.isLocal &&
          restoredTrack.filePath != null &&
          File(restoredTrack.filePath!).existsSync()) {
        try {
          _isLoadingSource = true;
          await _player?.setFilePath(restoredTrack.filePath!);
          if (positionMs > 0) {
            await _player?.seek(Duration(milliseconds: positionMs));
          }
        } catch (e) {
          debugPrint('AudioPlayerService: Error restoring file path: $e');
        } finally {
          _isLoadingSource = false;
        }
      }

      notifyListeners();
    } catch (e) {
      debugPrint('AudioPlayerService._restoreLastState error: $e');
    }
  }

  // ── Source Builder ──────────────────────────────────────────────────────

  MediaItem _buildMediaItem(Track track) {
    Uri? artUri;
    if (track.artworkPath != null && track.artworkPath!.isNotEmpty) {
      artUri = track.artworkPath!.startsWith('http')
          ? Uri.tryParse(track.artworkPath!)
          : Uri.file(track.artworkPath!);
    }
    return MediaItem(
      id: track.id,
      title: track.title,
      artist: track.artist,
      artUri: artUri,
      duration: track.duration,
    );
  }

  AudioSource _buildAudioSource(Track track) {
    final tag = _buildMediaItem(track);
    if (track.isLocal && track.filePath != null && track.filePath!.isNotEmpty) {
      return AudioSource.file(track.filePath!, tag: tag);
    } else {
      final proxyUrl =
          StreamingProxyService.instance.getStreamUrlForTrackId(track.id);
      return AudioSource.uri(Uri.parse(proxyUrl), tag: tag);
    }
  }

  // ── Playback ─────────────────────────────────────────────────────────────

  void _setupQueue(Track track, List<Track>? queue) {
    if (queue != null && queue.isNotEmpty) {
      _originalQueue = List<Track>.from(queue);
      if (_isShuffle) {
        _queue = _createShuffledQueue(_originalQueue, track);
      } else {
        _queue = List<Track>.from(_originalQueue);
      }
    } else if (_queue.isEmpty || !_queue.contains(track)) {
      _originalQueue = [track];
      _queue = [track];
    }
    _currentIndex = _queue.indexOf(track);
    if (_currentIndex == -1) {
      _queue.insert(0, track);
      _currentIndex = 0;
    }
  }

  /// Plays a local track file and optionally updates the playback queue.
  Future<void> playTrack(Track track, {List<Track>? queue}) async {
    try {
      RecentlyPlayedService.instance.addTrack(track);
      _setupQueue(track, queue);

      _currentTrack = track;
      _position = Duration.zero;
      _duration = track.duration ?? Duration.zero;
      _isStreaming = !track.isLocal;
      notifyListeners();

      if (!track.isLocal) {
        await streamTrack(track, queue: queue);
        return;
      }

      await StreamingProxyService.instance.ensureStarted();

      final sources = _queue.map(_buildAudioSource).toList();
      _isLoadingSource = true;
      try {
        await _player?.setAudioSources(
          sources,
          initialIndex: _currentIndex,
          preload: false,
        );
      } finally {
        _isLoadingSource = false;
      }

      final loadedDuration = _player?.duration;
      if (loadedDuration != null && loadedDuration > Duration.zero) {
        _duration = loadedDuration;
        _currentTrack = _currentTrack?.copyWith(duration: loadedDuration);
      }

      await _player?.play();
      await _persistState();
    } catch (e) {
      debugPrint('Error playing track "${track.title}": $e');
      _isBuffering = false;
      notifyListeners();
    }
  }

  /// Streams a track via the loopback proxy for YouTube CDN compatibility.
  Future<void> streamTrack(
    Track track, {
    List<Track>? queue,
    bool isRetry = false,
  }) async {
    try {
      if (track.isLocal) {
        await playTrack(track, queue: queue);
        return;
      }

      RecentlyPlayedService.instance.addTrack(track);
      _setupQueue(track, queue);

      _currentTrack = track;
      _position = Duration.zero;
      _duration = track.duration ?? Duration.zero;
      _isStreaming = true;
      _isBuffering = true;
      notifyListeners();

      // Ensure proxy is running and pre-resolve the stream URL
      await StreamingProxyService.instance.ensureStarted();
      final videoId = track.id;

      // Pre-resolve the CDN URL so it's cached when the proxy handles requests
      final streamInfo =
          await StreamingService.instance.resolveStreamInfo(videoId);
      if (streamInfo == null) {
        debugPrint(
            'AudioPlayerService: streamInfo null for "${track.title}", aborting.');
        _isStreaming = false;
        _isBuffering = false;
        notifyListeners();
        return;
      }

      final sources = _queue.map(_buildAudioSource).toList();
      try {
        _isLoadingSource = true;
        try {
          await _player?.setAudioSources(
            sources,
            initialIndex: _currentIndex,
            preload: false,
          );
        } finally {
          _isLoadingSource = false;
        }

        final loadedDuration = _player?.duration;
        if (loadedDuration != null && loadedDuration > Duration.zero) {
          _duration = loadedDuration;
          _currentTrack = _currentTrack?.copyWith(duration: loadedDuration);
        }

        await _player?.play();
        await _persistState();
        _preResolveUpcoming();
      } catch (e) {
        debugPrint('AudioPlayerService: streamTrack playback error: $e');
        StreamingService.instance.invalidate(videoId);
        if (!isRetry) {
          debugPrint(
              'AudioPlayerService: Retrying streamTrack with fresh URL...');
          await streamTrack(track, queue: queue, isRetry: true);
          return;
        }
        _isStreaming = false;
        _isBuffering = false;
        notifyListeners();
      }
    } catch (e) {
      debugPrint(
          'AudioPlayerService: streamTrack error "${track.title}": $e');
      _isStreaming = false;
      _isBuffering = false;
      notifyListeners();
    }
  }

  static const int _preResolveCount = 2;

  void _preResolveUpcoming() {
    if (_queue.isEmpty || _currentIndex < 0) return;
    final upcoming = <Track>[];
    for (var i = _currentIndex + 1;
        i < _queue.length && upcoming.length < _preResolveCount;
        i++) {
      if (!_queue[i].isLocal) upcoming.add(_queue[i]);
    }
    if (upcoming.isNotEmpty) {
      StreamingService.instance.preResolveQueue(upcoming,
          count: _preResolveCount);
    }
  }

  /// Sets or updates the upcoming queue behind the currently playing track.
  Future<void> setUpcomingQueue(List<Track> upcomingTracks) async {
    if (upcomingTracks.isEmpty) return;
    final cappedUpcoming = upcomingTracks.take(25).toList();
    if (_currentTrack == null) {
      _originalQueue = List<Track>.from(cappedUpcoming);
      _queue = List<Track>.from(cappedUpcoming);
      _currentIndex = 0;
      notifyListeners();
      return;
    }

    final filteredUpcoming =
        cappedUpcoming.where((t) => t.id != _currentTrack!.id).toList();
    if (filteredUpcoming.isEmpty) return;

    final history = _currentIndex >= 0 && _currentIndex < _queue.length
        ? _queue.sublist(0, _currentIndex + 1)
        : [_currentTrack!];
    _queue = [...history, ...filteredUpcoming];
    _originalQueue = List<Track>.from(_queue);
    notifyListeners();
    _preResolveUpcoming();

    // Update player sources seamlessly so hasNext/hasPrevious update in notifications
    try {
      final sources = _queue.map(_buildAudioSource).toList();
      _isLoadingSource = true;
      try {
        await _player?.setAudioSources(
          sources,
          initialIndex: _currentIndex,
          initialPosition: _position,
          preload: false,
        );
      } finally {
        _isLoadingSource = false;
      }
    } catch (e) {
      debugPrint('AudioPlayerService: Error updating queue sources: $e');
    }
  }

  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex == newIndex) return;
    if (newIndex > oldIndex) newIndex--;

    final track = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, track);

    if (_currentTrack != null) {
      _currentIndex = _queue.indexOf(_currentTrack!);
    }

    notifyListeners();
    _persistState();
  }

  void removeFromQueue(int index) {
    if (index == _currentIndex) return;
    if (index < 0 || index >= _queue.length) return;
    _queue.removeAt(index);
    if (index < _currentIndex) {
      _currentIndex--;
    }
    notifyListeners();
    _persistState();
  }

  Future<void> togglePlayPause() async {
    if (_currentTrack == null) return;
    if (_isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> play() async {
    if (_currentTrack == null && _queue.isNotEmpty) {
      await playTrack(_queue.first);
      return;
    }
    await _player?.play();
  }

  Future<void> pause() async {
    await _player?.pause();
    await _persistState();
  }

  Future<void> seek(Duration targetPosition) async {
    final clamped = Duration(
      milliseconds: targetPosition.inMilliseconds.clamp(
          0,
          _duration.inMilliseconds > 0
              ? _duration.inMilliseconds
              : targetPosition.inMilliseconds),
    );
    _position = clamped;
    notifyListeners();
    await _player?.seek(clamped);
  }

  Future<void> skipToNext() async {
    if (_queue.isEmpty) return;

    if (_loopMode == PlayerLoopMode.one) {
      await seek(Duration.zero);
      await play();
      return;
    }

    if (_player != null && _player!.hasNext) {
      await _player!.seekToNext();
      await _player!.play();
      return;
    }

    if (_currentIndex < _queue.length - 1) {
      final nextTrack = _queue[_currentIndex + 1];
      if (nextTrack.isLocal) {
        await playTrack(nextTrack);
      } else {
        await streamTrack(nextTrack);
      }
    } else if (_loopMode == PlayerLoopMode.all) {
      if (_player != null && _player!.audioSources.isNotEmpty) {
        await _player!.seek(Duration.zero, index: 0);
        await _player!.play();
      } else {
        final firstTrack = _queue.first;
        if (firstTrack.isLocal) {
          await playTrack(firstTrack);
        } else {
          await streamTrack(firstTrack);
        }
      }
    } else {
      await pause();
      await seek(Duration.zero);
    }
  }

  Future<void> skipToPrevious() async {
    if (_queue.isEmpty) return;

    if (_position.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }

    if (_player != null && _player!.hasPrevious) {
      await _player!.seekToPrevious();
      await _player!.play();
      return;
    }

    if (_currentIndex > 0) {
      final prevTrack = _queue[_currentIndex - 1];
      if (prevTrack.isLocal) {
        await playTrack(prevTrack);
      } else {
        await streamTrack(prevTrack);
      }
    } else if (_loopMode == PlayerLoopMode.all) {
      if (_player != null && _player!.audioSources.isNotEmpty) {
        await _player!.seek(Duration.zero, index: _queue.length - 1);
        await _player!.play();
      } else {
        final lastTrack = _queue.last;
        if (lastTrack.isLocal) {
          await playTrack(lastTrack);
        } else {
          await streamTrack(lastTrack);
        }
      }
    } else {
      await seek(Duration.zero);
    }
  }

  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 1.0);
    _volume = clamped;
    notifyListeners();
    await _player?.setVolume(clamped);
  }

  void toggleShuffle() {
    _isShuffle = !_isShuffle;
    if (_isShuffle && _currentTrack != null) {
      _queue = _createShuffledQueue(_originalQueue, _currentTrack!);
      _currentIndex = _queue.indexOf(_currentTrack!);
    } else {
      _queue = List<Track>.from(_originalQueue);
      if (_currentTrack != null) {
        _currentIndex = _queue.indexOf(_currentTrack!);
      }
    }
    notifyListeners();
    _persistState();
  }

  List<Track> _createShuffledQueue(List<Track> list, Track current) {
    final remaining = list.where((t) => t != current).toList();
    remaining.shuffle(Random());
    return [current, ...remaining];
  }

  void toggleLoopMode() {
    switch (_loopMode) {
      case PlayerLoopMode.off:
        _loopMode = PlayerLoopMode.all;
        break;
      case PlayerLoopMode.all:
        _loopMode = PlayerLoopMode.one;
        break;
      case PlayerLoopMode.one:
        _loopMode = PlayerLoopMode.off;
        break;
    }
    notifyListeners();
    _persistState();
  }

  void toggleRepeatMode() => toggleLoopMode();

  void _handleTrackCompleted() {
    if (_loopMode == PlayerLoopMode.one) {
      seek(Duration.zero);
      play();
    } else {
      _skipToNextWithStreaming();
    }
  }

  Future<void> _skipToNextWithStreaming() async {
    if (_queue.isEmpty) return;
    if (_currentIndex < _queue.length - 1) {
      final nextTrack = _queue[_currentIndex + 1];
      if (nextTrack.isLocal) {
        await playTrack(nextTrack);
      } else {
        await streamTrack(nextTrack);
      }
    } else if (_loopMode == PlayerLoopMode.all) {
      final firstTrack = _queue.first;
      if (firstTrack.isLocal) {
        await playTrack(firstTrack);
      } else {
        await streamTrack(firstTrack);
      }
    } else {
      await pause();
      await seek(Duration.zero);
    }
  }

  Future<void> stop() async {
    await _player?.stop();
    _currentTrack = null;
    _position = Duration.zero;
    _duration = Duration.zero;
    _isPlaying = false;
    _isStreaming = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _persistDebounce?.cancel();
    _playerStateSubscription?.cancel();
    _positionSubscription?.cancel();
    _durationSubscription?.cancel();
    _volumeSubscription?.cancel();
    _currentIndexSubscription?.cancel();
    _player?.dispose();
    super.dispose();
  }
}
