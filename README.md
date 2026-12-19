# how-to-generate-programs

[中文](#中文)

A Claude Code skill with coding conventions for projects built around code generation, plus a few Racket tools that enforce the rules a document can't.

The name borrows from *How to Design Programs*, but this isn't about the design recipe. The idea is that you write data and generators, and most of the code comes out of them.

## What the skill asks for

- The compiler, macros, build scripts and linters are project code. Change them when the language is missing something, instead of working around it in application code.
- Each fact (a schema, an interface, an error code) is defined once, as data. If a structure shows up a third time, write a generator for it.
- Generation runs as a staged pipeline: check the data, analyze it, generate, check the output. Each stage writes data to disk that you can diff and rerun on its own.
- Code has three layers. Pure functions at the bottom, components in the middle that own state and caches, and an orchestration layer on top that configures components, connects them and runs `main`. Dependencies point downward only.
- Tests are driven from Racket, not shell scripts. A test run produces a `.rktd` report with one record per case, rolled up by layer. Test frameworks in other languages are expected to emit the same datum.

The rules themselves are in [SKILL.md](SKILL.md), 75 lines. Data formats are in [reference/formats.md](reference/formats.md).

## Keeping generated files generated

"Don't edit generated code" is easy to write down and easy to ignore, for people and for models. The skill handles it in three parts.

1. A path convention. Anything under `gen/` or named `*.gen.*` is generated.
2. A manifest. After writing a file, a generator calls `record-artifact!`, which appends an entry to `gen/manifest.rktd` with the stage, the generator, input hashes and the output hash. `compact-manifest!` drops superseded entries once the pipeline is done. Inputs and even generators can be generated files themselves, so a file can be traced back through several stages to the hand-written sources.
3. Enforcement. A `PreToolUse` hook blocks Claude's Edit and Write on generated paths, and its error message lists the source files to change instead. The hook can't see `sed -i` or a person editing in their own editor, so `bin/check-manifest.rkt` rehashes everything and reports files that are modified, stale, missing or unregistered.

The hook only does anything in a project that has `gen/manifest.rktd`, so it is safe to register globally. Measured on macOS with Racket 9.3 CS and precompiled modules, a call takes about 70 ms (median of 10 runs).

Generators can run in parallel. `record-artifact!` and `compact-manifest!` take an exclusive lock on `gen/manifest.rktd.lock`, a separate file, because compaction replaces the manifest by renaming over it. Readers don't lock: the rename is atomic, and `read-manifest` drops a half-written last line. [tests/concurrency.rkt](tests/concurrency.rkt) runs 6 processes appending 100 entries each while another compacts 10 times. Without the lock, 11 to 168 entries went missing and 10 to 30 came back with the wrong hash, spliced from two interleaved lines, and every process still exited with 0. With the lock, all 600 entries come back intact. If you commit `gen/`, add `gen/manifest.rktd.lock` to `.gitignore`.

## Requirements

The tools need the custom Racket 9.3 CS build this was written against. `lib/manifest.rkt` uses `racket/swisstable`, and the rules in SKILL.md also refer to `racket/sek`, `racket/omap` and `racket/compare`. None of these ship with upstream Racket, so on a stock install the modules fail to load.

Numbers from the switch to these structures (best of 3 runs, [bench/scalebench.rkt](bench/scalebench.rkt)):

| | before | after |
|---|---|---|
| `record-artifact!` × 800 | 8687 ms | 78 ms |
| `trace`, 20,000-node chain | 9.3 ms | 5.0 ms |
| test report, 50,000 cases | 3.6 ms | 1.3 ms |
| `trace`, 60×60 layered DAG | 13.9 ms | 14.7 ms |
| `check-manifest`, 800 files | 66 ms | 34 ms |

The DAG row is within run-to-run noise (a second run gave 13.3 ms). `check-manifest` got faster because each file is now hashed once per check: the benchmark asks for 2,400 hashes over 802 distinct files. Most of the `record-artifact!` gain comes from appending instead of rewriting the file, not from the data structure. `trace` keeps a plain list as its work stack: a `mutable-sek` was 3.4 times slower for pure push and pop.

## Install

```sh
git clone git@github.com:CutieDeng/how-to-generate-programs.git
ln -s "$PWD/how-to-generate-programs" ~/.claude/skills/how-to-generate-programs
cd how-to-generate-programs && raco make lib/*.rkt hooks/*.rkt bin/*.rkt tests/*.rkt
```

To turn on the hook, add this to `~/.claude/settings.json`:

```json
{"hooks": {"PreToolUse": [{"matcher": "Edit|Write|MultiEdit|NotebookEdit",
  "hooks": [{"type": "command",
             "command": "racket ~/.claude/skills/how-to-generate-programs/hooks/guard-generated.rkt"}]}]}}
```

## Using the tools

A generator registers its output after writing it. Paths are relative to the project root:

```racket
(require "path/to/how-to-generate-programs/lib/manifest.rkt")

(record-artifact! root
                  #:path "gen/l1/api.rktd"
                  #:stage 'l1-api
                  #:generator "tools/gen-api.rkt"
                  #:generator-version "1.0"
                  #:inputs '("data/api-schema.rktd"))

;; once, after the last stage
(compact-manifest! root)
```

Check a project. It prints a `manifest-check` datum and exits with 1 if any entry is not `ok`:

```sh
racket bin/check-manifest.rkt /path/to/project
```

Run the skill's own tests. This writes `reports/test-report.rktd` and a Markdown version generated from it. There are 37 cases right now and all of them pass.

```sh
racket tests/run.rkt
```

## Not done yet

- No adapters for pytest, gtest, `go test` and the like. The report format they should produce is specified, but nothing is implemented.
- Only tested with the custom Racket 9.3 CS build on macOS.

## License

MIT. See [LICENSE](LICENSE).

---

## 中文

这是一个 Claude Code skill，给以代码生成为核心的项目定编码规范。另外附带几个 Racket 小工具，把文档管不住的那几条规则落到检查上。

名字取自 *How to Design Programs*，但内容和 design recipe 无关。这里的思路是：人写数据和生成器，大部分代码由它们生成。

## 规范要求什么

- 编译器、宏、构建脚本、lint 都算项目代码。语言缺能力就去改它们，别在业务代码里绕。
- 每个事实（schema、接口、错误码）只用数据定义一次。同一个结构第三次出现时，写生成器。
- 生成按阶段跑：先检查数据，再分析，然后生成，最后检查产物。每一级都把数据落盘，能 diff，也能单独重跑。
- 代码分三层。最底下是纯函数；中间是组件，持有状态和缓存；最上面是编排层，负责配置组件、连接组件、跑 `main`。依赖只能往下指。
- 测试用 Racket 驱动，不写 shell 脚本。每次测试输出一份 `.rktd` 报告，每个用例一条记录，按层汇总。其他语言的测试框架也输出同样的 datum。

规则原文在 [SKILL.md](SKILL.md)，75 行。数据格式见 [reference/formats.md](reference/formats.md)。

## 生成产物的保护

"不要手改生成代码"这句话写起来容易，人和模型都经常不当回事。这里分三部分处理。

1. 路径约定。`gen/` 下的文件和名字形如 `*.gen.*` 的文件都算生成产物。
2. manifest。生成器写完文件后调用 `record-artifact!`，往 `gen/manifest.rktd` 末尾追加一条：阶段、生成器、输入哈希、产物哈希。流水线跑完后调用 `compact-manifest!`，去掉被覆盖的旧条目。输入可以是别的生成产物，生成器本身也可以是生成出来的，所以一个文件能沿着多级一路追到手写的源头。
3. 强制检查。`PreToolUse` hook 拦下 Claude 对生成路径的 Edit 和 Write，报错信息里直接列出应该去改哪些源文件。hook 看不到 `sed -i`，也看不到人在自己编辑器里的修改，所以另有 `bin/check-manifest.rkt` 重新算一遍哈希，报出被手改、已过期、缺失和未登记的文件。

hook 只在有 `gen/manifest.rktd` 的项目里起作用，其他项目直接放行，所以可以全局注册。在 macOS、Racket 9.3 CS、模块预编译的条件下，单次调用约 70 ms（10 次取中位数）。

生成器可以并行跑。`record-artifact!` 和 `compact-manifest!` 写之前先拿 `gen/manifest.rktd.lock` 的排他锁。锁单独放一个文件，是因为 compact 用 rename 覆盖 manifest，锁挂在 manifest 上会跟着旧文件一起失效。读的一方不加锁：rename 是原子的，`read-manifest` 碰到写了一半的最后一行会直接丢掉。[tests/concurrency.rkt](tests/concurrency.rkt) 用 6 个进程各追加 100 条，同时另一个进程 compact 10 次。没加锁时丢了 11 到 168 条，另有 10 到 30 条被两行交错拼成了哈希错误的条目，而所有进程的退出码都是 0。加锁之后 600 条一条不差。如果项目会提交 `gen/`，记得把 `gen/manifest.rktd.lock` 加进 `.gitignore`。

## 运行环境

工具依赖编写时使用的定制版 Racket 9.3 CS。`lib/manifest.rkt` 用到 `racket/swisstable`，SKILL.md 的规则里还提到 `racket/sek`、`racket/omap`、`racket/compare`。这些模块上游 Racket 都没有，装的是标准版的话，模块会加载失败。

换成这些数据结构前后的数字（3 次取最小值，[bench/scalebench.rkt](bench/scalebench.rkt)）：

| | 改前 | 改后 |
|---|---|---|
| `record-artifact!` 800 次 | 8687 ms | 78 ms |
| `trace`，2 万节点的链 | 9.3 ms | 5.0 ms |
| 测试报告，5 万个用例 | 3.6 ms | 1.3 ms |
| `trace`，60×60 分层 DAG | 13.9 ms | 14.7 ms |
| `check-manifest`，800 个文件 | 66 ms | 34 ms |

DAG 那一行的差异在两次运行之间的波动范围内（第二次运行是 13.3 ms）。`check-manifest` 变快是因为一次检查里每个文件只算一次哈希：基准里 2400 次哈希请求只涉及 802 个不同文件。`record-artifact!` 的提升主要来自把整文件重写改成追加，和数据结构关系不大。`trace` 的工作栈仍然用普通 list：只做 push 和 pop 时，`mutable-sek` 慢 3.4 倍。

## 安装

```sh
git clone git@github.com:CutieDeng/how-to-generate-programs.git
ln -s "$PWD/how-to-generate-programs" ~/.claude/skills/how-to-generate-programs
cd how-to-generate-programs && raco make lib/*.rkt hooks/*.rkt bin/*.rkt tests/*.rkt
```

要启用 hook，把下面这段加进 `~/.claude/settings.json`：

```json
{"hooks": {"PreToolUse": [{"matcher": "Edit|Write|MultiEdit|NotebookEdit",
  "hooks": [{"type": "command",
             "command": "racket ~/.claude/skills/how-to-generate-programs/hooks/guard-generated.rkt"}]}]}}
```

## 工具用法

生成器写完文件后登记产物，路径都相对项目根目录：

```racket
(require "path/to/how-to-generate-programs/lib/manifest.rkt")

(record-artifact! root
                  #:path "gen/l1/api.rktd"
                  #:stage 'l1-api
                  #:generator "tools/gen-api.rkt"
                  #:generator-version "1.0"
                  #:inputs '("data/api-schema.rktd"))

;; 最后一级跑完后调用一次
(compact-manifest! root)
```

检查一个项目。输出 `manifest-check` datum，只要有一项不是 `ok` 就以 1 退出：

```sh
racket bin/check-manifest.rkt /path/to/project
```

跑 skill 自己的测试，结果写到 `reports/test-report.rktd`，同目录下还有一份由它生成的 Markdown。目前 37 个用例，全部通过。

```sh
racket tests/run.rkt
```

## 还没做的

- 还没有 pytest、gtest、`go test` 这类框架的适配器。它们应该输出什么格式已经定了，代码一行没写。
- 只在 macOS 上的定制版 Racket 9.3 CS 测过。

## 许可证

MIT，见 [LICENSE](LICENSE)。
