# Racket 数据结构选型

工具链是定制版 Racket 9.3 CS，带有上游没有的数据结构。按访问模式选，替换前后都要实测（基准输出 datum，见 `bench/`）。

| 访问模式 | 用 |
|---|---|
| 可变哈希、局部 seen 集合 | `racket/swisstable` |
| 长序列的拼接、切分、随机访问 | `racket/sek`（持久 `sek`；局部构建用 `mutable-sek`） |
| 反复有序遍历或范围查询的映射 | `racket/omap`，比较器用 `racket/compare` 三值比较 |
| 纯 LIFO 栈、短列表 | 普通 list |

在本 skill 里实测过的结论：
- swisstable 建表约为 immutable hash 的 3 倍快，查找略快。
- 纯 push/pop 时 list 比 `mutable-sek` 快约 3 倍。
- omap 有序导出很快，但建表慢；只建一次、导出一次的场景，「哈希表 + sort」更快。
- 这几个模块的加载开销都在噪声范围内（几 ms）。
- 改算法的收益通常比换数据结构大，先看复杂度。
