/// 视频条目的「本机原始文件」判据与删除（删除确认框「同时删除本地文件」的落地）。
///
/// 纯函数部分零 IO，供弹窗决定要不要摆勾选框；[deleteLocalVideoFiles] 是唯一动
/// 磁盘的入口，只删**文件**、绝不递归删目录，且仍被其它库行引用的路径一律保留。
///
/// 「本机原始文件」= 视频本体（`videoPath` + 播放列表各集）**加上跟着它走的
/// sidecar 外挂字幕**（[localVideoSidecarSubtitleCandidates]，BUG-2565）。字幕
/// 之所以要按磁盘实况扫而不能只看 DB：`subtitleSource` 只记当前选中那一条，同一
/// 集旁边往往还躺着别的语言/格式版本，只删选中那条等于留一地孤儿。
///
/// 文本路径归一一律走 [platformPathKey]（绝对化 + Windows 折大小写），**不用**
/// `normalizeVideoPath`：后者不绝对化也不折大小写，Windows 上 `D:\a\b.mkv` 与
/// `d:\a\b.mkv` 会被判成两个文件，「仍被引用」的护栏就会漏命中、把用户还在用的
/// 文件删掉。`normalizeVideoPath` 的语义已固化进 `externalVideoBookUid` 派生的
/// uid，不能改，也不该被借来当删除判据。在此基础上，删除护栏由
/// [LocalFileReferenceGuard] 统一加上真实物理路径解析（展开目录链接 / 符号链接 /
/// 映射盘 / UNC）以及断开引用的名字键保守命中（BUG-6384 / BUG-6403）。
library;

import 'dart:io';

import 'package:fushi_core/fushi_core.dart'
    show
        copyFileToDisk,
        LocalFileDeleteReport,
        ManagedArea,
        PathIdentityKind,
        ResolvedPathIdentity,
        RootedPath,
        StorageRootId,
        StoredPath,
        kInboxImportsArea,
        kPickedVideoCopiesArea,
        StoredPathElement,
        StoredPlaylistEntry,
        StoredSubtitleFile,
        StoredSubtitleSource,
        VideoBookRow,
        VideoPlaybackSettingsRow,
        WriteResidueKind,
        deleteLocalFiles,
        deleteWriteResidue,
        platformPathKey,
        rootRegistry;
import 'package:path/path.dart' as p;

import 'package:fushi_engine/media/media_extensions.dart' show kVideoExtensions;
import 'package:fushi_engine/media/video/bluray/bluray_source.dart'
    show blurayDiscRootForPlaylistPath, isBlurayPlaylistPath;
import 'package:fushi_engine/media/video/disc/disc_streams.dart'
    show
        DiscUnit,
        candidateDiscUnitNameKeys,
        candidateMediaFileNameKeys,
        discUnitForMemberPath,
        discUnitForStreamFilePath,
        discUnitKey,
        resolveDiscUnitRealKey,
        unresolvedDiscUnitNameKeys,
        unresolvedMediaFileNameKeys;
import 'package:fushi_engine/media/video/dvd/dvd_angle.dart'
    show dvdTitleAnglePath, parseDvdTitleAnglePath;
import 'package:fushi_engine/media/video/dvd/dvd_disc.dart' show isDvdTitlePath;
import 'package:fushi_engine/media/video/dvd/dvd_title_path.dart'
    show dvdDiscRootForTitlePath, dvdTitleNumberForPath, dvdTitlePath;
import 'package:fushi_engine/foundation/engine_paths.dart' show enginePaths;
import 'package:fushi_engine/foundation/storage_area.dart'
    show EngineStorageArea;
import 'package:fushi_engine/storage/real_path_resolver.dart'
    show RealPathResolver;
import 'package:fushi_engine/sync/ttu_filename.dart' show sanitizeTtuFilename;
import 'package:fushi_engine/media/video/video_sidecar.dart'
    show listSidecarSubtitles;

/// 删除本机原件的前后挂钩，由上层（`video_library_delete.dart`）接线。
///
/// 分成前后两步不是为了对称，而是顺序本身就是正确性的一部分：**先让引用方放手，
/// 再销毁实体**。还在做种的文件必须先在下载后端标 skip，文件才可以消失；反过来
/// 做，中间任何一次种子校验都会撞上「文件缺失」把整个种子停掉，别的集跟着断。
class LocalVideoFileDeleteHooks {
  const LocalVideoFileDeleteHooks({this.beforeDelete, this.afterDelete});

  /// 磁盘删除**之前**，入参是护栏过滤后真正要删的候选路径。
  final Future<void> Function(List<String> candidates)? beforeDelete;

  /// 磁盘删除**之后**，入参是逐条删除结果（含失败）。
  final Future<void> Function(LocalFileDeleteReport report)? afterDelete;
}

/// 纯函数：[path] 是不是一条可以拿去 `File(path).delete()` 的本机**绝对**路径。
///
/// 两条判据：
/// - 不能是带 scheme 的 URI：远端互联直传、WebDAV、Jellyfin 的 `videoPath` 都是
///   `http(s)://…`，磁盘上没有文件可删。scheme 长度 ≤1 视为盘符（`D:\…` 解析出
///   的 scheme 是 `d`），不算 URI；
/// - 必须绝对：`File('relative/ep01.mkv').delete()` 按**进程当前工作目录**解析，
///   删掉哪个文件取决于 app 启动时的 cwd。删除路径上不接受这种不确定性。
bool isLocalVideoFilePath(String path) {
  final String trimmed = path.trim();
  if (trimmed.isEmpty) return false;
  final Uri? uri = Uri.tryParse(trimmed);
  if (uri != null && uri.scheme.length > 1) return false;
  return p.isAbsolute(trimmed);
}

/// `remote_videos` 下第三方视频扩展源的下载子目录名。落在这里的文件是从扩展源下载的，
/// 不是配对设备上那一份的副本（见 [isDownloadedPeerVideoCopy]）。
const String kAnimeSourceDownloadsDirName = 'anime_sources';

/// 纯函数：[row] 是不是**从远端下载到本机的副本**——它引用的每一个文件都落在 app 自己的
/// 受管下载区 [EngineStorageArea.remoteVideos] 里（BUG-6294）。
///
/// 判据是落盘事实，不是 id：`bookUid` 只由文件名派生（`singleVideoBookUid`），两台设备各自
/// 导入同名文件（或同一个 NAS 目录）得到同一个 id，「id 在对端清单里」推不出「本机这份是
/// 下载来的」。凡是要把一行当副本删掉文件的入口都必须先过这里。
///
/// 任何一个文件在别处（用户自己的来源目录、外部路径、流地址、读不出的路径）就不是副本，
/// 宁可少给入口也不碰用户的原件。
bool isDownloadedPeerVideoCopy(VideoBookRow row) {
  final StoredPath? primary = row.videoPath;
  if (primary == null || !_isPeerDownloadPath(primary)) return false;
  return (row.playlistJson ?? const <StoredPlaylistEntry>[]).every(
    (StoredPlaylistEntry entry) => _isPeerDownloadPath(entry.path),
  );
}

bool _isPeerDownloadPath(StoredPathElement path) {
  if (path is! RootedPath) return false;
  const EngineStorageArea area = EngineStorageArea.remoteVideos;
  // `androidAltDocuments`（Android 落选的书库候选根）与 `documents` 同布局。
  if (path.root != area.root &&
      path.root != StorageRootId.androidAltDocuments) {
    return false;
  }
  return p.posix.isWithin(area.relativePath, path.rel) &&
      !p.posix.isWithin(
        p.posix.join(area.relativePath, kAnimeSourceDownloadsDirName),
        path.rel,
      );
}

/// 播放列表（`playlistJson`）各集在本机的路径，下标即集号；没有播放列表 → 空表。读不出
/// 或本机解析不了的那一集是空串（[RootRegistry.localPathsOrEmpty]），按「文件不在」处理。
List<String> playlistEntryPaths(List<StoredPlaylistEntry>? playlistJson) =>
    rootRegistry.localPathsOrEmpty(<StoredPathElement>[
      for (final StoredPlaylistEntry entry
          in playlistJson ?? const <StoredPlaylistEntry>[])
        entry.path,
    ]);

/// 纯函数：视频行第 [episodeIndex] 集的文件路径（host 按集反查文件的唯一判据：播放
/// 端点、按集字幕、字幕任务共用）。下标从 0 起，与 `?episode=` 同口径：
/// - 负数 → null；
/// - 第 0 集，或这一行没有播放列表 → [videoPath]（空串 → null）；
/// - 其余取 [playlistEntryPaths] 的第 [episodeIndex] 项，越界 / 空路径 → null。
///
/// 路径只来自这一行自己的库数据，不接受外部传入的路径。
String? videoBookEpisodePath({
  required String videoPath,
  List<StoredPlaylistEntry>? playlistJson,
  required int episodeIndex,
}) {
  if (episodeIndex < 0) return null;
  if (episodeIndex == 0) return videoPath.isEmpty ? null : videoPath;
  final List<String> entries = playlistEntryPaths(playlistJson);
  if (episodeIndex >= entries.length) return null;
  final String path = entries[episodeIndex];
  return path.isEmpty ? null : path;
}

/// 纯函数：与视频行成员路径 [videoPath] 同一张原盘上的另一条 title（[discTitle]，
/// 相对盘根、`/` 分隔）的成员路径。host 按（盘, title）定位远端原盘会话里的 title
/// （菜单里的特典等库里没有行的、多角度 title 的某个角度、DVD title）的唯一判据：远端
/// 原盘会话的字幕任务 `discTitle` 与 `clipaudio?discTitle=` 共用。
///
/// - 蓝光行：恰好三段 `BDMV/PLAYLIST/<名>.mpls`（大小写不敏感），名字里不许有路径
///   分隔符、`..`；
/// - DVD 行（[videoPath] 是 `VIDEO_TS/TITLE_nn.dvdtitle`）：恰好两段
///   `VIDEO_TS/TITLE_nn.dvdtitle`（或角度成员路径 `VIDEO_TS/TITLE_nn.aK.dvdtitle`），
///   title 号 1～99，按 [dvdTitlePath] 在这一行的盘根上重拼、保留角度（规整写法，读媒体
///   经 `DvdFfmpegBackend` 按 title / 角度读）；
/// - [videoPath] 不是原盘成员（没有盘根）、两边格式不同 → null。
///
/// 路径只由这一行自己的盘根拼出，[discTitle] 走不出这张盘。
String? videoBookDiscTitlePath({
  required String videoPath,
  required String discTitle,
}) {
  if (isDvdTitlePath(videoPath)) {
    return _dvdDiscTitlePath(videoPath: videoPath, discTitle: discTitle);
  }
  if (!isBlurayPlaylistPath(videoPath)) return null;
  final String? root = blurayDiscRootForPlaylistPath(videoPath);
  if (root == null) return null;
  final List<String> parts = discTitle.split('/');
  if (parts.length != 3 ||
      parts[0].toUpperCase() != 'BDMV' ||
      parts[1].toUpperCase() != 'PLAYLIST') {
    return null;
  }
  final String name = parts[2];
  if (name.isEmpty ||
      name.contains(r'\') ||
      name.contains(':') ||
      name.startsWith('.') ||
      p.extension(name).toLowerCase() != '.mpls') {
    return null;
  }
  final String path = p.join(root, parts[0], parts[1], name);
  final String? back = blurayDiscRootForPlaylistPath(path);
  return back != null && p.equals(back, root) ? path : null;
}

/// [videoBookDiscTitlePath] 的 DVD 分支。
String? _dvdDiscTitlePath({
  required String videoPath,
  required String discTitle,
}) {
  final String? root = dvdDiscRootForTitlePath(videoPath);
  if (root == null) return null;
  final List<String> parts = discTitle.split('/');
  if (parts.length != 2 || parts[0].toUpperCase() != 'VIDEO_TS') return null;
  final String name = parts[1];
  if (name.contains(r'\') || name.contains(':')) return null;
  final int? number = dvdTitleNumberForPath(name);
  if (number == null) return null;
  // 多角度 title 的角度成员路径（`TITLE_03.a2.dvdtitle`，`dvd_angle.dart`）保留角度：
  // host 按会话里正在播的角度读。
  final int angle = parseDvdTitleAnglePath(name)?.angleIndex ?? 0;
  return dvdTitleAnglePath(dvdTitlePath(root, number), angle);
}

/// [path] 是不是账本独占的导入副本（收件箱批次 / 选择器副本）：不属于用户可单独删除 /
/// 整理的原件。尤其收件箱批次在最后一条引用释放前必须完整保留，不能先删子项改变目录时间。
bool isLedgerOwnedVideoCopy(String path) {
  if (!rootRegistry.isRegistered) return false;
  if (rootRegistry.toStored(path) case final RootedPath stored) {
    final String? area = rootRegistry.hostRoots.managedAreas
        .areaOf(stored.root, stored.rel)
        ?.id;
    return area == kInboxImportsArea || area == kPickedVideoCopiesArea;
  }
  return false;
}

/// 纯函数：这一行视频在本机拥有的原始文件候选（`videoPath` + 播放列表各集），只
/// 保留形如本地绝对路径的。空表 = 没有任何本地文件可删（远端流 / 相对 / 空路径）。
List<String> localVideoFileCandidates({
  required String videoPath,
  List<StoredPlaylistEntry>? playlistJson,
}) {
  final Set<String> seen = <String>{};
  final List<String> out = <String>[];
  for (final String raw in <String>[
    videoPath,
    ...playlistEntryPaths(playlistJson),
  ]) {
    if (!isLocalVideoFilePath(raw)) continue;
    if (isLedgerOwnedVideoCopy(raw)) continue;
    // 蓝光标题的 `videoPath` 是盘里的 `BDMV/PLAYLIST/*.mpls`。它是真实文件，但不是
    // 「这一条的原始文件」——它是盘结构的一部分，删掉它等于把盘拆坏（码流还在
    // `STREAM/` 下，盘却再也说不出该怎么播）。一张盘上多条标题还共用同一批码流，
    // 「删这条的文件」在 BD 上根本没有对应物，所以一条候选都不给：删除确认框据此
    // 连「同时删除本地文件」的勾选框都不会摆出来。
    if (isBlurayPlaylistPath(raw)) continue;
    // DVD 标题同理，而且它的成员路径是虚拟的（`VIDEO_TS/TITLE_nn.dvdtitle`），
    // 盘上没有这个文件可删；一张盘的各 title 共用 VTS 的 VOB。
    if (isDvdTitlePath(raw)) continue;
    if (seen.add(platformPathKey(raw))) out.add(raw.trim());
  }
  return out;
}

/// 纯函数：这一行有没有本机可删的原始文件——删除确认框据此决定摆不摆
/// 「同时删除本地文件」勾选框。
bool videoBookHasLocalFiles(VideoBookRow row) => localVideoFileCandidates(
  videoPath: rootRegistry.localPathOrEmpty(row.videoPath),
  playlistJson: row.playlistJson,
).isNotEmpty;

/// 纯函数：[rows] 引用的全部本地文件路径（按 [platformPathKey] 归一），用作删除
/// 护栏——出现在这个集合里的文件仍被库里某一行引用，绝不删。
///
/// 与 [localVideoFileCandidates] 分离（BUG-6403）：受管副本（`inbox_imports` /
/// `imported_videos`）虽不作为普通删除候选，但仍必须纳入幸存引用保护，避免另一行经
/// 区域外目录链接指向同一物理文件时越权删除账本托管文件。
Set<String> referencedLocalVideoPaths(Iterable<VideoBookRow> rows) => <String>{
  for (final VideoBookRow row in rows)
    for (final String raw in <String>[
      rootRegistry.localPathOrEmpty(row.videoPath),
      ...playlistEntryPaths(row.playlistJson),
    ])
      if (isLocalVideoFilePath(raw) &&
          !isBlurayPlaylistPath(raw) &&
          !isDvdTitlePath(raw))
        platformPathKey(raw),
};

/// 删除 [candidates] 中真实存在、且未被护栏挡住的文件；逐条结果原样回传，失败不吞。
///
/// 护栏走 [LocalFileReferenceGuard]（BUG-6384 / BUG-6403）：除 [stillReferenced] 的
/// 文本路径归一（[platformPathKey]）外，还会解析真实物理位置（展开目录链接 / 符号链接
/// / 映射盘 / UNC），并对解析不了的在库引用按名字保守护住。调用方已经建好护栏时传入
/// [referenceGuard] 复用缓存，避免重复问盘；若同时额外传入未包含在
/// [referenceGuard.textKeys] 中的 [stillReferenced]，也会复用同一解析器做真实路径护栏。
///
/// 只删 `File`（含符号链接），目录一律跳过——`videoPath` 不该是目录，真遇到也绝不
/// 递归删。单个失败（Windows 句柄占用等）不翻转其它文件的结果。
///
/// [onCandidateDone] 每处理完一个候选回调一次（入参是已处理的候选数，含被护栏挡下
/// 的），给删除进度用。[clearReadOnly] 见 [deleteLocalFiles]。
Future<LocalFileDeleteReport> deleteLocalVideoFiles({
  required Iterable<String> candidates,
  required Set<String> stillReferenced,
  LocalFileReferenceGuard? referenceGuard,
  void Function(int done)? onCandidateDone,
  bool clearReadOnly = false,
}) async {
  final List<String> all = candidates.toList(growable: false);
  if (all.isEmpty) return const LocalFileDeleteReport();
  final LocalFileReferenceGuard guard =
      referenceGuard ??
      await LocalFileReferenceGuard.fromPaths(stillReferenced);
  final Set<String> extraRefs = referenceGuard == null
      ? const <String>{}
      : <String>{
          for (final String path in stillReferenced)
            if (path.trim().isNotEmpty &&
                !referenceGuard.textKeys.contains(platformPathKey(path)))
              path,
        };
  List<String> deletable = await guard.filterDeletable(all);
  if (extraRefs.isNotEmpty && deletable.isNotEmpty) {
    final LocalFileReferenceGuard extraGuard =
        await LocalFileReferenceGuard.fromPaths(
          extraRefs,
          resolver: guard.resolver,
        );
    deletable = await extraGuard.filterDeletable(deletable);
  }
  final int skipped = all.length - deletable.length;
  if (skipped > 0) onCandidateDone?.call(skipped);
  return deleteLocalFiles(
    deletable,
    clearReadOnly: clearReadOnly,
    onPathDone: onCandidateDone == null
        ? null
        : (int done) => onCandidateDone(skipped + done),
  );
}

/// 是否还有同主干、同样能自动匹配这批外挂的邻居。字幕匹配忽略大小写，
/// 文件身份则按平台比较。删除看整批，整理按逐个文件的迁移单元判断。
bool hasOtherSidecarOwner({
  required String videoFileName,
  required List<String> dirFileNames,
  required bool Function(String name) included,
}) {
  final String stem = p.basenameWithoutExtension(videoFileName).toLowerCase();
  return dirFileNames.any(
    (String name) =>
        kVideoExtensions.contains(p.extension(name).toLowerCase()) &&
        p.basenameWithoutExtension(name).toLowerCase() == stem &&
        !included(name),
  );
}

/// 纯函数：从同目录文件名清单 [dirFileNames] 里挑出**跟着 [videoFileName] 一起走**
/// 的 sidecar 外挂字幕文件名（原样返回，便于调用方拼回目录）。
///
/// 归属判据就是播放器列字幕的那一条 [listSidecarSubtitles]（`<stem>[.lang].srt|ass|
/// ssa|vtt`，大小写不敏感，「最长主干认领」）：`ep01.mkv` 与 `ep01.5.mkv` 并存时，
/// `ep01.5.srt` 按前缀匹配会同时命中两边（对 `ep01` 而言后缀 `.5.srt` 里的 `5` 正好
/// 长得像语言标记），它归 stem 更长的 `ep01.5.mkv`——播放 `ep01.mkv` 不会选它，删
/// `ep01.mkv` 也绝不顺手带走还在用的那一集的字幕。
///
/// 反过来，`ep01.5.mkv` 若也在同一批删除里，它自己的候选照样包含 `ep01.5.srt`，
/// 两者并集仍然完整——护栏只挡「实体还在的邻居」，不挡「一起赴死的同伴」。
List<String> sidecarSubtitlesForDeletedVideo({
  required String videoFileName,
  required List<String> dirFileNames,
  bool Function(String name)? alsoDeleted,
}) {
  final String stem = p.basenameWithoutExtension(videoFileName);
  if (stem.isEmpty ||
      hasOtherSidecarOwner(
        videoFileName: videoFileName,
        dirFileNames: dirFileNames,
        included: (String name) =>
            p.equals(name, videoFileName) || (alsoDeleted?.call(name) ?? false),
      )) {
    return const <String>[];
  }
  return listSidecarSubtitles(stem, dirFileNames);
}

/// [videoPaths]（**已过护栏、确定要删**的本机视频文件）各自同目录的 sidecar 外挂
/// 字幕绝对路径，去重后按输入顺序返回。每个目录只列一次。
///
/// 为什么字幕不能像 `videoPath` 那样从 DB 推导：`VideoBooks.subtitleSource` 只记
/// **当前选中**那一条（还可能是 `embedded:<n>` / `off:` / app 目录里的导入副本），
/// 而用户目录里同一集往往躺着好几条（`.ja.srt` + `.zh.ass` + 无语言标记的）。
/// 删了视频只删「当前选中那条」等于把其余的留成孤儿——所以这里按磁盘实况取。
///
/// app 自有目录里的字幕副本不归这里管：它们由受管文件账本回收（删行触发器释放引用，
/// 唯一回收器 `ManagedFileKeeper` 删），与本勾选框无关。
///
/// [onVideoDone] 每看完一个视频回调一次（入参是已看完的视频数），给删除进度用。
Future<List<String>> localVideoSidecarSubtitleCandidates(
  Iterable<String> videoPaths, {
  void Function(int done)? onVideoDone,
}) async {
  final Map<String, List<String>> dirFilesByKey = <String, List<String>>{};
  final Set<String> seen = <String>{};
  final List<String> out = <String>[];
  final List<String> batch = videoPaths.toList(growable: false);
  final Set<String> deleting = batch.map(platformPathKey).toSet();
  int done = 0;
  for (final String videoPath in batch) {
    final String dir = p.dirname(videoPath);
    final List<String> dirFileNames = dirFilesByKey[platformPathKey(dir)] ??=
        await _listFileNames(dir);
    if (dirFileNames.isNotEmpty) {
      for (final String name in sidecarSubtitlesForDeletedVideo(
        videoFileName: p.basename(videoPath),
        dirFileNames: dirFileNames,
        alsoDeleted: (String name) =>
            deleting.contains(platformPathKey(p.join(dir, name))),
      )) {
        final String full = p.normalize(p.join(dir, name));
        if (seen.add(platformPathKey(full))) out.add(full);
      }
    }
    onVideoDone?.call(++done);
  }
  return out;
}

/// 同目录里是否还有不在 [alsoDeleting] 中的幸存视频文件能自动匹配 [subtitlePath]
/// （与 [sidecarSubtitlesForDeletedVideo] 同一套 BUG-6075 共享字幕归属判据）。
///
/// 供库侧删文件后的下载任务整删对账复用：避免仓库层按共享字幕规则保下来的外挂字幕，在
/// 下游任务清理阶段被再次删掉；目录列举失败（权限 / 挂载抖动）时无法确认无人使用，保守
/// 返回 true 保留字幕（BUG-6403）。
Future<bool> isSidecarSubtitleClaimedByOtherVideo(
  String subtitlePath, {
  Set<String> alsoDeleting = const <String>{},
  Map<String, List<String>?>? dirFilesCache,
  Future<List<String>?> Function(String dir)? listDir,
}) async {
  final Future<List<String>?> Function(String dir) reader =
      listDir ?? _tryListFileNames;
  final String dir = p.dirname(subtitlePath);
  final String fileName = p.basename(subtitlePath);
  final List<String>? dirFileNames;
  if (dirFilesCache == null) {
    dirFileNames = await reader(dir);
  } else {
    final String dirKey = platformPathKey(dir);
    if (dirFilesCache.containsKey(dirKey)) {
      dirFileNames = dirFilesCache[dirKey];
    } else {
      dirFileNames = dirFilesCache[dirKey] = await reader(dir);
    }
  }
  if (dirFileNames == null) return true;
  if (dirFileNames.isEmpty) return false;
  for (final String name in dirFileNames) {
    if (!kVideoExtensions.contains(p.extension(name).toLowerCase())) continue;
    if (alsoDeleting.contains(platformPathKey(p.join(dir, name)))) continue;
    final String stem = p.basenameWithoutExtension(name);
    if (stem.isEmpty) continue;
    if (listSidecarSubtitles(
      stem,
      dirFileNames,
    ).any((String claimed) => p.equals(claimed, fileName))) {
      return true;
    }
  }
  return false;
}

/// 列出 [dir] 下的文件名（不跟随符号链接）；目录不存在返回空表，读取失败返回 null。
Future<List<String>?> _tryListFileNames(String dir) async {
  final Directory directory = Directory(dir);
  try {
    if (!await directory.exists()) return const <String>[];
    return <String>[
      await for (final FileSystemEntity entity in directory.list(
        followLinks: false,
      ))
        if (entity is File) p.basename(entity.path),
    ];
  } on FileSystemException {
    return null;
  }
}

/// 列出 [dir] 下的文件名（不跟随符号链接）；目录不存在 / 读不动一律空表——收集
/// 候选失败只该少删文件，不该让「视频行已删」这个既成事实翻车。
Future<List<String>> _listFileNames(String dir) async =>
    await _tryListFileNames(dir) ?? const <String>[];

/// 纯函数：[rows] 引用的、形如本机绝对路径的字幕文件（主字幕源 + [settings] 里这些行的
/// 副字幕源，按 [platformPathKey] 归一）。
///
/// 与 [referencedLocalVideoPaths] 并用作删除护栏：幸存行手动挂着的外挂字幕，哪怕
/// 正好躺在被删视频旁边、名字也对得上，也绝不能删。`embedded:<n>` / `off:` 两种
/// 非路径编码由 [isLocalVideoFilePath] 天然滤掉。
Set<String> referencedLocalSubtitlePaths(
  Iterable<VideoBookRow> rows,
  Map<String, VideoPlaybackSettingsRow> settings,
) => <String>{
  for (final VideoBookRow row in rows)
    for (final StoredSubtitleSource? source in <StoredSubtitleSource?>[
      row.subtitleSource,
      settings[row.bookUid]?.secondarySubtitle,
    ])
      if (source case StoredSubtitleFile(:final StoredPath path))
        if (rootRegistry.tryResolve(path) case final String local
            when isLocalVideoFilePath(local))
          platformPathKey(local.trim()),
};

/// 某一刻整个视频库对本机文件的引用：[library] 是全部行，[settings] 是它们的播放设置。
/// 行与护栏出自同一次读库，不会一个新一个旧。
class VideoLibraryFileReferences {
  const VideoLibraryFileReferences(this.library, this.settings);

  final List<VideoBookRow> library;
  final Map<String, VideoPlaybackSettingsRow> settings;

  /// 不许删的文件（[platformPathKey]）。删行后所有幸存行都受保护；归档不删行，因此要排除
  /// 本批目标 [archiving] 以及早已归档的条目。
  Set<String> protectedLocalPaths({Set<String>? archiving}) {
    final List<VideoBookRow> survivors = <VideoBookRow>[
      for (final VideoBookRow row in library)
        if (archiving == null ||
            (row.archivedAt == null && !archiving.contains(row.bookUid)))
          row,
    ];
    return <String>{
      ...referencedLocalVideoPaths(survivors),
      ...referencedLocalSubtitlePaths(survivors, settings),
    };
  }

  /// 幸存未归档行引用的全部原盘（标题成员所在盘），供删除旧码流行时避免误删原盘码流。
  List<DiscUnit> protectedTitleDiscs({Set<String>? archiving}) {
    final Map<String, DiscUnit> discs = <String, DiscUnit>{};
    for (final VideoBookRow row in library) {
      if (row.archivedAt != null) continue;
      if (archiving != null && archiving.contains(row.bookUid)) continue;
      for (final String path in <String>[
        rootRegistry.localPathOrEmpty(row.videoPath),
        ...playlistEntryPaths(row.playlistJson),
      ].where(isLocalVideoFilePath)) {
        if (isLedgerOwnedVideoCopy(path)) continue;
        if (discUnitForMemberPath(path) case final DiscUnit disc) {
          discs[discUnitKey(disc)] = disc;
        }
      }
    }
    return discs.values.toList(growable: false);
  }
}

/// 删文件前的真实路径护栏（BUG-6384 / BUG-6403）。
///
/// 归档（`video_archive.dart`）、删除条目（`video_book_repository.dart`）、删除原语
/// （[deleteLocalVideoFiles]）与互联上传副本清理共用同一口径：
/// 1. 文本路径归一（[platformPathKey]）命中幸存引用 → 保留；
/// 2. 候选自身解析不了真实位置（断链 / 挂载断开 / 权限不足）→ 保守保留；
/// 3. 候选与任一幸存引用解析到同一真实物理位置（目录链接 / 符号链接 / 映射盘 / UNC）→ 保留；
/// 4. 任一幸存引用解析不了真实位置，且名字键与候选匹配（普通文件比末级名，原盘码流连同盘名
///    与类型一起比；直接映射成盘符 / 共享根 `Z:\BDMV` 的无名盘与同类型盘 / 同名码流匹配）→ 保留；
/// 5. 候选本身是原盘码流 / 镜像文件且被幸存原盘标题引用（含真实路径与断开盘名匹配）→ 保留。
class LocalFileReferenceGuard {
  const LocalFileReferenceGuard._({
    required this.resolver,
    required this.textKeys,
    required this.realKeys,
    required this.unresolvedNames,
    required this.keptDiscKeys,
    required this.keptDiscNames,
    required this.ledgerAreaRealDirs,
  });

  final RealPathResolver resolver;

  /// 幸存引用的文本路径键（[platformPathKey]）。
  final Set<String> textKeys;

  /// 幸存引用已解析出的真实物理位置键（[platformPathKey] 口径）。
  final Set<String> realKeys;

  /// 真实位置解析不了的幸存引用登记的名字键。
  final Set<String> unresolvedNames;

  /// 幸存原盘标题的比较键（文本键 ∪ 已解析真身键）。
  final Set<String> keptDiscKeys;

  /// 真实位置解析不了的幸存原盘标题登记的名字键。
  final Set<String> keptDiscNames;

  /// 账本独占视频副本区域（`inbox_imports` / `imported_videos`）的已解析真实目录键：
  /// 即使候选经区域外目录链接指向这些区域里的文件，也不允许普通删除链路越权删除。
  final Set<String> ledgerAreaRealDirs;

  static List<String> _registeredLedgerAreaDirs() {
    if (!rootRegistry.isRegistered) return const <String>[];
    final List<String> out = <String>[];
    for (final String areaId in const <String>[
      kInboxImportsArea,
      kPickedVideoCopiesArea,
    ]) {
      final ManagedArea? area =
          rootRegistry.hostRoots.managedAreas.byId[areaId];
      if (area == null) continue;
      final String? rootPath = rootRegistry.hostRoots.pathOf(area.root);
      if (rootPath == null || rootPath.isEmpty) continue;
      out.add(
        p.joinAll(<String>[rootPath, ...p.posix.split(area.relativePath)]),
      );
    }
    return out;
  }

  /// 按一组幸存文件路径（及可选的幸存原盘）构建真实路径护栏。
  static Future<LocalFileReferenceGuard> fromPaths(
    Iterable<String> referencedPaths, {
    RealPathResolver? resolver,
    Iterable<DiscUnit> keptDiscs = const <DiscUnit>[],
  }) async {
    final RealPathResolver r = resolver ?? RealPathResolver();
    final Set<String> textKeys = <String>{
      for (final String path in referencedPaths)
        if (path.trim().isNotEmpty) platformPathKey(path),
    };
    final List<DiscUnit> discList = keptDiscs.toList(growable: false);
    final List<String> ledgerAreaDirs = _registeredLedgerAreaDirs();
    await r.resolveAll(<String>[
      ...textKeys,
      for (final DiscUnit disc in discList) disc.rootPath,
      ...ledgerAreaDirs,
    ]);
    final Set<String> ledgerAreaRealDirs = <String>{};
    for (final String dir in ledgerAreaDirs) {
      final ResolvedPathIdentity areaId = await r.resolve(dir);
      if (areaId.kind == PathIdentityKind.resolved && areaId.key != null) {
        ledgerAreaRealDirs.add(areaId.key!);
      }
    }
    final Set<String> realKeys = <String>{};
    final Set<String> unresolvedNames = <String>{};
    for (final String refPath in textKeys) {
      final ResolvedPathIdentity resolved = await r.resolve(refPath);
      switch (resolved.kind) {
        case PathIdentityKind.resolved:
          realKeys.add(resolved.key!);
        case PathIdentityKind.unresolvable:
          unresolvedNames.addAll(unresolvedMediaFileNameKeys(refPath));
        case PathIdentityKind.missing:
          break;
      }
    }
    final Set<String> keptDiscKeys = <String>{};
    final Set<String> keptDiscNames = <String>{};
    for (final DiscUnit disc in discList) {
      keptDiscKeys.add(discUnitKey(disc));
      final ResolvedPathIdentity resolvedDisc = await resolveDiscUnitRealKey(
        disc,
        r,
      );
      switch (resolvedDisc.kind) {
        case PathIdentityKind.resolved:
          keptDiscKeys.add(resolvedDisc.key!);
        case PathIdentityKind.unresolvable:
          keptDiscNames.addAll(unresolvedDiscUnitNameKeys(disc));
        case PathIdentityKind.missing:
          break;
      }
    }
    return LocalFileReferenceGuard._(
      resolver: r,
      textKeys: textKeys,
      realKeys: realKeys,
      unresolvedNames: unresolvedNames,
      keptDiscKeys: keptDiscKeys,
      keptDiscNames: keptDiscNames,
      ledgerAreaRealDirs: ledgerAreaRealDirs,
    );
  }

  /// 按整库视频引用快照构建真实路径护栏；[archiving] 语义同
  /// [VideoLibraryFileReferences.protectedLocalPaths]。
  static Future<LocalFileReferenceGuard> fromVideoLibrary(
    VideoLibraryFileReferences references, {
    Set<String>? archiving,
    RealPathResolver? resolver,
  }) => fromPaths(
    references.protectedLocalPaths(archiving: archiving),
    resolver: resolver,
    keptDiscs: references.protectedTitleDiscs(archiving: archiving),
  );

  /// [path] 是否仍受保护（不可删）。
  Future<bool> isProtected(String path) async {
    if (isLedgerOwnedVideoCopy(path)) return true;
    if (textKeys.contains(platformPathKey(path))) return true;
    final ResolvedPathIdentity resolved = await resolver.resolve(path);
    if (resolved.kind == PathIdentityKind.unresolvable) return true;
    if (resolved.key case final String realKey) {
      if (isLedgerOwnedVideoCopy(realKey) ||
          ledgerAreaRealDirs.any((String dir) => p.isWithin(dir, realKey))) {
        return true;
      }
      if (realKeys.contains(realKey)) return true;
    }
    if (unresolvedNames.isNotEmpty &&
        candidateMediaFileNameKeys(
          path,
          realPath: resolved.key,
        ).any(unresolvedNames.contains)) {
      return true;
    }
    if (keptDiscKeys.isNotEmpty || keptDiscNames.isNotEmpty) {
      final List<DiscUnit> candidateDiscs = <DiscUnit>[
        if (discUnitForStreamFilePath(path) case final DiscUnit rawDisc)
          rawDisc,
        if (resolved.key case final String realPath)
          if (discUnitForStreamFilePath(realPath) case final DiscUnit realDisc)
            realDisc,
      ];
      for (final DiscUnit disc in candidateDiscs) {
        if (keptDiscKeys.contains(discUnitKey(disc))) return true;
        final ResolvedPathIdentity rawDiscRoot = await resolver.resolve(
          disc.rootPath,
        );
        if (rawDiscRoot.kind == PathIdentityKind.unresolvable) return true;
        final DiscUnit? realDisc = rawDiscRoot.key == null
            ? null
            : (rootPath: rawDiscRoot.key!, isDvd: disc.isDvd);
        if (realDisc != null && keptDiscKeys.contains(discUnitKey(realDisc))) {
          return true;
        }
        if (keptDiscNames.isNotEmpty &&
            candidateDiscUnitNameKeys(
              disc,
              realDisc: realDisc,
            ).any(keptDiscNames.contains)) {
          return true;
        }
      }
    }
    return false;
  }

  /// 批量解析 [candidates] 并筛出可以删除的路径（保留输入顺序）。
  Future<List<String>> filterDeletable(Iterable<String> candidates) async {
    final List<String> list = candidates.toList(growable: false);
    if (list.isEmpty) return const <String>[];
    await resolver.resolveAll(<String>[
      ...list,
      for (final String path in list)
        if (discUnitForStreamFilePath(path) case final DiscUnit disc)
          disc.rootPath,
    ]);
    final List<String> out = <String>[];
    for (final String path in list) {
      if (!await isProtected(path)) out.add(path);
    }
    return out;
  }

  /// [directory] 内是否仍有受保护的引用（递归删目录前的护栏）。
  ///
  /// 文本路径或已解析真实路径落在该目录内即受保护；目录自身解析不了或列不出也保守返回 true。
  Future<bool> anyProtectedWithin(Directory directory) async {
    final String dirTextKey = platformPathKey(directory.path);
    if (textKeys.any((String ref) => p.isWithin(dirTextKey, ref))) return true;
    final ResolvedPathIdentity resolvedDir = await resolver.resolve(
      directory.path,
    );
    if (resolvedDir.kind == PathIdentityKind.unresolvable) return true;
    if (resolvedDir.key case final String dirRealKey) {
      if (realKeys.any((String ref) => p.isWithin(dirRealKey, ref))) {
        return true;
      }
    }
    if (unresolvedNames.isNotEmpty ||
        keptDiscKeys.isNotEmpty ||
        keptDiscNames.isNotEmpty) {
      try {
        await for (final FileSystemEntity entity in directory.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is Directory) continue;
          if (await isProtected(entity.path)) return true;
        }
      } on FileSystemException {
        return true;
      }
    }
    return false;
  }
}

/// 把选择器交回的视频路径变成**可长期落库**的路径（反馈 HfXM-ECaE8）。
///
/// [isRealPath] = true（桌面 / 安卓 SAF 解析到原始位置 / 拖入）原样返回，不复制。
/// false = 平台临时副本（iOS import 模式的 `NSTemporaryDirectory()`、安卓 app
/// cache）：系统清 tmp、词典 / 外部阅读器导入调 `FilePicker.clearTemporaryFiles()`
/// 都会把它删掉。这里把它**挪**进选择器副本区域
/// （`EnginePaths.pickedVideoCopiesDirectory`，`<support>/imported_videos`）再返回新路径：
/// 先 rename（同卷零额外空间），跨卷失败才退回 copy + 删源。
///
/// 落点只能是选择器副本区域（拍板台 `design-b3-d3-playlist-ledger`，守卫
/// `picked_video_copy_landing_guard_test.dart`）：区域由本函数自己取，调用方给不了别的
/// 目录。副本归引用它的视频行，只由受管文件账本回收——本函数**不删**区域里任何已有文件：
/// 落点是 `<区域>/<sanitize(bookUid)>/<n>/<原文件名>`，`n` 取第一个还不存在的序号目录（每次收编独占一个新建目录），同一本书
/// 重新选择 / 重新链接时旧副本原样留给账本（还被指着就保留，释放了才回收）。保留原文件名，
/// 标题 / sidecar 派生不变。复制成功但删源失败时撤掉新副本再抛，不留两份。
Future<String> adoptPickedVideoCopy({
  required String pickedPath,
  required bool isRealPath,
  required String bookUid,
}) async {
  if (isRealPath) return pickedPath;
  final Directory copiesRoot = await enginePaths.pickedVideoCopiesDirectory();
  final Directory bookDir = Directory(
    p.join(copiesRoot.path, sanitizeTtuFilename(bookUid)),
  );
  // 已经在区域里（重试时调用方拿到的是上一次收进来的路径）：原样返回。
  if (p.isWithin(platformPathKey(bookDir.path), platformPathKey(pickedPath))) {
    return pickedPath;
  }
  final String name = p.basename(pickedPath);
  // 每次收编独占一个新建的 `<n>/`：序号按「目录不存在」取，不按「目标文件不存在」取——
  // 否则不同名的新副本会落进还装着在册旧副本的目录，下面删源失败时撤销本次写入就会
  // 连旧副本一起删（复审 high）。
  int n = 0;
  while (await FileSystemEntity.type(p.join(bookDir.path, '$n')) !=
      FileSystemEntityType.notFound) {
    n++;
  }
  final Directory slot = Directory(p.join(bookDir.path, '$n'));
  await slot.create(recursive: true);
  final String target = p.join(slot.path, name);
  final File source = File(pickedPath);
  try {
    await source.rename(target);
    return target;
  } on FileSystemException {
    // rename 跨文件系统 / 跨卷会失败（EXDEV）：走 copy + 删源。源文件本身不在
    // 时 copy 照样抛，真实失败不会被这里吞掉。
  }
  await copyFileToDisk(source, target);
  try {
    await source.delete();
  } on FileSystemException {
    // 新副本还没被任何行引用（落库在本函数返回之后）：`<n>/` 是上面按「目录不存在」
    // 取号后本次新建的目录，里面只有本次写入，整个是残留。
    await deleteWriteResidue(slot, WriteResidueKind.uncommitted);
    rethrow;
  }
  return target;
}

/// 一行视频展开成集（主题曲比对与 `anime_episode` 类 MV 解析共用）：有播放列表按列表各项，否则就是 `videoPath` 一个文件。只留本机
/// 绝对路径（远端流 / 网页源没有可解码的本地音轨）。
List<({int index, String path})> themeSongFilesOf(VideoBookRow row) {
  final List<String> playlist = playlistEntryPaths(row.playlistJson);
  final List<String> paths = playlist.isEmpty
      ? <String>[rootRegistry.localPathOrEmpty(row.videoPath)]
      : playlist;
  return <({int index, String path})>[
    for (int i = 0; i < paths.length; i++)
      if (isLocalVideoFilePath(paths[i])) (index: i, path: paths[i]),
  ];
}
