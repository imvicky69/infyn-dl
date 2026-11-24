import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'streaming_service.dart';

/// A lightweight in-process HTTP proxy that mediates between ExoPlayer
/// and YouTube's CDN.
///
/// YouTube CDN URLs reject:
///   - Requests with no Range header (403)
///   - Open-ended Range requests like `bytes=0-` (403)
///   - Range requests larger than ~262 KB (403)
///
/// They accept:
///   - Bounded Range requests ≤262144 bytes, e.g., `bytes=0-262143` → 206
///
/// This proxy converts ExoPlayer's open-ended or large Range requests into
/// multiple bounded 256 KB chunks, streams them back sequentially, and
/// transparently refreshes expired CDN tokens (403/410).
class StreamingProxyService {
  StreamingProxyService._();
  static final StreamingProxyService instance = StreamingProxyService._();

  HttpServer? _server;
  int _port = 0;
  int get port => _port;

  /// Max chunk size that YouTube CDN accepts without 403.
  static const int _chunkSize = 262143; // 256 KB - 1

  /// Returns the local streaming proxy URL for a given [videoId].
  String getStreamUrlForTrackId(String videoId) {
    return 'http://127.0.0.1:$_port/stream?id=$videoId';
  }

  /// Ensures the local loopback HTTP server is running.
  Future<void> ensureStarted() async {
    if (_server != null) return;
    try {
      _server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: true,
      );
      _server!.idleTimeout = null; // Prevent 2-min periodic timer in tests
      _port = _server!.port;
      debugPrint('StreamingProxyService: Running on 127.0.0.1:$_port');
      _server!.listen(_handleRequest, onError: (e) {
        debugPrint('StreamingProxyService server error: $e');
      });
    } catch (e) {
      debugPrint('StreamingProxyService: Error starting proxy: $e');
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final videoId = request.uri.queryParameters['id'] ?? '';
    if (videoId.isEmpty) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }

    try {
      // 1. Resolve CDN stream info (cached or fresh)
      var info = await StreamingService.instance.resolveStreamInfo(videoId);
      if (info == null) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);

      // 2. Attempt direct proxying with ExoPlayer's requested Range header.
      // Unthrottled CDN streams (VISIONOS) support open-ended and arbitrary ranges natively.
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);

      HttpClientResponse? cdnResponse;
      try {
        final cdnReq = await client.getUrl(Uri.parse(info.url));
        if (rangeHeader != null) {
          cdnReq.headers.set(HttpHeaders.rangeHeader, rangeHeader);
        }
        cdnResponse = await cdnReq.close();

        // If token expired, refresh once and retry
        if (cdnResponse.statusCode == HttpStatus.forbidden ||
            cdnResponse.statusCode == HttpStatus.gone) {
          debugPrint('StreamingProxyService: Token expired (${cdnResponse.statusCode}) for $videoId, refreshing…');
          StreamingService.instance.invalidate(videoId);
          info = await StreamingService.instance.resolveStreamInfo(videoId);
          if (info != null) {
            final retryReq = await client.getUrl(Uri.parse(info.url));
            if (rangeHeader != null) {
              retryReq.headers.set(HttpHeaders.rangeHeader, rangeHeader);
            }
            cdnResponse = await retryReq.close();
          }
        }
      } catch (e) {
        debugPrint('StreamingProxyService: Direct request error: $e');
      }

      // If direct request succeeded (200 OK or 206 Partial Content), pipe directly to ExoPlayer!
      if (cdnResponse != null &&
          (cdnResponse.statusCode == HttpStatus.ok ||
              cdnResponse.statusCode == HttpStatus.partialContent)) {
        request.response.statusCode = cdnResponse.statusCode;
        cdnResponse.headers.forEach((name, values) {
          final lower = name.toLowerCase();
          if (lower == HttpHeaders.contentLengthHeader.toLowerCase() ||
              lower == HttpHeaders.contentRangeHeader.toLowerCase() ||
              lower == HttpHeaders.contentTypeHeader.toLowerCase() ||
              lower == HttpHeaders.acceptRangesHeader.toLowerCase()) {
            for (final v in values) {
              request.response.headers.set(name, v);
            }
          }
        });

        try {
          await request.response.addStream(cdnResponse);
        } catch (_) {
          // Client disconnected / seeked
        } finally {
          try {
            await request.response.close();
          } catch (_) {}
        }
        return;
      }

      // 3. Fallback: Bounded chunk streaming (only if CDN rejected open-ended range with 403)
      debugPrint('StreamingProxyService: Falling back to bounded chunk mode for $videoId');
      int rangeStart = 0;
      int? rangeEnd;

      if (rangeHeader != null) {
        final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
        if (match != null) {
          rangeStart = int.parse(match.group(1)!);
          final endStr = match.group(2);
          if (endStr != null && endStr.isNotEmpty) {
            rangeEnd = int.parse(endStr);
          }
        }
      }

      if (info == null) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      final totalBytes = info.totalBytes > 0 ? info.totalBytes : null;
      final effectiveEnd = rangeEnd ??
          (totalBytes != null ? totalBytes - 1 : rangeStart + (_chunkSize * 4));

      if (totalBytes != null && totalBytes > 0) {
        final contentLength = effectiveEnd - rangeStart + 1;
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $rangeStart-$effectiveEnd/$totalBytes');
        request.response.headers
            .set(HttpHeaders.contentLengthHeader, contentLength.toString());
      } else {
        request.response.statusCode = HttpStatus.ok;
      }
      request.response.headers
          .set(HttpHeaders.contentTypeHeader, info.mimeType.isNotEmpty ? info.mimeType : 'audio/mp4');
      request.response.headers
          .set(HttpHeaders.acceptRangesHeader, 'bytes');

      int pos = rangeStart;
      while (pos <= effectiveEnd) {
        final chunkEnd = min(pos + _chunkSize, effectiveEnd);

        HttpClientResponse? chunkResponse;
        for (var attempt = 0; attempt < 2; attempt++) {
          final chunkClient = HttpClient();
          chunkClient.connectionTimeout = const Duration(seconds: 15);
          try {
            final cdnReq = await chunkClient.getUrl(Uri.parse(info!.url));
            cdnReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$pos-$chunkEnd');
            final res = await cdnReq.close();
            if (res.statusCode == HttpStatus.forbidden ||
                res.statusCode == HttpStatus.gone) {
              StreamingService.instance.invalidate(videoId);
              info = await StreamingService.instance.resolveStreamInfo(videoId);
              if (info == null) break;
              continue;
            }
            chunkResponse = res;
            break;
          } catch (e) {
            chunkClient.close();
            if (attempt == 1) break;
          }
        }

        if (chunkResponse == null) {
          break; // Stop cleanly, never loop infinitely!
        }

        try {
          await request.response.addStream(chunkResponse);
        } catch (e) {
          return;
        }

        pos = chunkEnd + 1;
      }

      await request.response.close();
    } catch (e) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _port = 0;
  }
}
