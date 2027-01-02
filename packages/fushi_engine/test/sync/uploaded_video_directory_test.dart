import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:fushi_core/fushi_core.dart';
import 'package:fushi_engine/sync/local_library_host_service.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/host_test_assembly.dart';

/// BUG-6805：主机给上传视频建的目录名把非 ASCII 字符全换成下划线，两部标题字数相同的
/// 日文视频共用一个目录，删一部把另一部也删掉。
void main() {
  // 两个 id 清洗后都是 [legacyDirName]。
  const String idA = 'video/葬送のフリーレン 01';
  const String idB = 'video/薬屋のひとりごと 01';
  const String legacyDirName = 'video__________01';

  late Directory tmp;
  late Directory uploads;
  late FushiDatabase db;
  late LocalLibraryHostService svc;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('uploaded_video_dir');
    uploads = Directory(p.join(tmp.path, 'remote_videos'))..createSync();
    db = FushiDatabase.forTesting(NativeDatabase.memory());
    svc = partialLibraryHost(
      database: () => db,
      dictionaryResourceRoot: tmp,
      refreshDictionaryCache: () async {},
      runExclusive: (Future<void> Function() body) => body(),
      uploadedVideoRoot: uploads,
      videoCoversDirectory: Directory(p.join(tmp.path, 'covers'))..createSync(),
    );
  });

  tearDown(() async {
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<void> upload(String id, String fileName, String content) =>
      svc.importVideo(
        File(p.join(tmp.path, 'upload.bin'))..writeAsStringSync(content),
        id: id,
        title: id,
        originalFileName: fileName,
      );

  Future<File> fileOf(String id) async => File(
    rootRegistry.localPathOrEmpty(
      (await db.getVideoBookByBookUid(id))!.videoPath,
    ),
  );

  /// 旧版本落下的行：目录名没有哈希。
  Future<File> seedLegacy(String id, String fileName, String content) async {
    final File file = File(p.join(uploads.path, legacyDirName, fileName))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: id,
        title: id,
        videoPath: rootRegistry.toStored(file.path),
        embeddedSubtitleTrack: const Value<int?>(0),
      ),
    );
    return file;
  }

  List<String> filesUnderUploads() => <String>[
    for (final FileSystemEntity e in uploads.listSync(recursive: true))
      if (e is File) p.basename(e.path),
  ]..sort();

  test('标题清洗后同名的两部视频各有目录：同名文件不互相覆盖，删一部不动另一部', () async {
    await upload(idA, '01.mkv', 'A');
    await upload(idB, '01.mkv', 'B');
    final File a = await fileOf(idA);
    final File b = await fileOf(idB);
    expect(a.readAsStringSync(), 'A');
    expect(b.readAsStringSync(), 'B');

    await svc.videos.deleteVideo(idA);

    expect(a.parent.existsSync(), isFalse);
    expect(b.readAsStringSync(), 'B');
  });

  test('旧的共用目录：删一部只删它自己的视频与字幕，最后一部删掉时目录一起清掉', () async {
    final File a = await seedLegacy(idA, 'frieren.mkv', 'A');
    final File b = await seedLegacy(idB, 'kusuriya.mkv', 'B');
    final File subA = File(p.join(a.parent.path, 'frieren.ja.srt'))
      ..writeAsStringSync('a');
    final File subB = File(p.join(a.parent.path, 'kusuriya.ja.srt'))
      ..writeAsStringSync('b');

    await svc.videos.deleteVideo(idA);
    expect(a.existsSync(), isFalse);
    expect(subA.existsSync(), isFalse);
    expect(b.readAsStringSync(), 'B');
    expect(subB.existsSync(), isTrue);

    await svc.videos.deleteVideo(idB);
    expect(b.parent.existsSync(), isFalse);
  });

  test('旧的共用目录里两行指着同一个文件：删一部不带走另一部的文件', () async {
    await seedLegacy(idA, '01.mkv', 'A');
    final File shared = await seedLegacy(idB, '01.mkv', 'B');

    await svc.videos.deleteVideo(idA);

    expect(shared.readAsStringSync(), 'B');
  });

  test('旧目录独占时重传留在原目录：旧视频不留孤儿，字幕还在', () async {
    final File old = await seedLegacy(idA, 'old.mkv', 'A');
    final File sub = File(p.join(old.parent.path, 'old.ja.srt'))
      ..writeAsStringSync('a');

    await upload(idA, 'new.mkv', 'A2');

    final File now = await fileOf(idA);
    expect(p.equals(now.parent.path, old.parent.path), isTrue);
    expect(now.readAsStringSync(), 'A2');
    expect(old.existsSync(), isFalse);
    expect(sub.existsSync(), isTrue);

    await svc.videos.deleteVideo(idA);
    expect(uploads.listSync(), isEmpty);
  });

  /// [video] 旁的一份字幕，登记成 [id] 的当前字幕（主机上补的，client 没有）。
  Future<File> seedSubtitle(String id, File video) async {
    final File sub = File(p.setExtension(video.path, '.ja.srt'))
      ..writeAsStringSync('ja');
    await db.updateVideoBookSubtitleSource(
      id,
      StoredSubtitleSource.file(rootRegistry.toStored(sub.path)),
    );
    return sub;
  }

  Future<void> expectSubtitleStillThere(String id, File sub) async {
    expect(sub.existsSync(), isTrue);
    expect(
      (await db.getVideoBookByBookUid(id))!.subtitleSource,
      StoredSubtitleSource.file(rootRegistry.toStored(sub.path)),
    );
  }

  test('旧目录与别的视频共用时重传留在原位：主机上的字幕还在，另一部不受影响', () async {
    final File a = await seedLegacy(idA, 'frieren.mkv', 'A');
    final File sub = await seedSubtitle(idA, a);
    final File b = await seedLegacy(idB, 'kusuriya.mkv', 'B');

    await upload(idA, 'frieren.mkv', 'A2');

    final File now = await fileOf(idA);
    expect(p.equals(now.path, a.path), isTrue);
    expect(now.readAsStringSync(), 'A2');
    expect(b.readAsStringSync(), 'B');
    await expectSubtitleStillThere(idA, sub);

    await svc.videos.deleteVideo(idA);
    expect(filesUnderUploads(), <String>['kusuriya.mkv']);
  });

  for (final String clashing in <String>['kusuriya.mkv', 'kusuriya.mp4']) {
    test('重传的新文件名会与共用目录里另一部撞上（$clashing）：放去自己的目录，'
        '只收旧视频、不删字幕', () async {
      final File a = await seedLegacy(idA, 'frieren.mkv', 'A');
      final File sub = await seedSubtitle(idA, a);
      final File b = await seedLegacy(idB, 'kusuriya.mkv', 'B');

      await upload(idA, clashing, 'A2');

      final File now = await fileOf(idA);
      expect(p.equals(now.parent.path, b.parent.path), isFalse);
      expect(now.readAsStringSync(), 'A2');
      expect(b.readAsStringSync(), 'B');
      expect(a.existsSync(), isFalse);
      await expectSubtitleStillThere(idA, sub);

      await svc.videos.deleteVideo(idB);
      await expectSubtitleStillThere(idA, sub);
    });
  }

  test('主机用户自己的原片不在上传目录里：重传、删除都不碰它', () async {
    final File own = File(p.join(tmp.path, 'own.mkv'))
      ..writeAsStringSync('mine');
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: idA,
        title: idA,
        videoPath: rootRegistry.toStored(own.path),
      ),
    );

    await upload(idA, '01.mkv', 'A');
    await svc.videos.deleteVideo(idA);

    expect(own.readAsStringSync(), 'mine');
    expect(uploads.listSync(), isEmpty);
  });

  test('BUG-6403：另一条记录经目录链接指向同一上传副本：删上传条目不递归删目录也不删文件', () async {
    await upload(idA, '01.mkv', 'A');
    final File uploaded = await fileOf(idA);
    final String aliasDir = p.join(tmp.path, 'alias_uploads');
    Link(aliasDir).createSync(uploaded.parent.path);
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: idB,
        title: idB,
        videoPath: rootRegistry.toStored(p.join(aliasDir, '01.mkv')),
      ),
    );

    await svc.videos.deleteVideo(idA);

    expect(uploaded.existsSync(), isTrue);
    expect(uploaded.readAsStringSync(), 'A');
  });

  test('BUG-6403：上传目录本身被换成指向用户目录的链接时，删上传条目绝不越界删用户原件', () async {
    final Directory userDir = Directory(p.join(tmp.path, 'user_movies'))
      ..createSync();
    final File userA = File(p.join(userDir.path, 'A.mkv'))
      ..writeAsStringSync('user-A');
    final File userB = File(p.join(userDir.path, 'B.mkv'))
      ..writeAsStringSync('user-B');
    final String linkDir = p.join(uploads.path, legacyDirName);
    Link(linkDir).createSync(userDir.path);
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: idA,
        title: idA,
        videoPath: rootRegistry.toStored(p.join(linkDir, 'A.mkv')),
      ),
    );
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: idB,
        title: idB,
        videoPath: rootRegistry.toStored(userB.path),
      ),
    );

    await svc.videos.deleteVideo(idA);

    expect(userA.existsSync(), isTrue, reason: '不得穿过目录链接删除受管目录外的原件');
    expect(userA.readAsStringSync(), 'user-A');
    expect(userB.existsSync(), isTrue);
    expect(userB.readAsStringSync(), 'user-B');
  });

  test('BUG-6403：旧共用目录里别的条目经目录链接引用目标文件名与旧文件时，重传换新目录不覆盖也不删旧文件', () async {
    final File oldA = await seedLegacy(idA, 'frieren.mkv', 'A-old');
    final File fileB = File(p.join(oldA.parent.path, 'kusuriya.mkv'))
      ..writeAsStringSync('B-real');
    final String aliasDir = p.join(tmp.path, 'alias_legacy');
    Link(aliasDir).createSync(oldA.parent.path);
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: idB,
        title: idB,
        videoPath: rootRegistry.toStored(p.join(aliasDir, 'kusuriya.mkv')),
      ),
    );
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: 'video/alias-holder',
        title: 'alias-holder',
        videoPath: rootRegistry.toStored(p.join(aliasDir, 'frieren.mkv')),
      ),
    );

    await upload(idA, 'kusuriya.mkv', 'A-new');

    final File now = await fileOf(idA);
    expect(p.equals(now.parent.path, oldA.parent.path), isFalse);
    expect(now.readAsStringSync(), 'A-new');
    expect(fileB.readAsStringSync(), 'B-real', reason: '经目录链接引用的文件不被覆盖');
    expect(oldA.existsSync(), isTrue, reason: '旧文件仍被另一行经目录链接引用，绝不删');
    expect(oldA.readAsStringSync(), 'A-old');
  });

  test('BUG-6403：新版哈希目录被替换成指向用户目录的链接时，重传分配新槽位目录不覆盖用户原件且后续可正常清理', () async {
    await upload(idA, '01.mkv', 'A-v1');
    final Directory hashedDir = (await fileOf(idA)).parent;
    hashedDir.deleteSync(recursive: true);

    final Directory userDir = Directory(p.join(tmp.path, 'user_hashed'))
      ..createSync();
    final File userFile = File(p.join(userDir.path, '01.mkv'))
      ..writeAsStringSync('user-original');
    Link(hashedDir.path).createSync(userDir.path);

    await upload(idA, '01.mkv', 'A-v2');

    final File now = await fileOf(idA);
    expect(p.equals(now.parent.path, hashedDir.path), isFalse);
    expect(now.readAsStringSync(), 'A-v2');
    expect(
      userFile.readAsStringSync(),
      'user-original',
      reason: '重传绝不回退到链接化的原哈希目录覆盖用户原件',
    );

    await svc.videos.deleteVideo(idA);
    expect(now.parent.existsSync(), isFalse, reason: '新分配的槽位目录删条目时正常回收');
    expect(userFile.readAsStringSync(), 'user-original');
  });

  test('BUG-6403：新版哈希目录内有别的条目经目录链接引用同名文件时，重传分配新槽位目录不覆盖', () async {
    await upload(idA, 'frieren.mkv', 'A-v1');
    final Directory hashedDir = (await fileOf(idA)).parent;
    final File otherFile = File(p.join(hashedDir.path, 'shared.mkv'))
      ..writeAsStringSync('other-content');
    final String aliasDir = p.join(tmp.path, 'alias_hashed');
    Link(aliasDir).createSync(hashedDir.path);
    await db.upsertVideoBook(
      VideoBooksCompanion.insert(
        bookUid: idB,
        title: idB,
        videoPath: rootRegistry.toStored(p.join(aliasDir, 'shared.mkv')),
      ),
    );

    await upload(idA, 'shared.mkv', 'A-v2');

    final File now = await fileOf(idA);
    expect(p.equals(now.parent.path, hashedDir.path), isFalse);
    expect(now.readAsStringSync(), 'A-v2');
    expect(otherFile.readAsStringSync(), 'other-content');
  });
}
