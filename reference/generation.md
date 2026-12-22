# 代码生成与生成产物

## 流水线
- 分级：`数据定义 → 检查器（schema/类型/约束）→ 分析器（依赖/冲突/可达性）→ 生成器 → 产物检查器`。每级输入输出落盘为结构化数据，可单独运行。
- 用声明式描述编排（阶段、依赖、缓存键），不写成命令串。
- 生成器幂等；用 golden 产物比对测试。元代码（检查器、分析器、生成器）与业务代码同等测试和评审。

## 生成产物
- 路径约定：`gen/**` 或 `*.gen.*` 即生成产物。
- 登记：Racket 生成器 `(require "<skill>/lib/manifest.rkt")`，写完文件后调用 `record-artifact!`；流水线最后调用一次 `compact-manifest!`。写操作持文件锁，生成器可以并行。路径经 `normalize-rel` 规范化（`./a`、`a/../b` 只留一种写法，越出项目根报错），项目内的绝对路径也接受。
- 非 Racket 生成器：在项目里写桥接器（属于项目代码，不放进本 skill），例如让生成器输出产物清单 datum，再由项目内的 Racket 脚本逐条 `record-artifact!`。
- 多级：输入和生成器本身都可以是生成产物；沿 manifest 可追到手写源头，改源头后重跑。
- 检查：`racket <skill>/bin/check-manifest.rkt <项目根>`，报 modified / stale / missing / cycle / invalid / unregistered，有非 ok 项时 exit 1，用法错误 exit 2。放在流水线最后一级。
  - stale 会传递：上游登记产物非 ok 时，下游也记为 stale，detail 列出上游路径。
  - cycle：条目在依赖环上，无法追到手写源头；先拆掉环。环的下游记为 stale。
  - invalid：条目缺 generator、inputs 或 output-hash 的必需字段，多见于桥接器漏写哈希。
  - unregistered 扫描整个项目里的 `gen/**` 和 `*.gen.*`，跳过隐藏目录、`compiled`、`node_modules`，不进入目录符号链接；`check-root` 的 `#:skip-dir?` 可改。
- 项目提交 `gen/` 时，把 `gen/manifest.rktd.lock` 加进 `.gitignore`。

## hook（可选）
项目采用 manifest 后，在该项目的 `.claude/settings.json` 注册，拦截对生成路径的 Edit/Write：

```json
{"hooks": {"PreToolUse": [{"matcher": "Edit|Write|MultiEdit|NotebookEdit",
  "hooks": [{"type": "command",
             "command": "racket ~/.claude/skills/how-to-generate-programs/hooks/guard-generated.rkt"}]}]}}
```

不要全局注册：每次 Edit/Write 都会起一个 Racket 进程（约 70 ms），没有 manifest 的项目也一样付出这笔开销。
hook 看不到 `sed -i` 和编辑器里的修改，这些由检查器发现。manifest 损坏时 hook 仍按路径约定拦截。

## 并发协议
- 写者持 `gen/manifest.rktd.lock` 的排他锁；锁放在独立文件上，因为 compact 用 rename 替换 manifest。
- 前提：并行写者的产物路径互不重叠；同一阶段运行期间输入只读。哈希在锁外计算，违反前提时会登记旧哈希，检查器随后误报 modified 或 stale。
- 写者中途退出留下的半行，由下一个写者在持锁时截掉；对应产物需要重新登记，否则检查器会报非 ok。
- 读者不加锁：rename 是原子的；读到写了一半的末行时直接丢弃。
- 取锁超时默认约 2 秒，`current-manifest-lock-max-delay` 可调。网络文件系统上的文件锁未验证。
