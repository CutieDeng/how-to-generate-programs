# how-to-generate-programs

[中文](#中文)

A Claude Code skill with coding conventions for projects built around code generation, plus a few Racket tools that enforce the rules a document can't.

The name borrows from *How to Design Programs*, but this isn't about the design recipe. The idea is that you write data and generators, and most of the code comes out of them.

## What the skill asks for

- The compiler, macros, build scripts and linters are project code. Change them when the language is missing something, instead of working around it in application code.
- Each fact (a schema, an interface, an error code) is defined once, as data. If a structure shows up a third time, write a generator for it.
- Generation runs as a staged pipeline: check the data, analyze it, generate, check the output. Each stage writes data to disk that you can diff and rerun on its own.
- Code has three layers. Pure functions at the bottom, components in the middle that own state and caches, and an orchestration layer on top that configures components, connects them and runs `main`. Dependencies point downward only.
- Tests are driven from Racket, not shell scripts, and every subprocess has a timeout. A test run produces a `.rktd` report with one record per case, rolled up by layer. Test frameworks in other languages are expected to emit the same datum.

## Layout

The skill is meant for everyday development, so it loads often. [SKILL.md](SKILL.md) holds only the core rules, around 2 KB. The details sit in `reference/` and are read when a task needs them:

- [generation.md](reference/generation.md): pipelines, the manifest, the hook
- [testing.md](reference/testing.md): test drivers, subprocess timeouts, other languages
- [racket-ds.md](reference/racket-ds.md): which data structure to pick
- [formats.md](reference/formats.md): the datum formats

## Keeping generated files generated

"Don't edit generated code" is easy to write down and easy to ignore, for people and for models. The skill handles it in three parts.

1. A path convention. Anything under `gen/` or named `*.gen.*` is generated.
2. A manifest. After writing a file, a generator calls `record-artifact!`, which appends an entry to `gen/manifest.rktd` with the stage, the generator, input hashes and the output hash. `compact-manifest!` drops superseded entries once the pipeline is done. Inputs and even generators can be generated files themselves, so a file can be traced back through several stages to the hand-written sources.
3. Enforcement. An optional `PreToolUse` hook blocks Claude's Edit and Write on generated paths, and its error message lists the source files to change instead. The hook can't see `sed -i` or a person editing in their own editor, so `bin/check-manifest.rkt` rehashes everything and reports files that are modified, stale, missing or unregistered, along with dependency cycles and incomplete entries.

Register the hook per project, in the project's `.claude/settings.json`, once that project uses a manifest. Each call starts a Racket process, which costs tens of milliseconds, so registering it globally would slow down every edit in every project.

Generators written in other languages need a small bridge inside the project that calls `record-artifact!`. Bridges and test adapters belong to the project, not to this skill.

Generators can run in parallel. `record-artifact!` and `compact-manifest!` take an exclusive lock on `gen/manifest.rktd.lock`, a separate file, because compaction replaces the manifest by renaming over it. Readers don't lock: the rename is atomic, and `read-manifest` drops a half-written last line. [tests/concurrency.rkt](tests/concurrency.rkt) runs several processes appending at once while another compacts. Without the lock, a sizable share of entries went missing and some came back with the wrong hash, spliced from two interleaved lines, while every process still exited with 0. With the lock, every entry comes back intact. If you commit `gen/`, add `gen/manifest.rktd.lock` to `.gitignore`.

## Requirements

The tools need the custom Racket 9.3 CS build this was written against. `lib/manifest.rkt` uses `racket/swisstable`, and the data structure guide also covers `racket/sek`, `racket/omap` and `racket/compare`. None of these ship with upstream Racket, so on a stock install the modules fail to load.

Rough effect of the performance work ([bench/scalebench.rkt](bench/scalebench.rkt) reproduces it):

- Registering hundreds of artifacts went from seconds to tens of milliseconds, mostly from appending instead of rewriting the manifest.
- Checking a manifest got roughly twice as fast once each file is hashed only once per check.
- Tracing long chains and summarizing large test reports got about twice as fast after moving to the custom data structures.

## Install

```sh
git clone git@github.com:CutieDeng/how-to-generate-programs.git
ln -s "$PWD/how-to-generate-programs" ~/.claude/skills/how-to-generate-programs
cd how-to-generate-programs && raco make lib/*.rkt hooks/*.rkt bin/*.rkt tests/*.rkt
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

Run a subprocess with a timeout tier (`probe`, `quick`, `standard`, `long`) or a number of seconds:

```racket
(require "path/to/how-to-generate-programs/lib/proc.rkt")
(run-proc "/usr/bin/git" '("status" "--porcelain") #:timeout 'probe)
;; => (list exit-code-or-'timeout stdout stderr)
```

Run the skill's own tests. This writes `reports/test-report.rktd`, with commit, platform and timing metadata, and a Markdown version generated from it. The suite has a few dozen cases and takes a few seconds.

```sh
racket tests/run.rkt
```

## Not done yet

- Only tested with the custom Racket 9.3 CS build on macOS, on a local file system. File locks on network file systems are untested.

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
- 测试用 Racket 驱动，不写 shell 脚本，子进程一律带超时。每次测试输出一份 `.rktd` 报告，每个用例一条记录，按层汇总。其他语言的测试框架也输出同样的 datum。

## 文件组织

这个 skill 日常开发都会用到，加载很频繁。所以 [SKILL.md](SKILL.md) 只放核心规则，2 KB 左右。细则放在 `reference/` 下，任务需要时才读：

- [generation.md](reference/generation.md)：流水线、manifest、hook
- [testing.md](reference/testing.md)：测试驱动、子进程超时、其他语言
- [racket-ds.md](reference/racket-ds.md)：数据结构怎么选
- [formats.md](reference/formats.md)：各种 datum 的格式

## 生成产物的保护

"不要手改生成代码"这句话写起来容易，人和模型都经常不当回事。这里分三部分处理。

1. 路径约定。`gen/` 下的文件和名字形如 `*.gen.*` 的文件都算生成产物。
2. manifest。生成器写完文件后调用 `record-artifact!`，往 `gen/manifest.rktd` 末尾追加一条：阶段、生成器、输入哈希、产物哈希。流水线跑完后调用 `compact-manifest!`，去掉被覆盖的旧条目。输入可以是别的生成产物，生成器本身也可以是生成出来的，所以一个文件能沿着多级一路追到手写的源头。
3. 强制检查。可选的 `PreToolUse` hook 拦下 Claude 对生成路径的 Edit 和 Write，报错信息里直接列出应该去改哪些源文件。hook 看不到 `sed -i`，也看不到人在自己编辑器里的修改，所以另有 `bin/check-manifest.rkt` 重新算一遍哈希，报出被手改、已过期、缺失和未登记的文件，以及依赖环和字段不全的条目。

hook 按项目注册：某个项目用上 manifest 之后，写进那个项目的 `.claude/settings.json`。每次调用都要起一个 Racket 进程，耗时几十毫秒，全局注册会拖慢所有项目的每一次编辑。

其他语言写的生成器，需要在项目里写一个小桥接器去调用 `record-artifact!`。桥接器和测试适配器都属于项目，不放进这个 skill。

生成器可以并行跑。`record-artifact!` 和 `compact-manifest!` 写之前先拿 `gen/manifest.rktd.lock` 的排他锁。锁单独放一个文件，是因为 compact 用 rename 覆盖 manifest，锁挂在 manifest 上会跟着旧文件一起失效。读的一方不加锁：rename 是原子的，`read-manifest` 碰到写了一半的最后一行会直接丢掉。[tests/concurrency.rkt](tests/concurrency.rkt) 让多个进程同时追加，另一个进程同时 compact。没加锁时，相当一部分条目丢了，还有一些被两行交错拼成了哈希错误的条目，而所有进程的退出码都是 0。加锁之后一条不差。如果项目会提交 `gen/`，记得把 `gen/manifest.rktd.lock` 加进 `.gitignore`。

## 运行环境

工具依赖编写时使用的定制版 Racket 9.3 CS。`lib/manifest.rkt` 用到 `racket/swisstable`，数据结构选型指南里还涉及 `racket/sek`、`racket/omap`、`racket/compare`。这些模块上游 Racket 都没有，装的是标准版的话，模块会加载失败。

性能优化的大致效果（可以用 [bench/scalebench.rkt](bench/scalebench.rkt) 复现）：

- 登记几百个产物，从秒级降到几十毫秒，主要是因为把整文件重写改成了追加。
- 一次检查里每个文件只算一次哈希后，检查 manifest 快了约一倍。
- 换成定制数据结构后，追溯长链和汇总大测试报告快了约一倍。

## 安装

```sh
git clone git@github.com:CutieDeng/how-to-generate-programs.git
ln -s "$PWD/how-to-generate-programs" ~/.claude/skills/how-to-generate-programs
cd how-to-generate-programs && raco make lib/*.rkt hooks/*.rkt bin/*.rkt tests/*.rkt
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

带超时跑子进程，超时可以选档位（`probe`、`quick`、`standard`、`long`），也可以直接给秒数：

```racket
(require "path/to/how-to-generate-programs/lib/proc.rkt")
(run-proc "/usr/bin/git" '("status" "--porcelain") #:timeout 'probe)
;; => (list 退出码或'timeout stdout stderr)
```

跑 skill 自己的测试，结果写到 `reports/test-report.rktd`，里面带 commit、平台和耗时等元数据，同目录下还有一份由它生成的 Markdown。用例有几十个，跑完几秒钟。

```sh
racket tests/run.rkt
```

## 还没做的

- 只在 macOS 本地文件系统、定制版 Racket 9.3 CS 上测过。网络文件系统上的文件锁没有测。

## 许可证

MIT，见 [LICENSE](LICENSE)。
