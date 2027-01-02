## BUG-6403 · 删除条目并勾选「同时删除本地文件」时只比路径文本，会误删经另一条路径入库、还在用的文件
- **报告**：2026-12-24（修 #5580 归档误删时盘点同类发现，尚无用户报告）
- **真实性** ✅ 在 `6d0866d1f7` 用 Windows 临时目录链接复现。`video_book_repository.dart:1273,1289` 和 `video_local_files.dart:291` 只比路径文本，另一条路径仍在用的视频和外挂也进了删除清单。仅修库侧仍会丢字幕，`library/video_download_job_records.dart:316` 对账时只排除其他任务的同路径文件。
- **[x] ① 已修复**（`dfbabd44ec`）删除与归档共用 `VideoFileUsage` 和 `RealPathResolver`。先排除仍在用的视频，再找外挂。幸存引用解析失败时保留同名文件，确实不存在的引用不拦截其他同名文件。通知下载器后重新读库，只删两次都允许且真实路径不变的文件。库侧触发的任务清理也保留在用的附件和已经删过的位置。
- **[x] ② 已加自动化测试** `fushi/test/media/video/` 下的 `video_local_files_test.dart`、`download/reconcile_after_local_delete_test.dart`、`download/video_download_pipeline_service_test.dart` 覆盖目录链接在线和断开、不同文件同名、等待期间新增播放列表引用、共享字幕及下载任务对账。`packages/fushi_engine/test/media/video/` 下的 `video_archive_test.dart`、`video_archive_disc_test.dart` 覆盖链接改指向与断开的盘符根。
- **备注** `Z:\BDMV` 这类断开的盘符根没有可比较的目录名，同类型的文件夹原盘会保留。已用 Windows 空闲盘符测试，未连接真实 NAS。
- **复核**（2026-12-27，`3a5b24fa2cc`）：`video_book_repository.dart:1247–1255,1271` 在筛选视频和外挂字幕时按路径文本排除幸存引用。`video_local_files.dart:290` 真正删除前仍用同一个 `platformPathKey` 比较，不能识别映射盘和目录链接指向的同一文件。仅核对源码，未执行删除。
