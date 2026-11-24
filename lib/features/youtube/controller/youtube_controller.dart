import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:infinite_scroll_pagination/infinite_scroll_pagination.dart';
import 'package:musicplayer/features/library/controller/library_controller.dart';
import 'package:musicplayer/features/youtube/data/download_queue.dart';
import 'package:musicplayer/features/youtube/data/download_task.dart';
import 'package:musicplayer/features/youtube/data/audio_converter.dart';
import 'package:musicplayer/features/youtube/data/audio_downloader.dart';
import 'package:musicplayer/features/youtube/data/thumbnail_service.dart';
import 'package:musicplayer/features/youtube/data/youtube_manifest_service.dart';
import 'package:musicplayer/features/youtube/data/youtube_stream_client.dart';
import 'package:musicplayer/core/services/notification_manager.dart';
import 'package:musicplayer/core/utils/utils.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:logging/logging.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import 'package:shared_preferences/shared_preferences.dart';

class YoutubeController extends GetxController {
  final _log = Logger('YoutubeController');
  final c = Get.find<LibraryController>();
  var notificationManager = NotificationManager();
  final _audioDownloader = AudioDownloader();
  final _audioConverter = AudioConverter();
  final _thumbnailService = ThumbnailService();
  final _manifestService = YoutubeManifestService();

  var loading = false.obs;
  var searchController = TextEditingController().obs;
  final saveDownloadPath = Rxn<String>();
  final yt = YoutubeExplode(httpClient: AndroidStreamHttpClient());
  final downloadQueue = DownloadQueue();
  final videos = Rxn<VideoSearchList>();
  late SharedPreferences prefs;

  late final PagingController<int, Video> pagingController;

  @override
  void onInit() async {
    super.onInit();
    prefs = await SharedPreferences.getInstance();
    saveDownloadPath.value = prefs.getString('downloadPath');

    pagingController = PagingController<int, Video>(
        getNextPageKey: (PagingState<int, Video> state) =>
            state.lastPageIsEmpty ? null : state.nextIntPageKey,
        fetchPage: (int pageKey) async {
          final currentVideos = videos.value;
          if (currentVideos == null) {
            return Future.value([]);
          }
          final nextPage = await currentVideos.nextPage();
          if (nextPage == null) {
            return Future.value([]);
          }
          return nextPage.toList();
        });
  }

  Future<void> getSearchResults() async {
    searchController.refresh();
    String? search;
    if (searchController.value.text.isEmpty) {
      search = c.musicList.first.title;
    }
    final result = await yt.search(search ?? searchController.value.text,
        filter: SortFilters.relevance);
    videos.value = result;
    videos.refresh();
    pagingController.refresh();
  }

  Future<void> addVideoToQuee(Video myVideo) async {
    if (saveDownloadPath.value == null) {
      final picked = await pickSavePath();
      if (picked == null) return;
    }

    final activeStatuses = {
      DownloadStatus.queued,
      DownloadStatus.downloading,
      DownloadStatus.converting,
    };
    final existing = downloadQueue.byVideoId(myVideo.id.toString());
    if (existing != null && activeStatuses.contains(existing.status)) return;

    final task = DownloadTask(
      videoId: myVideo.id.toString(),
      title: myVideo.title,
      thumbnailUrl: myVideo.thumbnails.mediumResUrl,
    );
    downloadQueue.addTask(
      task,
      () => downloadVideo(myVideo, task: task),
    );
  }

  Future<void> downloadVideo(Video myVideo, {DownloadTask? task}) async {
    final videoId = myVideo.id.toString();
    final currentNotificationId =
        NotificationManager.notificationIdForVideo(videoId);
    bool isTaskCancelled() => task != null
        ? task.cancelToken.isCancelled
        : downloadQueue.isCancelled(videoId);
    final cancelSignal = task?.cancelToken.onCancel;
    bool ownsNotification() =>
        task == null || identical(downloadQueue.byVideoId(videoId), task);

    try {
      if (isTaskCancelled()) {
        throw const DownloadCancelledException();
      }
      downloadQueue.setStatus(videoId, DownloadStatus.downloading, task: task);
      notificationManager.showDownloadProgress(
        notificationId: currentNotificationId,
        videoId: videoId,
        videoTitle: myVideo.title,
        progress: 0,
        stageLabel: 'Fetching stream data…',
      );

      final manifest = await yt.videos.streamsClient.getManifest(myVideo.id);
      if (isTaskCancelled()) {
        throw const DownloadCancelledException();
      }
      final candidates = _manifestService.selectAudioSources(manifest);
      final sourceFile = await _audioDownloader.downloadFirstAvailable(
        candidates,
        (streamInfo) => yt.videos.streamsClient.get(streamInfo),
        saveDownloadPath.value!,
        myVideo.title,
        isCancelled: isTaskCancelled,
        cancelSignal: cancelSignal,
        onProgress: (downloadedBytes, totalBytes) {
          final progress = totalBytes > 0
              ? ((downloadedBytes / totalBytes) * 100).clamp(0, 100).toInt()
              : 0;
          _log.fine(
              "Download progress: $downloadedBytes of $totalBytes bytes ($progress%)");
          downloadQueue.updateProgress(
            videoId,
            task: task,
            percent: progress,
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
          );
          notificationManager.showDownloadProgress(
            notificationId: currentNotificationId,
            videoId: videoId,
            videoTitle: myVideo.title,
            progress: progress,
            downloadedBytes: downloadedBytes,
            totalBytes: totalBytes,
            thumbnailUrl: myVideo.thumbnails.mediumResUrl,
          );
        },
      );

      downloadQueue.setStatus(videoId, DownloadStatus.converting, task: task);
      notificationManager.showConverting(
        notificationId: currentNotificationId,
        videoId: videoId,
        videoTitle: myVideo.title,
        thumbnailUrl: myVideo.thumbnails.mediumResUrl,
      );
      final coverPath = await _thumbnailService.saveThumbnail(myVideo);
      final coverFile = coverPath != null ? File(coverPath) : null;

      final previousPath = prefs.getString(_downloadedPathKey(videoId));
      final File mp3File;
      try {
        mp3File = await _audioConverter.convertToMp3(
          sourceFile,
          myVideo.title,
          saveDownloadPath.value!,
          duration: myVideo.duration,
          coverFile: coverFile,
          artist: myVideo.author,
          year: myVideo.publishDate?.year,
          album:
              myVideo.musicData.isNotEmpty ? myVideo.musicData[0].album : null,
          replacePath: previousPath,
          isCancelled: isTaskCancelled,
          onProgress: (percent) {
            notificationManager.showConverting(
              notificationId: currentNotificationId,
              videoId: videoId,
              videoTitle: myVideo.title,
              percent: percent,
              thumbnailUrl: myVideo.thumbnails.mediumResUrl,
            );
          },
        );
      } finally {
        if (coverFile != null) {
          try {
            if (await coverFile.exists()) {
              await coverFile.delete();
            }
          } catch (_) {}
        }
      }

      if (isTaskCancelled()) {
        throw const DownloadCancelledException();
      }

      if (previousPath != null && previousPath != mp3File.path) {
        final previousFile = File(previousPath);
        if (await previousFile.exists()) {
          await previousFile.delete();
        }
        await Utils.androidScanMediaTrigger(previousPath);
      }
      await prefs.setString(_downloadedPathKey(videoId), mp3File.path);

      await Utils.androidScanMediaTrigger(mp3File.path);

      await c.addNewSong();

      downloadQueue.setStatus(videoId, DownloadStatus.completed, task: task);
      notificationManager.showDownloadFinished(
        notificationId: currentNotificationId,
        videoId: videoId,
        videoTitle: myVideo.title,
        totalBytes: await mp3File.length(),
        thumbnailUrl: myVideo.thumbnails.mediumResUrl,
      );
    } on DownloadCancelledException {
      downloadQueue.setStatus(videoId, DownloadStatus.cancelled, task: task);
      if (ownsNotification()) {
        await notificationManager.dismissDownload(currentNotificationId);
      }
    } catch (e) {
      if (isTaskCancelled()) {
        downloadQueue.setStatus(videoId, DownloadStatus.cancelled, task: task);
        if (ownsNotification()) {
          await notificationManager.dismissDownload(currentNotificationId);
        }
        return;
      }
      downloadQueue.setStatus(videoId, DownloadStatus.failed, task: task);
      if (ownsNotification()) {
        notificationManager.showDownloadFailed(
          notificationId: currentNotificationId,
          videoId: videoId,
          videoTitle: myVideo.title,
          error: e.toString(),
          thumbnailUrl: myVideo.thumbnails.mediumResUrl,
        );
      }
    }
  }

  String _downloadedPathKey(String videoId) => 'downloaded_path_$videoId';

  void setSavePath(String? newValue) async {
    if (newValue == null) return;
    saveDownloadPath.value = newValue;
    await prefs.setString('downloadPath', newValue);

    debugPrint(newValue);
    Permission.manageExternalStorage.status
        .then((value) => _log.fine('Storage permission status: $value'));
  }

  /// Opens the system folder picker, persists the choice and returns it.
  /// Returns null when the user cancels, so callers can abort the download.
  Future<String?> pickSavePath() async {
    final downloadPath = await FilePicker.getDirectoryPath();
    setSavePath(downloadPath);
    return downloadPath;
  }

  @override
  void onClose() {
    _audioDownloader.close();
    yt.close();
    super.onClose();
  }
}
