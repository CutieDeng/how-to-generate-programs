# 数据格式参考

所有机器可读产物都是 racket datum（`.rktd`），可用 `read` 读回。字符串只用 `\\ \" \n \t \uXXXX` 转义。

## manifest 条目（`gen/manifest.rktd`，每行一条，同 path 后者覆盖）

```racket
((path "gen/l2/client.rkt")
 (stage l2-client)
 (generator "gen/meta/g2.rkt" "1.0" "sha256:…")   ; 路径 版本 文件哈希
 (inputs ("gen/l1/api.rktd" "sha256:…") ("data/s.rktd" "sha256:…"))
 (output-hash "sha256:…"))
```

生成器用 `lib/manifest.rkt` 的 `record-artifact!` 写入，不要手写。
文件是追加式日志：`record-artifact!` 每次追加一行（800 次 67 ms，改前整文件重写为 8.7 s）。
`compact-manifest!` 去重（同 path 留最后一条）并按 path 升序原子重写（800 条 21 ms），流水线结束时调用一次。
`generator` 和 `inputs` 可以是生成产物，构成多级链；不在 manifest 中的依赖即手写源头。

### 并发

- 写者（`record-artifact!`、`compact-manifest!`）持 `gen/manifest.rktd.lock` 的排他文件锁（`call-with-file-lock/timeout`，轮询退避，默认累计约 2 秒超时，`current-manifest-lock-max-delay` 可调）。
- 锁放在独立文件上：compact 用 rename 替换 manifest 的 inode，锁挂在 manifest 上会随旧 inode 失效。
- 读者不加锁：compact 的 rename 是原子的；追加写读到一半时，`read-manifest` 丢弃末尾不完整的一行，最后一个换行之前的内容损坏则报错。
- 锁文件和 compact 的临时文件（`gen/rkttmp*`）不计入 unregistered。项目若提交 `gen/`，把 `gen/manifest.rktd.lock` 加进 `.gitignore`。
- 验证：`tests/concurrency.rkt`，6 进程 × 100 条（单行约 5 KB）并发追加，同时 compact 10 次。无锁的旧实现丢 11–168 条，另有 10–30 条被两行拼接成哈希错误的条目，且所有进程退出码为 0。

## test-report（`lib/report.rkt`）

```racket
(test-report
 (suite "name")
 (summary (pass N) (fail N) (error N) (skip N))
 (levels (unit (pass N) …) (component …) (pipeline …) (project …))
 (cases
  ((id "a/b") (level unit) (status pass|fail|error|skip) (ms 0.12)
   (expected <datum>) (actual <datum>) (diag #f|"text"))
  …))
```

层级固定为 `unit` / `component` / `pipeline` / `project`，对应纯计算层 / 组件层 / 编排层 / 全项目。

### 其他语言

由各语言的测试框架输出同一 `test-report` datum，供元 agent 框架统一读取。优先级：

1. 框架原生 reporter 直接写 `.rktd`（pytest 插件 `pytest_runtest_logreport`、自定义 gtest listener 等）。
2. 框架的结构化输出（`go test -json`、`--gtest_output=json`、JUnit XML、cargo `--format json`）→ Racket 适配器转换为 `.rktd`。
3. 禁止解析测试框架的文本日志。

适配器和外部测试进程都由 Racket 驱动器通过 `subprocess` 调用，不经 shell。

## manifest-check（`bin/check-manifest.rkt`）

```racket
(manifest-check
 (summary (ok N) (modified N) (stale N) (missing N) (unregistered N)
          (superseded N))   ; 被同 path 后续条目覆盖的旧条目数，>0 时可压缩
 (items ((path "gen/…") (status ok|modified|stale|missing|unregistered) (detail <rel-path> …)) …))
```

一次检查内同一文件只算一次哈希（`check-root` 的 `#:hash-cache`，默认每次新建）。检查期间假定文件不变。

## blocked-edit（`hooks/guard-generated.rkt` 写到 stderr，exit 2）

```racket
(blocked-edit
 (path "gen/l2/client.rkt")
 (reason generated-artifact|unregistered-generated-path)
 (stage l2-client)
 (roots-total N)
 (roots "data/s.rktd" "tools/g1.rkt" …)     ; 应修改的手写源头，最多 20 项
 (unregistered-in-chain-total N)
 (unregistered-in-chain …)                  ; 链上属于生成路径却未登记的文件，最多 20 项
 (via-total N)
 (via "gen/l2/client.rkt" "gen/l1/api.rktd" …)   ; 途经的生成产物，最多 10 项
 (hint "…"))
```

stderr 会进入 Claude 上下文，所以列表截断、总数保留：2000 级链的输出不到 4 KB。

## hook 注册（`settings.json`）

```json
{"hooks": {"PreToolUse": [{"matcher": "Edit|Write|MultiEdit|NotebookEdit",
  "hooks": [{"type": "command",
             "command": "racket ~/.claude/skills/how-to-generate-programs/hooks/guard-generated.rkt"}]}]}}
```

只在目标文件所在项目存在 `gen/manifest.rktd` 时生效，可全局注册。
