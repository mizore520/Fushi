/// 一张原盘「装着媒体字节的那些文件」：文件夹形态是码流（蓝光 `BDMV/STREAM/*.m2ts` 与
/// `STREAM/SSIF/*.ssif`，DVD `VIDEO_TS/*.VOB`，判据 [isDiscStreamFilePath]），镜像形态是
/// 那个 `.iso` 本身——整张盘就是这一个文件，拆不出「只删码流」。
///
/// 归档（`video_archive.dart`）按它删，入库按它判「盘回来了没有」。
library;

import 'dart:io';

import 'package:fushi_core/fushi_core.dart'
    show PathIdentityKind, ResolvedPathIdentity, platformPathKey;
import 'package:path/path.dart' as p;

import 'package:fushi_engine/media/video/disc/disc_format.dart';
import 'package:fushi_engine/media/video/dvd/dvd_title_path.dart'
    show isDiscImagePath, isDvdTitlePath, kDvdVideoDirectory;
import 'package:fushi_engine/storage/real_path_resolver.dart';

/// 一张盘。BD 与 DVD 可以同在一个盘根下（混合发布），是两张互不相干的盘。
typedef DiscUnit = ({String rootPath, bool isDvd});

/// 盘的比较键（按本机路径同一性）。
String discUnitKey(DiscUnit unit) =>
    '${unit.isDvd ? 'dvd' : 'bd'}|${platformPathKey(unit.rootPath)}';

/// 盘的真实物理位置比较键（展开符号链接 / 目录链接 / 映射盘，BUG-6384）。
/// 解析不了时返回 [PathIdentityKind.unresolvable]，删除护栏据此保守不删。
Future<ResolvedPathIdentity> resolveDiscUnitRealKey(
  DiscUnit unit,
  RealPathResolver resolver,
) async {
  final ResolvedPathIdentity id = await resolver.resolve(unit.rootPath);
  if (id.kind != PathIdentityKind.resolved || id.key == null) return id;
  return (
    kind: PathIdentityKind.resolved,
    key: '${unit.isDvd ? 'dvd' : 'bd'}|${id.key}',
  );
}

String _discTypeTag({required bool isDvd}) => isDvd ? 'dvd' : 'bd';

/// 盘直接躺在盘符 / 共享根下（无目录名，如 `Z:\BDMV`）时的名字键。
String unnamedDiscUnitNameKey({required bool isDvd}) =>
    '${_discTypeTag(isDvd: isDvd)}|';

/// 匹配同类型任一解析不了的盘的通配键（仅在候选自身也无目录名时查询；前缀 `any:` 与
/// `bd|` / `dvd|` 互不冲突）。
String _anyDiscUnitNameKey({required bool isDvd}) =>
    'any:${_discTypeTag(isDvd: isDvd)}';

/// 盘的名字键：盘根目录名 + 类型。盘的真实位置解析不了时，靠它判断「有没有可能就是要删的
/// 那张」。盘直接躺在盘符 / 共享根下时目录名为空（[unnamedDiscUnitNameKey]）。
String discUnitNameKey(DiscUnit unit) =>
    '${_discTypeTag(isDvd: unit.isDvd)}|${pathLeafName(unit.rootPath)}';

/// 真实位置解析不了的在库盘引用应登记的名字键（BUG-6384 / BUG-6403）。
///
/// 除自身的 [discUnitNameKey] 外，还登记同类型通配键，供自身也落在盘符 / 共享根、没有
/// 目录名可比的候选盘保守命中。
Set<String> unresolvedDiscUnitNameKeys(DiscUnit unit) => <String>{
  discUnitNameKey(unit),
  _anyDiscUnitNameKey(isDvd: unit.isDvd),
};

/// 候选盘与解析不了的在库盘引用比对时要查的名字键（BUG-6384 / BUG-6403）。
///
/// - 候选自身与已解析真身（若有）的 [discUnitNameKey]；
/// - 同类型的 [unnamedDiscUnitNameKey]：直接映射成盘符 / 共享根（如 `Z:\BDMV`）且断开的
///   在库盘没有目录名，可能正映射着这张盘，必须挡住；
/// - 若候选连真身也没有目录名（自身也在盘符 / 共享根下），再查同类型通配键。
Set<String> candidateDiscUnitNameKeys(DiscUnit disc, {DiscUnit? realDisc}) {
  final String rawLeaf = pathLeafName(disc.rootPath);
  final String realLeaf = realDisc == null
      ? ''
      : pathLeafName(realDisc.rootPath);
  return <String>{
    discUnitNameKey(disc),
    if (realDisc != null) discUnitNameKey(realDisc),
    unnamedDiscUnitNameKey(isDvd: disc.isDvd),
    if (rawLeaf.isEmpty && realLeaf.isEmpty)
      _anyDiscUnitNameKey(isDvd: disc.isDvd),
  };
}

/// 文件的名字键，用途同 [discUnitNameKey]：普通文件是末级名；盘的码流每张盘都叫
/// `00001.m2ts` 之类，要连盘的名字一起比。
String mediaFileNameKey(String path) {
  final DiscUnit? disc = discUnitForStreamFilePath(path);
  return disc == null
      ? pathLeafName(path)
      : '${discUnitNameKey(disc)}|${pathLeafName(path)}';
}

/// 真实位置解析不了的在库文件引用应登记的名字键（口径同 [unresolvedDiscUnitNameKeys]）。
///
/// 普通文件与 `.iso` 镜像自带文件名；文件夹形态原盘码流（`BDMV/STREAM/*.m2ts`、
/// `VIDEO_TS/*.VOB`）另登记同类型+同码流名的通配键，供无目录名盘上的候选码流命中。
Set<String> unresolvedMediaFileNameKeys(String path) {
  final DiscUnit? disc = discUnitForStreamFilePath(path);
  if (disc == null || isDiscImagePath(disc.rootPath)) {
    return <String>{mediaFileNameKey(path)};
  }
  final String leaf = pathLeafName(path);
  return <String>{
    mediaFileNameKey(path),
    '${_anyDiscUnitNameKey(isDvd: disc.isDvd)}|$leaf',
  };
}

/// 候选文件与解析不了的在库引用比对时要查的名字键（口径同 [candidateDiscUnitNameKeys]）。
Set<String> candidateMediaFileNameKeys(String path, {String? realPath}) {
  final Set<String> out = <String>{
    mediaFileNameKey(path),
    if (realPath != null) mediaFileNameKey(realPath),
  };
  final List<(DiscUnit, String)> folderStreams = <(DiscUnit, String)>[
    for (final String pth in <String>[path, if (realPath != null) realPath])
      if (discUnitForStreamFilePath(pth) case final DiscUnit disc
          when !isDiscImagePath(disc.rootPath))
        (disc, pth),
  ];
  if (folderStreams.isEmpty) return out;
  final bool allUnnamed = folderStreams.every(
    ((DiscUnit, String) pair) => pathLeafName(pair.$1.rootPath).isEmpty,
  );
  for (final (DiscUnit disc, String pth) in folderStreams) {
    final String leaf = pathLeafName(pth);
    // 额外查普通末级名键：直接映射进 `BDMV/STREAM` 目录的别名（如 `X:\00011.m2ts`）断开时
    // 没有盘结构前缀、只登记了普通末级名；结构明确的另一张有名盘码流登记的是带 `bd|` /
    // `any:bd|` 前缀的键，不会与此冲突（BUG-6403）。
    if (leaf.isNotEmpty) out.add(leaf);
    out.add('${unnamedDiscUnitNameKey(isDvd: disc.isDvd)}|$leaf');
    if (allUnnamed) {
      out.add('${_anyDiscUnitNameKey(isDvd: disc.isDvd)}|$leaf');
    }
  }
  return out;
}

/// 原盘标题成员路径 [memberPath] 所在的盘；不是原盘标题返回 null。
DiscUnit? discUnitForMemberPath(String memberPath) {
  final String? root = discRootForMemberPath(memberPath);
  return root == null
      ? null
      : (rootPath: root, isDvd: isDvdTitlePath(memberPath));
}

/// [path] 本身就是盘的媒体文件（码流或 `.iso` 镜像）时它所在的盘，否则 null。
/// BUG-4245 修复前逐个入库的码流文件行、直接指着镜像文件的行靠它认回所在的盘。
DiscUnit? discUnitForStreamFilePath(String path) {
  if (isDiscImagePath(path)) return (rootPath: path, isDvd: true);
  final String? root = discRootForStreamFilePath(path);
  return root == null
      ? null
      : (rootPath: root, isDvd: p.extension(path).toLowerCase() == '.vob');
}

/// [unit] 此刻在盘上的媒体文件。目录不存在算没有；目录在却列不出（权限、网络盘抖动）
/// 返回 null——说不清还有没有，调用方不能当成「都没了」。
Future<List<String>?> listDiscStreamFiles(DiscUnit unit) async {
  try {
    return await readDiscStreamFiles(unit);
  } on FileSystemException {
    return null;
  }
}

/// 同 [listDiscStreamFiles]，列不出时抛 [FileSystemException]。
Future<List<String>> readDiscStreamFiles(DiscUnit unit) async {
  final String root = unit.rootPath;
  if (isDiscImagePath(root) && !await Directory(root).exists()) {
    return <String>[if (await File(root).exists()) root];
  }
  final List<String> directories = unit.isDvd
      ? <String>[p.join(root, kDvdVideoDirectory)]
      : <String>[
          p.join(root, 'BDMV', 'STREAM'),
          p.join(root, 'BDMV', 'STREAM', 'SSIF'),
        ];
  final List<String> out = <String>[];
  for (final String path in directories) {
    final Directory directory = Directory(path);
    if (!await directory.exists()) continue;
    await for (final FileSystemEntity entity in directory.list(
      followLinks: false,
    )) {
      if (entity is! Directory && isDiscStreamFilePath(entity.path)) {
        out.add(entity.path);
      }
    }
  }
  return out..sort();
}
