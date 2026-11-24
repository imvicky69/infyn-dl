import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/ui_feedback_helper.dart';
import '../../../shared/widgets/shimmer_skeleton.dart';
import '../../downloader/models/download_format.dart';
import '../../downloader/models/media_quality.dart';
import '../../downloader/models/playlist_metadata.dart';
import '../../downloader/models/video_metadata.dart';
import '../../downloader/services/android_downloader_service.dart';
import '../../downloader/services/download_history_service.dart';
import '../../downloader/services/music_download_manager.dart';
import '../../library/models/track.dart';
import '../../library/services/music_scanner_service.dart';
import '../../player/services/audio_player_service.dart';
import '../../settings/services/settings_service.dart';
import '../models/search_playlist_info.dart';
import '../services/ytm_search_service.dart';
import 'search_playlist_detail_screen.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  static final ValueNotifier<String?> externalSearchQuery =
      ValueNotifier<String?>(null);

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

enum SearchFilter { songs, playlists }

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _searchController = TextEditingController();
  Timer? _debounceTimer;
  List<Track> _songResults = [];
  List<SearchPlaylistInfo> _playlistResults = [];
  List<String> _recentSearches = [];
  bool _isLoading = false;
  SearchFilter _currentFilter = SearchFilter.songs;

  VideoMetadata? _pastedVideoMetadata;
  String? _pastedUrl;
  bool _isFetchingLink = false;
  DownloadFormat _selectedFormat = DownloadFormat.mp3;
  final VideoQuality _selectedVideoQuality = VideoQuality.best;

  @override
  void initState() {
    super.initState();
    _loadRecentSearches();
    DownloadHistoryService.instance.changeNotifier
        .addListener(_onHistoryChanged);
    MusicScannerService.instance.tracksNotifier.addListener(_onHistoryChanged);
    MusicDownloadManager.instance.addListener(_onHistoryChanged);
    AudioPlayerService.instance.addListener(_onHistoryChanged);

    SearchScreen.externalSearchQuery.addListener(_onExternalQueryChanged);
    if (SearchScreen.externalSearchQuery.value != null &&
        SearchScreen.externalSearchQuery.value!.isNotEmpty) {
      final query = SearchScreen.externalSearchQuery.value!;
      SearchScreen.externalSearchQuery.value = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _searchController.text = query;
        _performSearch(query);
      });
    }
  }

  void _onExternalQueryChanged() {
    final q = SearchScreen.externalSearchQuery.value;
    if (q != null && q.isNotEmpty && mounted) {
      SearchScreen.externalSearchQuery.value = null;
      _searchController.text = q;
      _performSearch(q);
    }
  }

  Future<void> _loadRecentSearches() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList('recent_searches') ?? [];
      if (mounted) setState(() => _recentSearches = list);
    } catch (_) {}
  }

  Future<void> _saveRecentSearch(String query) async {
    final clean = query.trim();
    if (clean.isEmpty) return;
    final updated = [
      clean,
      ..._recentSearches.where((s) => s.toLowerCase() != clean.toLowerCase())
    ].take(8).toList();
    if (mounted) setState(() => _recentSearches = updated);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('recent_searches', updated);
    } catch (_) {}
  }

  Future<void> _clearRecentSearches() async {
    if (mounted) setState(() => _recentSearches = []);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('recent_searches');
    } catch (_) {}
  }

  void _onHistoryChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _searchController.dispose();
    DownloadHistoryService.instance.changeNotifier
        .removeListener(_onHistoryChanged);
    MusicScannerService.instance.tracksNotifier
        .removeListener(_onHistoryChanged);
    MusicDownloadManager.instance.removeListener(_onHistoryChanged);
    AudioPlayerService.instance.removeListener(_onHistoryChanged);
    SearchScreen.externalSearchQuery.removeListener(_onExternalQueryChanged);
    super.dispose();
  }

  void _onSearchQueryChanged(String val) {
    setState(() {});
    _debounceTimer?.cancel();
    final query = val.trim();
    if (query.isEmpty) {
      setState(() {
        _songResults = [];
        _playlistResults = [];
        _pastedVideoMetadata = null;
        _isLoading = false;
      });
      return;
    }

    final isUrl = query.startsWith('http://') || query.startsWith('https://');
    _debounceTimer = Timer(Duration(milliseconds: isUrl ? 250 : 450), () {
      if (mounted && _searchController.text.trim() == query) {
        _performSearch(query);
      }
    });
  }

  bool _isValidUrl(String input) {
    var trimmed = input.trim();
    if (trimmed.isEmpty) return false;
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'https://$trimmed';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return host.contains('youtube.com') ||
        host.contains('youtu.be') ||
        host.contains('music.youtube.com');
  }

  bool _isPlaylistUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('list=') || lower.contains('/playlist');
  }

  Future<void> _handleUrlInput(String rawUrl) async {
    setState(() {
      _isLoading = true;
      _isFetchingLink = true;
      _pastedVideoMetadata = null;
    });

    try {
      var queryUrl = rawUrl.trim();
      if (!queryUrl.startsWith('http://') && !queryUrl.startsWith('https://')) {
        queryUrl = 'https://$queryUrl';
      }

      if (_isPlaylistUrl(queryUrl)) {
        final uri = Uri.tryParse(queryUrl);
        final listId = uri?.queryParameters['list'];

        var fetchUrl = queryUrl;
        if (fetchUrl.contains('music.youtube.com/playlist')) {
          fetchUrl = fetchUrl.replaceAll(
              'music.youtube.com/playlist', 'www.youtube.com/playlist');
        }

        PlaylistMetadata? playlist;
        try {
          playlist = await AndroidDownloaderService.instance
              .fetchPlaylistMetadata(fetchUrl);
        } catch (e) {
          debugPrint('fetchPlaylistMetadata error: $e');
        }

        SearchPlaylistInfo playlistInfo;
        final effectiveId = listId ??
            (playlist != null && playlist.id.isNotEmpty
                ? playlist.id
                : queryUrl);

        if (playlist != null &&
            playlist.title.isNotEmpty &&
            playlist.title != 'YouTube Playlist') {
          // Pre-cache tracks into YtmSearchService so detail screen has instant access
          if (playlist.entries.isNotEmpty) {
            final tracks = playlist.entries.map((entry) {
              final dur = entry.duration > 0
                  ? Duration(seconds: entry.duration)
                  : null;
              return Track(
                id: entry.id,
                title: entry.title,
                artist: entry.uploader ?? playlist!.uploader ?? 'Unknown Artist',
                album: playlist!.title,
                webUrl: entry.url,
                duration: dur,
                artworkPath: entry.bestThumbnailUrl,
              );
            }).toList();
            await YtmSearchService.instance
                .cachePlaylistTracks(effectiveId, tracks);
          }

          playlistInfo = SearchPlaylistInfo(
            id: effectiveId,
            title: playlist.title,
            author: playlist.uploader,
            thumbnailUrl: playlist.entries.isNotEmpty
                ? playlist.entries.first.bestThumbnailUrl
                : null,
            trackCount: playlist.entries.length,
          );
          YtmSearchService.instance
              .cachePlaylistInfo(effectiveId, playlistInfo);
        } else {
          playlistInfo = SearchPlaylistInfo(
            id: effectiveId,
            title: 'YouTube Playlist',
            trackCount: 0,
          );
        }

        if (mounted) {
          _searchController.clear();
          setState(() {
            _isLoading = false;
            _isFetchingLink = false;
            _pastedVideoMetadata = null;
            _pastedUrl = null;
          });

          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => SearchPlaylistDetailScreen(
                playlist: playlistInfo,
              ),
            ),
          );

          if (mounted) {
            _searchController.clear();
            setState(() {
              _isLoading = false;
              _isFetchingLink = false;
              _pastedVideoMetadata = null;
              _pastedUrl = null;
              _songResults = [];
              _playlistResults = [];
            });
          }
        }
        return;
      }

      final meta =
          await AndroidDownloaderService.instance.fetchMetadata(queryUrl);
      if (mounted) {
        setState(() {
          _pastedVideoMetadata = meta;
          _pastedUrl = queryUrl;
          _isLoading = false;
          _isFetchingLink = false;
        });
        if (meta == null) {
          UiFeedbackHelper.showErrorToast(
            context,
            'Could not load media details for link.',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _isFetchingLink = false;
        });
        UiFeedbackHelper.showErrorToast(context, 'Error processing link: $e');
      }
    }
  }

  Future<void> _handlePasteFromClipboard() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isNotEmpty) {
        _searchController.text = text;
        _performSearch(text);
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Clipboard is empty. Copy a YouTube link first.'),
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
    } catch (_) {}
  }

  Future<void> _downloadPastedVideo() async {
    final meta = _pastedVideoMetadata;
    if (meta == null) return;

    HapticFeedback.lightImpact();
    UiFeedbackHelper.showSuccessToast(
      context,
      'Downloading "${meta.title}" in background...',
    );

    final videoUrl =
        _pastedUrl ?? 'https://www.youtube.com/watch?v=${meta.id}';

    if (_selectedFormat == DownloadFormat.mp3) {
      final track = Track(
        id: meta.id.isNotEmpty ? meta.id : videoUrl,
        title: meta.title,
        artist: meta.uploader ?? 'YouTube',
        webUrl: videoUrl,
        duration: meta.durationSeconds > 0
            ? Duration(seconds: meta.durationSeconds)
            : null,
        artworkPath: meta.thumbnailUrl,
      );
      await MusicDownloadManager.instance.downloadTrack(track, autoPlay: true);
    } else {
      final destDir = await SettingsService.instance
          .resolveDownloadDirectoryForFormat(format: DownloadFormat.mp4);
      AndroidDownloaderService.instance.download(
        url: videoUrl,
        format: DownloadFormat.mp4,
        videoQuality: _selectedVideoQuality,
        destinationDirectory: destDir,
      ).listen(null);
    }

    if (mounted) {
      _searchController.clear();
      setState(() {
        _pastedVideoMetadata = null;
        _pastedUrl = null;
      });
    }
  }

  Future<void> _performSearch(String query) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) {
      setState(() {
        _songResults = [];
        _playlistResults = [];
        _pastedVideoMetadata = null;
        _isLoading = false;
        _isFetchingLink = false;
      });
      return;
    }

    if (_isValidUrl(cleanQuery)) {
      await _handleUrlInput(cleanQuery);
      return;
    }

    _saveRecentSearch(cleanQuery);

    setState(() {
      _isLoading = true;
      _pastedVideoMetadata = null;
    });

    if (_currentFilter == SearchFilter.songs) {
      final results = await YtmSearchService.instance.searchTracks(cleanQuery);
      if (mounted) {
        setState(() {
          _songResults = results;
          _isLoading = false;
        });
      }
    } else {
      final results =
          await YtmSearchService.instance.searchPlaylists(cleanQuery);
      if (mounted) {
        setState(() {
          _playlistResults = results;
          _isLoading = false;
        });
      }
    }
  }

  /// Checks if a search track is already downloaded locally
  Track? _findLocalTrack(Track track) {
    // 1. Check in scanned music tracks
    for (final local in MusicScannerService.instance.tracks) {
      if (local.filePath == null || local.filePath!.isEmpty) continue;
      if (local.webUrl != null &&
          track.webUrl != null &&
          local.webUrl!.trim() == track.webUrl!.trim()) {
        return local;
      }
      if (local.id == track.id ||
          local.title.trim().toLowerCase() ==
              track.title.trim().toLowerCase()) {
        if (File(local.filePath!).existsSync()) {
          return local;
        }
      }
    }
    return null;
  }

  /// Always download and play: if already downloaded, plays immediately.
  /// If not, downloads with UI feedback and auto-plays as soon as finished.
  Future<void> _handleSongTap(Track track) async {
    final localTrack = _findLocalTrack(track);
    if (localTrack != null && localTrack.isLocal) {
      HapticFeedback.lightImpact();
      final player = AudioPlayerService.instance;
      if (player.currentTrack?.id == localTrack.id) {
        if (player.isPlaying) {
          await player.pause();
        } else {
          await player.play();
        }
        return;
      }

      await player.playTrack(
        localTrack,
        queue: [localTrack],
      );

      // Concurrently fetch musically related radio tracks
      final videoId = track.id;
      try {
        final related =
            await YtmSearchService.instance.getRelatedTracks(videoId);
        if (mounted &&
            player.currentTrack?.id == localTrack.id &&
            related.isNotEmpty) {
          player.setUpcomingQueue(related.take(20).toList());
        }
      } catch (_) {}
      return;
    }

    // If already downloading, let the user know
    if (MusicDownloadManager.instance.isDownloading(track.id)) {
      final pct = MusicDownloadManager.instance.getPercentage(track.id);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Downloading "${track.title}" ($pct)...'),
          duration: const Duration(seconds: 1),
        ),
      );
      return;
    }

    // Not local -> stream immediately
    await _streamTrack(track);
  }

  Future<void> _downloadAndPlayTrack(Track track) async {
    HapticFeedback.lightImpact();
    UiFeedbackHelper.showSuccessToast(
      context,
      'Downloading "${track.title}" in background...',
    );
    await MusicDownloadManager.instance.downloadTrack(
      track,
      autoPlay: true,
    );
  }

  /// Streams a track instantly via HTTP — no download, no waiting.
  /// Starts playing immediately with only this track, and concurrently queues
  /// genuine musically related radio tracks (Up Next) instead of unrelated search results.
  Future<void> _streamTrack(Track track) async {
    HapticFeedback.lightImpact();
    final player = AudioPlayerService.instance;

    // If already playing this track, toggle play/pause
    if (player.currentTrack?.id == track.id) {
      if (player.isPlaying) {
        await player.pause();
      } else {
        await player.play();
      }
      return;
    }

    // 1. Start streaming this track immediately (do NOT dump unrelated search results into queue)
    await player.streamTrack(
      track,
      queue: [track],
    );

    // 2. Fetch genuine musically related radio tracks in the background
    final videoId = track.id;
    try {
      final related = await YtmSearchService.instance.getRelatedTracks(videoId);
      if (mounted &&
          player.currentTrack?.id == videoId &&
          related.isNotEmpty) {
        player.setUpcomingQueue(related.take(20).toList());
      }
    } catch (e) {
      debugPrint('SearchScreen: Error fetching related radio tracks: $e');
    }
  }

  /// Downloads all tracks in a playlist in background
  Future<void> _downloadPlaylist(SearchPlaylistInfo playlist) async {
    final playlistId = playlist.id;
    if (MusicDownloadManager.instance.isBatchActive &&
        MusicDownloadManager.instance.batchPlaylistName == playlist.title) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Playlist "${playlist.title}" is already downloading.'),
        ),
      );
      return;
    }

    try {
      UiFeedbackHelper.showSuccessToast(
        context,
        'Fetching tracks for "${playlist.title}"...',
      );

      final tracks =
          await YtmSearchService.instance.getPlaylistTracks(playlistId);
      if (tracks.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('No tracks found in playlist.')),
          );
        }
        return;
      }

      var effectiveTitle = playlist.title;
      if ((effectiveTitle.isEmpty || effectiveTitle == 'YouTube Playlist') &&
          tracks.isNotEmpty) {
        final albumTrack = tracks.firstWhere(
          (t) =>
              t.album != null &&
              t.album!.trim().isNotEmpty &&
              t.album != 'YouTube',
          orElse: () => Track(id: '', title: '', artist: ''),
        );
        if (albumTrack.album != null && albumTrack.album!.trim().isNotEmpty) {
          effectiveTitle = albumTrack.album!.trim();
        }
      }

      if (!mounted) return;
      UiFeedbackHelper.showSuccessToast(
        context,
        'Downloading ${tracks.length} tracks from "$effectiveTitle" in background...',
      );

      // Delegate batch download to background manager so navigating away never cancels it!
      MusicDownloadManager.instance.startBatchDownload(
        tracks: tracks,
        playlistName: effectiveTitle,
        playlistUrl: 'https://www.youtube.com/playlist?list=$playlistId',
        autoPlayFirst: true,
      );
    } catch (e) {
      if (mounted) {
        UiFeedbackHelper.showErrorToast(
          context,
          e.toString(),
          onRetry: () => _downloadPlaylist(playlist),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: TextField(
          controller: _searchController,
          autofocus: false,
          onChanged: _onSearchQueryChanged,
          decoration: InputDecoration(
            hintText: 'Search YouTube Music...',
            hintStyle: TextStyle(color: AppColors.textMuted),
            border: InputBorder.none,
            prefixIcon:
                Icon(Icons.search_rounded, color: AppColors.textSecondary),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_isLoading)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppColors.primary,
                      ),
                    ),
                  ),
                if (_searchController.text.isNotEmpty)
                  IconButton(
                    icon: Icon(Icons.clear_rounded,
                        color: AppColors.textSecondary, size: 20),
                    onPressed: () {
                      _debounceTimer?.cancel();
                      _searchController.clear();
                      setState(() {
                        _pastedVideoMetadata = null;
                        _songResults = [];
                        _playlistResults = [];
                        _isLoading = false;
                      });
                    },
                  )
                else
                  IconButton(
                    icon: Icon(Icons.content_paste_rounded,
                        color: AppColors.primary, size: 20),
                    tooltip: 'Paste Link',
                    onPressed: _handlePasteFromClipboard,
                  ),
              ],
            ),
          ),
          style: TextStyle(color: AppColors.textPrimary, fontSize: 16),
          onSubmitted: (val) {
            _debounceTimer?.cancel();
            _performSearch(val);
          },
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: LayoutBuilder(
              builder: (context, constraints) {
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minWidth: constraints.maxWidth),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildFilterChip('Songs', SearchFilter.songs),
                            const SizedBox(width: 8),
                            _buildFilterChip(
                                'Playlists & Albums', SearchFilter.playlists),
                          ],
                        ),
                        const SizedBox(width: 8),
                        _buildEngineStatusIndicator(),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          if (_pastedVideoMetadata != null) _buildPastedVideoCard(isDark),
          _buildActiveDownloadBanner(isDark),
          if (_searchController.text.isEmpty && _recentSearches.isNotEmpty)
            _buildRecentSearchesSection(),
          Expanded(
            child: _isLoading
                ? ShimmerLoading(
                    child: ListView.builder(
                      physics: const NeverScrollableScrollPhysics(),
                      padding: const EdgeInsets.only(bottom: 24),
                      itemCount: 7,
                      itemBuilder: (context, index) {
                        return _currentFilter == SearchFilter.songs
                            ? const TrackSkeletonTile()
                            : const PlaylistSkeletonCard();
                      },
                    ),
                  )
                : _isEmptyResults()
                    ? _buildEmptyStateView()
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 24),
                        itemCount: _currentFilter == SearchFilter.songs
                            ? _songResults.length
                            : _playlistResults.length,
                        itemBuilder: (context, index) {
                          if (_currentFilter == SearchFilter.songs) {
                            final track = _songResults[index];
                            return _buildSongTile(track);
                          } else {
                            final playlist = _playlistResults[index];
                            return _buildPlaylistTile(playlist);
                          }
                        },
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveDownloadBanner(bool isDark) {
    return ListenableBuilder(
      listenable: MusicDownloadManager.instance,
      builder: (context, _) {
        final manager = MusicDownloadManager.instance;
        if (!manager.hasActiveDownloads) return const SizedBox.shrink();

        final isBatch = manager.isBatchActive;
        final activeList = manager.activeDownloads.values.toList();
        final firstActive = activeList.isNotEmpty ? activeList.first : null;

        final title = isBatch
            ? 'Downloading: ${manager.batchPlaylistName ?? "Playlist"} (${manager.batchCompleted}/${manager.batchTotal})'
            : 'Downloading: ${firstActive?.title ?? "Song"}';
        final pct = isBatch
            ? '${(manager.batchCurrentProgress * 100).toInt()}%'
            : firstActive?.percentage ?? '';
        final progress = isBatch
            ? manager.batchCurrentProgress
            : firstActive?.progress ?? 0.0;

        return Container(
          margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF18181B) : const Color(0xFFF4F4F5),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: AppColors.primary.withValues(alpha: 0.35),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.cloud_download_rounded,
                    color: AppColors.primary,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (pct.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      pct,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primary,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: progress > 0 ? progress : null,
                  minHeight: 3,
                  backgroundColor: isDark ? Colors.white10 : Colors.black12,
                  valueColor: AlwaysStoppedAnimation<Color>(AppColors.primary),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRecentSearchesSection() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.history_rounded,
                  size: 16, color: AppColors.textSecondary),
              const SizedBox(width: 8),
              Text(
                'RECENT SEARCHES',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.8,
                  color: AppColors.textSecondary,
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: _clearRecentSearches,
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  'Clear',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _recentSearches.map((query) {
              return ActionChip(
                avatar: Icon(
                  Icons.north_west_rounded,
                  size: 14,
                  color: AppColors.textSecondary,
                ),
                label: Text(
                  query,
                  style: TextStyle(
                    fontSize: 13,
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                backgroundColor: AppColors.surfaceElevated,
                side: BorderSide(color: AppColors.surfaceBorder),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                onPressed: () {
                  _searchController.text = query;
                  _performSearch(query);
                },
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyStateView() {
    final query = _searchController.text.trim();
    if (_isFetchingLink || _pastedVideoMetadata != null || _isValidUrl(query)) {
      return const SizedBox.shrink();
    }

    if (query.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.search_off_rounded,
                size: 56,
                color: AppColors.surfaceBorder,
              ),
              const SizedBox(height: 16),
              Text(
                'No results found for "$query"',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Check your spelling or try searching for another song, artist, or playlist.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_recentSearches.isNotEmpty) {
      return const SizedBox.shrink();
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Image.asset(
              AppColors.logoFor(context),
              width: 64,
              height: 64,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => Icon(
                Icons.search_rounded,
                size: 56,
                color: AppColors.surfaceBorder,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Search & Stream or Download Music',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: AppColors.textPrimary,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '▶ Play to stream instantly • ⬇ Download to save for offline',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Or paste any YouTube video or playlist link',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                color: AppColors.textMuted,
              ),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _handlePasteFromClipboard,
              icon: const Icon(Icons.content_paste_rounded, size: 16),
              label: const Text('Paste Link from Clipboard'),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.primary,
                side: BorderSide(color: AppColors.primary.withValues(alpha: 0.5)),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPastedVideoCard(bool isDark) {
    final meta = _pastedVideoMetadata;
    if (meta == null) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: Container(
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF18181B) : const Color(0xFFF4F4F8),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: AppColors.primary.withValues(alpha: 0.4),
            width: 1.2,
          ),
        ),
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    width: 80,
                    height: 54,
                    color: isDark
                        ? const Color(0xFF27272A)
                        : const Color(0xFFE4E4E7),
                    child: meta.thumbnailUrl != null
                        ? Image.network(
                            meta.thumbnailUrl!,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Center(
                              child: Icon(Icons.music_note_rounded,
                                  color: AppColors.primary, size: 24),
                            ),
                          )
                        : Center(
                            child: Icon(Icons.music_note_rounded,
                                color: AppColors.primary, size: 24),
                          ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        meta.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${meta.uploader ?? "YouTube"} • ${meta.formattedDuration}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 18),
                  color: AppColors.textMuted,
                  tooltip: 'Dismiss',
                  onPressed: () => setState(() => _pastedVideoMetadata = null),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                SegmentedButton<DownloadFormat>(
                  segments: const [
                    ButtonSegment(
                      value: DownloadFormat.mp3,
                      label: Text('Audio (MP3)'),
                      icon: Icon(Icons.audiotrack_rounded, size: 16),
                    ),
                    ButtonSegment(
                      value: DownloadFormat.mp4,
                      label: Text('Video (MP4)'),
                      icon: Icon(Icons.videocam_rounded, size: 16),
                    ),
                  ],
                  selected: {_selectedFormat},
                  onSelectionChanged: (val) {
                    setState(() => _selectedFormat = val.first);
                  },
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
                const Spacer(),
                FilledButton.icon(
                  onPressed: _downloadPastedVideo,
                  icon: const Icon(Icons.download_rounded, size: 18),
                  label: const Text('Download'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: AppColors.onPrimary,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 8),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  bool _isEmptyResults() {
    return _currentFilter == SearchFilter.songs
        ? _songResults.isEmpty
        : _playlistResults.isEmpty;
  }

  Widget _buildFilterChip(String label, SearchFilter filter) {
    final isSelected = _currentFilter == filter;
    return ChoiceChip(
      label: Text(label),
      selected: isSelected,
      showCheckmark: false,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      onSelected: (selected) {
        if (selected && _currentFilter != filter) {
          setState(() => _currentFilter = filter);
          if (_searchController.text.isNotEmpty) {
            _performSearch(_searchController.text);
          }
        }
      },
      selectedColor: AppColors.primary,
      backgroundColor: AppColors.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: isSelected ? AppColors.primary : AppColors.surfaceBorder,
        ),
      ),
      labelStyle: TextStyle(
        color: isSelected ? AppColors.onPrimary : AppColors.textPrimary,
        fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
        fontSize: 13,
      ),
    );
  }

  Widget _buildEngineStatusIndicator() {
    return FutureBuilder<Map<String, String?>>(
      future: AndroidDownloaderService.instance.getBackendInfo(),
      builder: (context, snapshot) {
        final isReady = snapshot.data?['isAvailable'] == 'true';
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: isReady
                ? const Color(0xFF10B981).withValues(alpha: 0.12)
                : AppColors.surfaceElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isReady
                  ? const Color(0xFF10B981).withValues(alpha: 0.3)
                  : AppColors.surfaceBorder,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isReady
                      ? const Color(0xFF10B981)
                      : AppColors.textMuted,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                isReady ? 'Engine Ready' : 'yt-dlp',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: isReady
                      ? const Color(0xFF10B981)
                      : AppColors.textMuted,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSongTile(Track track) {
    final localTrack = _findLocalTrack(track);
    final isDownloaded = localTrack != null && localTrack.isLocal;
    final isDownloading = MusicDownloadManager.instance.isDownloading(track.id);
    final progress = MusicDownloadManager.instance.getProgress(track.id);
    final percentage = MusicDownloadManager.instance.getPercentage(track.id);

    final player = AudioPlayerService.instance;
    final isCurrent = player.currentTrack?.id == track.id ||
        (localTrack != null && player.currentTrack?.id == localTrack.id);
    final isPlayingThis = isCurrent && player.isPlaying;

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Stack(
        alignment: Alignment.center,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: track.hasArtwork
                ? Image.network(
                    track.artworkPath!,
                    width: 50,
                    height: 50,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => _buildFallbackArt(),
                  )
                : _buildFallbackArt(),
          ),
          if (isCurrent)
            Container(
              width: 50,
              height: 50,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Center(
                child: Icon(
                  isPlayingThis
                      ? Icons.graphic_eq_rounded
                      : Icons.pause_rounded,
                  color: AppColors.primary,
                  size: 22,
                ),
              ),
            ),
        ],
      ),
      title: Text(
        track.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: isCurrent ? AppColors.primary : AppColors.textPrimary,
          fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w600,
          fontSize: 15,
        ),
      ),
      subtitle: Row(
        children: [
          Expanded(
            child: Text(
              track.artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: isCurrent
                    ? AppColors.primary.withValues(alpha: 0.8)
                    : AppColors.textSecondary,
                fontSize: 13,
              ),
            ),
          ),
          if (isDownloading) ...[
            const SizedBox(width: 8),
            Text(
              percentage.isNotEmpty ? percentage : 'Downloading...',
              style: TextStyle(
                color: AppColors.primary,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ] else if (isDownloaded) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.green.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Text(
                'Downloaded',
                style: TextStyle(
                  color: Colors.green,
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            track.formattedDuration,
            style: TextStyle(color: AppColors.textMuted, fontSize: 12),
          ),
          const SizedBox(width: 4),
          if (isDownloading)
            SizedBox(
              width: 36,
              height: 36,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  CircularProgressIndicator(
                    value: progress > 0.0 ? progress : null,
                    strokeWidth: 2.5,
                    color: AppColors.primary,
                  ),
                  Icon(
                    Icons.downloading_rounded,
                    size: 16,
                    color: AppColors.primary,
                  ),
                ],
              ),
            )
          else if (isDownloaded) ...[
            IconButton(
              icon: Icon(
                isPlayingThis
                    ? Icons.pause_circle_filled_rounded
                    : Icons.play_circle_fill_rounded,
                color: AppColors.primary,
                size: 28,
              ),
              tooltip: isPlayingThis ? 'Pause' : 'Play',
              onPressed: () {
                if (isCurrent) {
                  if (isPlayingThis) {
                    player.pause();
                  } else {
                    player.play();
                  }
                } else {
                  _handleSongTap(track);
                }
              },
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            ),
          ] else ...[
            IconButton(
              icon: Icon(
                isPlayingThis
                    ? Icons.pause_circle_filled_rounded
                    : (isCurrent
                        ? Icons.play_circle_fill_rounded
                        : Icons.play_circle_outline_rounded),
                color: AppColors.primary,
                size: 26,
              ),
              tooltip: isPlayingThis ? 'Pause' : 'Play (stream)',
              onPressed: () {
                if (isCurrent) {
                  if (isPlayingThis) {
                    player.pause();
                  } else {
                    player.play();
                  }
                } else {
                  _streamTrack(track);
                }
              },
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            ),
            IconButton(
              icon: Icon(
                Icons.download_rounded,
                color: AppColors.textSecondary,
                size: 22,
              ),
              tooltip: 'Download',
              onPressed: () => _downloadAndPlayTrack(track),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            ),
          ],
        ],
      ),
      onTap: () {
        if (isCurrent) {
          if (isPlayingThis) {
            player.pause();
          } else {
            player.play();
          }
        } else if (isDownloaded) {
          _handleSongTap(track);
        } else {
          _streamTrack(track);
        }
      },
    );
  }

  void _openPlaylistDetail(SearchPlaylistInfo playlist) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SearchPlaylistDetailScreen(playlist: playlist),
      ),
    );
  }

  Widget _buildPlaylistTile(SearchPlaylistInfo playlist) {
    final isDownloading = MusicDownloadManager.instance.isBatchActive &&
        MusicDownloadManager.instance.batchPlaylistName == playlist.title;
    final progressStatus = isDownloading
        ? '${MusicDownloadManager.instance.batchCompleted}/${MusicDownloadManager.instance.batchTotal} tracks (${(MusicDownloadManager.instance.batchCurrentProgress * 100).toInt()}%)'
        : null;

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: playlist.thumbnailUrl != null
            ? Image.network(
                playlist.thumbnailUrl!,
                width: 50,
                height: 50,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => _buildFallbackArt(),
              )
            : _buildFallbackArt(),
      ),
      title: Text(
        playlist.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: AppColors.textPrimary,
          fontWeight: FontWeight.w600,
          fontSize: 15,
        ),
      ),
      subtitle: Text(
        isDownloading && progressStatus != null
            ? progressStatus
            : playlist.subtitle,
        style: TextStyle(
          color: isDownloading ? AppColors.primary : AppColors.textSecondary,
          fontSize: 13,
          fontWeight: isDownloading ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
      trailing: isDownloading
          ? SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: AppColors.primary,
              ),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: Icon(
                    Icons.download_for_offline_rounded,
                    color: AppColors.primary,
                    size: 24,
                  ),
                  tooltip: 'Quick Download All',
                  onPressed: () => _downloadPlaylist(playlist),
                ),
                IconButton(
                  icon: Icon(
                    Icons.arrow_forward_ios_rounded,
                    color: AppColors.textSecondary,
                    size: 16,
                  ),
                  tooltip: 'View Tracks & Select',
                  onPressed: () => _openPlaylistDetail(playlist),
                ),
              ],
            ),
      onTap: () => _openPlaylistDetail(playlist),
    );
  }

  Widget _buildFallbackArt() {
    return Container(
      width: 50,
      height: 50,
      color: AppColors.surfaceElevated,
      child: Icon(
        Icons.music_note_rounded,
        color: AppColors.textSecondary,
        size: 24,
      ),
    );
  }
}
