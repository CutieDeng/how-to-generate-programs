# 测试

## 驱动
- 测试驱动用 Racket 写。`lib/report.rkt`：
  - `check-case` 产出用例记录；expected 或 actual 不能 `read` 回读（procedure、struct、void、path、可变 hash 等）时记为 error。
  - `skip-case id level 原因` 产出 skip 记录；跳过必须写原因，报告逐条列出。
  - `report-datum` 汇总；`collect-meta` 收集元数据（commit、dirty、Racket 版本、平台、日期、总耗时）。
  - `write-report!` 写 `.rktd` 和由它生成的 `.md`；整份报告不可回读时报错、不写文件。
- 报告的确定性部分（suite、summary、levels、cases）与每次运行都变的部分（末尾的 meta、timing）分开；比较两次运行用 `report-stable` 去掉后者再 diff。
- 纯计算层用表驱动或性质测试；生成器用 golden 产物比对。
- 判定只看结构化结果（退出码、datum），不 grep 文本输出。

## 子进程与超时
`lib/proc.rkt` 的 `run-proc`：不经 shell，stdin/stdout/stderr 各自用线程读写（不会因管道写满而死锁），超时后杀掉子进程所在的进程组（含孙进程），返回 `'timeout` 和已读到的输出。

| 级别 | 秒 | 用途 |
|---|---|---|
| `probe` | 5 | 状态探针：git、版本查询、文件状态 |
| `quick` | 30 | 单次工具调用：hook、检查器、小型 CLI |
| `standard` | 120 | 集成测试：多进程、真实文件系统 |
| `long` | 1800 | 构建、完整流水线、基准 |

`check-case` 也接受 `#:timeout`（默认 `standard`），超时记为 error。也可以直接传秒数。
每个用例在独立 custodian 中运行，结束后回收它留下的线程、端口和子进程，所以用例之间不要共享在用例内部创建的这类资源。超时会先发 break，让 `dynamic-wind` 清理有最多 2 秒执行。

## 其他语言
各语言的测试框架输出同一个 `test-report` datum，供元 agent 统一读取。适配器写在项目里，不放进本 skill。优先级：
1. 框架原生 reporter 直接写 `.rktd`（pytest 插件、gtest listener 等）。
2. 框架的结构化输出（`go test -json`、`--gtest_output=json`、JUnit XML 等）经 Racket 适配器转换。
3. 禁止解析文本日志。
