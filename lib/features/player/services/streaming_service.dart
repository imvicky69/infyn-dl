import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;
import '../../downloader/services/android_downloader_service.dart';
import '../../library/models/track.dart';

/// Metadata for a resolved YouTube audio stream.
class ResolvedStreamInfo {
  final String url;
  final int totalBytes;
  final String mimeType;

  const ResolvedStreamInfo({
    required this.url,
    required this.totalBytes,
    required this.mimeType,
  });
}

/// Resolves direct YouTube audio CDN stream URLs using [youtube_explode_dart].
///
/// No yt-dlp, no native channels, no disk I/O — pure Dart HTTP.
/// Typical first-resolve latency: 300–800 ms.
/// Cache hits: 0 ms.
///
/// YouTube signed CDN URLs are valid for ~6 hours.
/// We cache for 5 hours to stay safe and avoid stale-URL errors.
class StreamingService {
  StreamingService._();

  static StreamingService? _instance;
  static StreamingService get instance => _instance ??= StreamingService._();

  final yt.YoutubeExplode _yt = yt.YoutubeExplode();

  /// In-memory stream info cache: videoId → (info, resolvedAt).
  final Map<String, _CachedStreamInfo> _cache = {};

  /// Streams currently being resolved — prevents duplicate concurrent fetches
  /// for the same video ID (e.g., rapid double-taps).
  final Map<String, Future<ResolvedStreamInfo?>> _pending = {};

  static const Duration _cacheTtl = Duration(hours: 5);

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Returns the stream metadata (URL, total size, mime type) for [videoId].
  Future<ResolvedStreamInfo?> resolveStreamInfo(String videoId) async {
    if (videoId.isEmpty) return null;

    // 1. Cache hit
    final cached = _cache[videoId];
    if (cached != null && !cached.isExpired) {
      debugPrint('StreamingService: cache hit for $videoId');
      return cached.info;
    }

    // 2. Dedup in-flight requests
    if (_pending.containsKey(videoId)) {
      debugPrint('StreamingService: awaiting in-flight resolve for $videoId');
      return _pending[videoId];
    }

    // 3. Fresh resolve
    final future = _doResolve(videoId);
    _pending[videoId] = future;
    try {
      final info = await future;
      return info;
    } finally {
      _pending.remove(videoId);
    }
  }

  /// Convenience helper returning just the URL for [videoId].
  Future<String?> resolveStreamUrl(String videoId) async {
    final info = await resolveStreamInfo(videoId);
    return info?.url;
  }

  Future<ResolvedStreamInfo?> _doResolve(String videoId) async {
    // 1. On Android, prioritize native yt-dlp which extracts unthrottled VISIONOS stream URLs.
    // These support arbitrary range seeking, open-ended streaming, and never suffer from 403 blocks.
    if (Platform.isAndroid) {
      try {
        debugPrint('StreamingService: resolving stream for $videoId via native yt-dlp …');
        final directUrl = await AndroidDownloaderService.instance
            .getStreamUrl('https://www.youtube.com/watch?v=$videoId');
        if (directUrl != null && directUrl.startsWith('http')) {
          final isWebm = directUrl.contains('mime=audio%2Fwebm');
          final info = ResolvedStreamInfo(
            url: directUrl,
            totalBytes: 0,
            mimeType: isWebm ? 'audio/webm' : 'audio/mp4',
          );
          _cache[videoId] =
              _CachedStreamInfo(info: info, resolvedAt: DateTime.now());
          debugPrint('StreamingService: successfully resolved via native yt-dlp for $videoId');
          return info;
        }
      } catch (nativeError) {
        debugPrint('StreamingService: native yt-dlp error for $videoId: $nativeError. Falling back...');
      }
    }

    // 2. Fallback: youtube_explode_dart
    try {
      debugPrint('StreamingService: resolving stream for $videoId …');
      final manifest = await _yt.videos.streamsClient.getManifest(videoId);

      // Pick best audio-only stream
      final audioOnly = manifest.audioOnly;
      if (audioOnly.isEmpty) {
        debugPrint('StreamingService: no audio-only streams for $videoId');
        return null;
      }

      // Prefer m4a/mp4 at highest bitrate, fallback to highest bitrate of any audio-only
      final mp4Streams = audioOnly.where(
        (s) =>
            s.codec.mimeType.contains('mp4') ||
            s.codec.mimeType.contains('m4a'),
      );
      final yt.AudioOnlyStreamInfo best = mp4Streams.isNotEmpty
          ? mp4Streams.withHighestBitrate()
          : audioOnly.withHighestBitrate();

      final info = ResolvedStreamInfo(
        url: best.url.toString(),
        totalBytes: best.size.totalBytes,
        mimeType: best.codec.mimeType,
      );

      _cache[videoId] =
          _CachedStreamInfo(info: info, resolvedAt: DateTime.now());
      debugPrint('StreamingService: resolved ${best.codec.mimeType} '
          '${best.bitrate.kiloBitsPerSecond.toStringAsFixed(0)} kbps (${best.size.totalBytes} bytes) for $videoId');
      return info;
    } catch (e) {
      debugPrint('StreamingService: youtube_explode error for $videoId: $e');
      return null;
    }
  }

  /// Fire-and-forget: pre-resolves stream URLs for the next [count] tracks
  /// in [tracks] (skipping any that are already local or already cached).
  void preResolveQueue(List<Track> tracks, {int count = 2}) {
    int resolved = 0;
    for (final track in tracks) {
      if (resolved >= count) break;
      if (track.isLocal) continue; // no stream needed
      final videoId = track.id;
      if (videoId.isEmpty) continue;
      final cached = _cache[videoId];
      if (cached != null && !cached.isExpired) continue; // already cached
      resolved++;
      unawaited(resolveStreamInfo(videoId)); // background, no await
    }
  }

  /// Removes a specific URL from cache (e.g. on playback error, force fresh resolve).
  void invalidate(String videoId) {
    _cache.remove(videoId);
  }

  /// Clears the entire URL cache. Call on session logout or memory pressure.
  void clearCache() {
    _cache.clear();
    _pending.clear();
  }
}

// ── Internal ──────────────────────────────────────────────────────────────────

class _CachedStreamInfo {
  final ResolvedStreamInfo info;
  final DateTime resolvedAt;

  const _CachedStreamInfo({required this.info, required this.resolvedAt});

  bool get isExpired =>
      DateTime.now().difference(resolvedAt) > StreamingService._cacheTtl;
}

/// Utility to fire an async call without needing to await it,
/// while suppressing the unawaited_futures lint locally.
void unawaited(Future<dynamic> future) {
  future.catchError((dynamic e) {
    debugPrint('StreamingService: background pre-resolve error: $e');
  });
}
