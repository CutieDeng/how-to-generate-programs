# datum 格式

所有机器可读产物都是 racket datum（`.rktd`），可用 `read` 读回。字符串只用 `\\ \" \n \t \uXXXX` 转义。

## manifest 条目（`gen/manifest.rktd`）

每行一条，追加写入，同 path 后者覆盖。由 `record-artifact!` 写，不要手写。

```racket
((path "gen/l2/client.rkt")
 (stage l2-client)
 (generator "gen/meta/g2.rkt" "1.0" "sha256:…")   ; 路径 版本 文件哈希
 (inputs ("gen/l1/api.rktd" "sha256:…") ("data/s.rktd" "sha256:…"))
 (output-hash "sha256:…"))
```

## test-report（`lib/report.rkt`）

```racket
(test-report
 (suite "name")
 (summary (pass N) (fail N) (error N) (skip N))
 (levels (unit (pass N) …) (component …) (pipeline …) (project …))
 (cases
  ((id "a/b") (level unit) (status pass|fail|error|skip)
   (expected <datum>) (actual <datum>) (diag #f|"text"))   ; skip 时 diag 为原因
  …)
 ;; 以下每次运行都会变；report-stable 去掉它们后可 diff
 (meta (commit "…"|#f) (dirty #t|#f) (racket "9.3.38") (vm chez-scheme)
       (os macosx) (arch aarch64) (date "2026-12-19T19:01:21") (total-ms N))   ; 可省略
 (timing ("a/b" 0.12) …))                                  ; 各用例毫秒
```

适配器可以在用例记录里带 `(ms N)`，`report-datum` 会把它移到 timing。

层级固定为 `unit` / `component` / `pipeline` / `project`，对应纯计算层 / 组件层 / 编排层 / 全项目。

## manifest-check（`bin/check-manifest.rkt`）

```racket
(manifest-check
 (summary (ok N) (modified N) (stale N) (missing N)
          (cycle N) (invalid N) (unregistered N)
          (superseded N))   ; 被同 path 后续条目覆盖的旧条目数，>0 时可 compact
 (items ((path "gen/…") (status ok|modified|stale|missing|cycle|invalid|unregistered)
         (detail <rel-path> …)) …))
;; detail：missing 为缺失的文件；stale 为哈希变了的直接依赖，或非 ok 的上游登记产物；
;;         cycle 为环内的直接依赖；invalid 为缺失或格式不对的字段名（符号）
```

## blocked-edit（hook 写到 stderr，exit 2）

```racket
(blocked-edit
 (path "gen/l2/client.rkt")
 (reason generated-artifact|unregistered-generated-path|manifest-internal|manifest-unreadable)
 (stage l2-client)
 (roots-total N)
 (roots "data/s.rktd" "tools/g1.rkt" …)          ; 应修改的手写源头，最多 20 项
 (unregistered-in-chain-total N)
 (unregistered-in-chain …)                       ; 链上属于生成路径却未登记的文件，最多 20 项
 (via-total N)
 (via "gen/l2/client.rkt" "gen/l1/api.rktd" …)   ; 途经的生成产物，最多 10 项
 (hint "…"))
```
