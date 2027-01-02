## BUG-7137 · 一批测试合起来超内存上限，其中只能在那台机器跑的测试全被判「没跑」
- **报告**：2027-01-03（发测试版时 `local_gate --release-static` 连续四轮 NOT PASSED，没有红，只有 3～9 个 `did not run`）
- **真实性**：✅ 真 bug。`fushi/tool/sched/sched_daemon.dart` `_remoteFailed`：批次被 worker 以超过内存上限（over-cap）收掉时走 `other` 分支，整批单元 `avoidOn` 这台。超限的是一批合起来的用量，不是某个单元的；只能在 Linux / macOS 跑的单元因此没有别的节点，立即判「没有节点能跑」。同样这些文件单独跑都通过。
- **[x] ① 已修复** — 多个单元的一批超限：单元留在这台，本作业在这台的批次上限减半（`_Job.overCapUnits`），不计单元失败；减到单独一个仍超限，才不再派到这台，并解除减半。
- **[x] ② 已加自动化测试** — `fushi/test/tools/sched_daemon_test.dart`「a batch ended past its memory ceiling goes back in halves …」（由 `sched_daemon_jobs_test.dart` 执行）。
- **备注**：内存为什么在这几批上冲过 12 GB 没有查。
