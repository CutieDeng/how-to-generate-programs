#lang racket/base
;; 测试驱动：racket tests/run.rkt
;; 输出 reports/test-report.rktd 与 reports/test-report.md；有 fail/error 时 exit 1。
(require racket/list racket/file racket/port racket/runtime-path compiler/find-exe json
         "../lib/manifest.rkt" "../lib/report.rkt" "../lib/proc.rkt" "../bin/check-manifest.rkt"
         "concurrency.rkt")

(define-runtime-path here ".")
(define hook (simplify-path (build-path here 'up "hooks" "guard-generated.rkt")))
(define checker (simplify-path (build-path here 'up "bin" "check-manifest.rkt")))
(define report-dir (simplify-path (build-path here 'up "reports")))
(define racket-exe (find-exe))
(define repo-dir (simplify-path (build-path here 'up)))
;; 用例在模块实例化时执行，总耗时从这里算起
(define t-start (current-inexact-milliseconds))

;; ---------- 夹具 ----------

(define (put! root rel s)
  (define f (build-path root rel))
  (make-parent-directory* f)
  (call-with-output-file f #:exists 'truncate (λ (o) (write-string s o))))

;; 两级流水线，L2 的生成器本身也是生成产物：
;;   data/s.rktd, tools/g1.rkt            -> gen/l1/api.rktd
;;   data/g2-spec.rktd, tools/meta.rkt    -> gen/meta/g2.rkt
;;   gen/l1/api.rktd, data/s.rktd, gen/meta/g2.rkt -> gen/l2/client.rkt
(define (make-project)
  (define root (make-temporary-directory "htgp-test-~a"))
  (for ([rel '("data/s.rktd" "data/g2-spec.rktd" "tools/g1.rkt" "tools/meta.rkt")])
    (put! root rel (format ";; ~a\n" rel)))
  (put! root "gen/l1/api.rktd" "(api)\n")
  (record-artifact! root #:path "gen/l1/api.rktd" #:stage 'l1-api
                    #:generator "tools/g1.rkt" #:generator-version "1.0"
                    #:inputs '("data/s.rktd"))
  (put! root "gen/meta/g2.rkt" ";; generated generator\n")
  (record-artifact! root #:path "gen/meta/g2.rkt" #:stage 'meta
                    #:generator "tools/meta.rkt" #:generator-version "1.0"
                    #:inputs '("data/g2-spec.rktd"))
  (put! root "gen/l2/client.rkt" ";; client\n")
  (record-artifact! root #:path "gen/l2/client.rkt" #:stage 'l2-client
                    #:generator "gen/meta/g2.rkt" #:generator-version "1.0"
                    #:inputs '("gen/l1/api.rktd" "data/s.rktd"))
  root)

(define (with-project f)
  (define root (make-project))
  (dynamic-wind void (λ () (f root)) (λ () (delete-directory/files root))))

(define (statuses rep)
  (for/list ([i (cdr (assq 'items (cdr rep)))])
    (list (cadr (assq 'path i)) (cadr (assq 'status i)))))

;; 跑一个 racket 子进程（lib/proc.rkt，quick 级超时）：返回 (status stdout stderr)
(define (racket-run stdin-str . args)
  (run-proc racket-exe args #:stdin stdin-str #:timeout 'quick))

(define (hook-run input)
  (define r (racket-run (if (string? input) input (jsexpr->string input)) (path->string hook)))
  (define e (caddr r))
  (list (car r)
        (if (equal? (car r) 2) (read (open-input-string e)) e)))

(define (blocked-field d k) (cdr (assq k (cdr d))))

;; ---------- 用例 ----------

(define unit-cases
  (append
   (for/list ([c '(("gen/l1/a.rktd" #t) ("src/a.gen.rkt" #t) ("a.gen.c" #t)
                   ("src/a.rkt" #f) ("general/x.rkt" #f) ("src/gen.rkt" #f)
                   ("src/gen/a.rkt" #f) ("a.gen" #f))])
     (check-case (format "generated-path?/~a" (car c)) 'unit (cadr c)
                 (λ () (generated-path? (car c)))))
   (list
    (check-case "trace/multi-level-roots" 'unit
                '(("data/g2-spec.rktd" "data/s.rktd" "tools/g1.rkt" "tools/meta.rkt")
                  ("gen/l1/api.rktd" "gen/l2/client.rkt" "gen/meta/g2.rkt"))
                (λ ()
                  (define idx
                    (manifest-index
                     '(((path "gen/l1/api.rktd") (generator "tools/g1.rkt" "1") (inputs ("data/s.rktd" "h")))
                       ((path "gen/meta/g2.rkt") (generator "tools/meta.rkt" "1") (inputs ("data/g2-spec.rktd" "h")))
                       ((path "gen/l2/client.rkt") (generator "gen/meta/g2.rkt" "1")
                                                   (inputs ("gen/l1/api.rktd" "h") ("data/s.rktd" "h"))))))
                  (define-values (roots via) (trace idx "gen/l2/client.rkt"))
                  (list (sort roots string<?) (sort via string<?))))
    (check-case "trace/cycle-terminates" 'unit '(() ("a" "b"))
                (λ ()
                  (define idx (manifest-index '(((path "a") (inputs ("b" "h")))
                                                ((path "b") (inputs ("a" "h"))))))
                  (define-values (roots via) (trace idx "a"))
                  (list roots (sort via string<?))))
    (check-case "manifest-index/later-wins" 'unit '(2)
                (λ () (entry-ref (index-ref (manifest-index '(((path "x") (v 1)) ((path "x") (v 2)))) "x") 'v)))
    (check-case "parse-manifest/torn-tail-dropped" 'unit '("a" "b")
                (λ () (map entry-path (parse-manifest-bytes #"((path \"a\"))\n((path \"b\"))\n((path \"c\") (sta"))))
    (check-case "parse-manifest/complete-tail-kept" 'unit '("a" "b")
                (λ () (map entry-path (parse-manifest-bytes #"((path \"a\"))\n((path \"b\"))"))))
    (check-case "parse-manifest/empty" 'unit '()
                (λ () (parse-manifest-bytes #"")))
    (check-case "parse-manifest/corrupt-middle-raises" 'unit 'raised
                (λ () (with-handlers ([exn:fail:read? (λ (_) 'raised)])
                        (parse-manifest-bytes #"((path \"a\"))\n((path \"b\"\n((path \"c\"))\n"))))
    (check-case "manifest-internal-path?" 'unit '(#t #t #t #f #f)
                (λ () (map manifest-internal-path?
                           '("gen/manifest.rktd" "gen/manifest.rktd.lock" "gen/rkttmp123"
                             "gen/l1/manifest.rktd" "gen/a.rktd"))))
    (check-case "index-entries/sorted-dedup" 'unit '("a" "b" "c")
                (λ () (map entry-path
                           (index-entries (manifest-index '(((path "c")) ((path "a")) ((path "b")) ((path "a"))))))))
    (check-case "summarize/single-pass" 'unit
                '(((pass 2) (fail 1) (error 0) (skip 1))
                  ((unit (pass 1) (fail 1) (error 0) (skip 0))
                   (project (pass 0) (fail 0) (error 0) (skip 1))))
                (λ ()
                  (define-values (total per-level)
                    (summarize '(((level unit) (status pass)) ((level unit) (status fail))
                                 ((level project) (status skip)) ((level other) (status pass)))))
                  (list total per-level)))
    (check-case "normalize-rel/forms" 'unit '("gen/a.rkt" "gen/b/c" "gen/y" "a")
                (λ () (map normalize-rel '("./gen/a.rkt" "gen//b/./c" "gen/x/../y" "a"))))
    (check-case "normalize-rel/rejects" 'unit '(raised raised raised raised raised)
                (λ () (for/list ([p '("../a" "/abs" "" "." "a/..")])
                        (with-handlers ([exn:fail:contract? (λ (_) 'raised)]) (normalize-rel p)))))
    (check-case "readable-datum?" 'unit '(#t #t #t #f #f #f)
                (λ () (map readable-datum?
                           (list '(a "s" 1.5 #\x) (vector 1 2) (hash 'k 1)
                                 car (void) (string->path "/tmp")))))
    ;; cases 不含 ms；耗时移到 timing；去掉 meta/timing 后两次运行相同
    (check-case "report/stable-separates-timing" 'unit
                '(#f (("a" 1.5) ("b" 9.0)) #t (suite summary levels cases meta timing))
                (λ ()
                  (define (run ms1 date)
                    (report-datum "s" `(((id "a") (level unit) (status pass) (ms ,ms1)
                                         (expected 1) (actual 1) (diag #f))
                                        ((id "b") (level unit) (status fail) (ms 9.0)
                                         (expected 1) (actual 2) (diag #f)))
                                  #:meta `(meta (date ,date))))
                  (define r1 (run 1.5 "d1"))
                  (define r2 (run 7.0 "d2"))
                  (list (assq 'ms (car (cdr (assq 'cases (cdr r1)))))
                        (cdr (assq 'timing (cdr r1)))
                        (equal? (report-stable r1) (report-stable r2))
                        (map car (cdr r1)))))
    (check-case "report/markdown-lists-skip" 'unit '((skip 1) #t #t)
                (λ ()
                  (define rep (report-datum "s" (list (skip-case "x/y" 'unit "需要 GPU"))))
                  (define md (report->markdown rep))
                  (list (assq 'skip (cdr (assq 'summary (cdr rep))))
                        (regexp-match? #rx"x/y" md)
                        (regexp-match? #rx"需要 GPU" md)))))))

(define all-ok
  '(("gen/l1/api.rktd" ok) ("gen/l2/client.rkt" ok) ("gen/meta/g2.rkt" ok)))

(define component-cases
  (list
   (check-case "check/clean" 'component all-ok
               (λ () (with-project (λ (r) (statuses (check-root r))))))
   (check-case "check/modified-output" 'component
               '(("gen/l1/api.rktd" ok) ("gen/l2/client.rkt" modified) ("gen/meta/g2.rkt" ok))
               (λ () (with-project (λ (r) (put! r "gen/l2/client.rkt" "hand edit\n")
                                     (statuses (check-root r))))))
   (check-case "check/stale-input" 'component
               '(("gen/l1/api.rktd" stale) ("gen/l2/client.rkt" stale) ("gen/meta/g2.rkt" ok))
               (λ () (with-project (λ (r) (put! r "data/s.rktd" "changed\n")
                                     (statuses (check-root r))))))
   (check-case "check/stale-generator" 'component
               '(("gen/l1/api.rktd" ok) ("gen/l2/client.rkt" stale) ("gen/meta/g2.rkt" stale))
               (λ () (with-project (λ (r) (put! r "tools/meta.rkt" "changed\n")
                                     (statuses (check-root r))))))
   ;; 传递性 stale：client 自身记录的哈希都对，因上游 g2 stale 而 stale，detail 为上游路径
   (check-case "check/stale-transitive-detail" 'component '(stale "gen/meta/g2.rkt")
               (λ () (with-project
                      (λ (r)
                        (put! r "tools/meta.rkt" "changed\n")
                        (define it (for/first ([i (cdr (assq 'items (cdr (check-root r))))]
                                               #:when (equal? (cadr (assq 'path i)) "gen/l2/client.rkt"))
                                     i))
                        (list (cadr (assq 'status it)) (cadr (assq 'detail it)))))))
   ;; 4 级链 data/root -> c0 -> c1 -> c2 -> c3：改 root 后 c0 直接 stale，c1..c3 逐级传递
   (check-case "check/stale-transitive-chain" 'component
               '(("gen/c0" stale "data/root") ("gen/c1" stale "gen/c0")
                 ("gen/c2" stale "gen/c1") ("gen/c3" stale "gen/c2"))
               (λ ()
                 (define r (make-temporary-directory "htgp-test-~a"))
                 (dynamic-wind
                  void
                  (λ ()
                    (put! r "data/root" "r\n")
                    (put! r "tools/g.rkt" "g\n")
                    (for ([i 4])
                      (define p (format "gen/c~a" i))
                      (put! r p (format "~a\n" i))
                      (record-artifact! r #:path p #:stage 'c #:generator "tools/g.rkt"
                                        #:generator-version "1"
                                        #:inputs (list (if (zero? i) "data/root" (format "gen/c~a" (sub1 i))))))
                    (put! r "data/root" "changed\n")
                    (for/list ([i (cdr (assq 'items (cdr (check-root r))))])
                      (list (cadr (assq 'path i)) (cadr (assq 'status i)) (cadr (assq 'detail i)))))
                  (λ () (delete-directory/files r)))))
   ;; gen/ 之外的 *.gen.* 也查；隐藏目录、compiled、node_modules 跳过
   (check-case "check/unregistered-outside-gen" 'component
               (append all-ok '(("src/foo.gen.rkt" unregistered)))
               (λ () (with-project
                      (λ (r)
                        (for ([rel '("src/foo.gen.rkt" ".git/x.gen.rkt" "src/compiled/y.gen.zo"
                                     "node_modules/z.gen.js" "src/plain.rkt")])
                          (put! r rel "x\n"))
                        (statuses (check-root r))))))
   ;; 路径写法不同但指向同一文件：规范化后与原条目同 path，索引中只有 3 条，检查全 ok
   (check-case "record/normalizes-paths" 'component
               '("gen/l1/api.rktd" "tools/g1.rkt" (("data/s.rktd")) 3 #t)
               (λ () (with-project
                      (λ (r)
                        (define e (record-artifact! r #:path "./gen/l1/api.rktd" #:stage 'l1-api
                                                    #:generator (path->string (build-path r "tools/g1.rkt"))
                                                    #:generator-version "1.0"
                                                    #:inputs '("data/../data/s.rktd")))
                        (define idx (manifest-index (read-manifest r)))
                        (list (entry-path e) (car (entry-ref e 'generator))
                              (map (λ (i) (list (car i))) (entry-ref e 'inputs))
                              (index-count idx)
                              (equal? (statuses (check-root r)) all-ok))))))
   (check-case "check-case/unreadable-actual" 'component '(error #f #t)
               (λ ()
                 (define c (check-case "inner" 'unit 1 (λ () car)))
                 (list (cadr (assq 'status c)) (cadr (assq 'actual c))
                       (regexp-match? #rx"不可 read" (cadr (assq 'diag c))))))
   (check-case "write-report!/rejects-unreadable" 'component '(raised #f)
               (λ ()
                 (define d (make-temporary-directory "htgp-test-~a"))
                 (dynamic-wind
                  void
                  (λ ()
                    (define rep (report-datum "s" (list `((id "a") (level unit) (status pass)
                                                          (expected 1) (actual ,car) (diag #f)))))
                    (list (with-handlers ([exn:fail:contract? (λ (_) 'raised)])
                            (write-report! rep d "r"))
                          (file-exists? (build-path d "r.rktd"))))
                  (λ () (delete-directory/files d)))))
   (check-case "check/unregistered" 'component
               (append all-ok '(("gen/l1/extra.rktd" unregistered)))
               (λ () (with-project (λ (r) (put! r "gen/l1/extra.rktd" "x\n")
                                     (statuses (check-root r))))))
   (check-case "check/missing-input" 'component
               '(("gen/l1/api.rktd" missing) ("gen/l2/client.rkt" missing) ("gen/meta/g2.rkt" ok))
               (λ () (with-project (λ (r) (delete-file (build-path r "data/s.rktd"))
                                     (statuses (check-root r))))))
   ;; 重复登记：只追加；索引取最后一条；检查器报 superseded；压缩后去重、排序、检查仍全 ok
   (check-case "record/append-then-compact" 'component
               '(4 "1.1" 1 4 3 0 ("gen/l1/api.rktd" "gen/l2/client.rkt" "gen/meta/g2.rkt") #t)
               (λ () (with-project
                      (λ (r)
                        (record-artifact! r #:path "gen/l1/api.rktd" #:stage 'l1-api
                                          #:generator "tools/g1.rkt" #:generator-version "1.1"
                                          #:inputs '("data/s.rktd"))
                        (define n-before (length (read-manifest r)))
                        (define ver (cadr (entry-ref (index-ref (manifest-index (read-manifest r))
                                                                "gen/l1/api.rktd")
                                                     'generator)))
                        (define (superseded) (cadr (assq 'superseded (cdr (assq 'summary (cdr (check-root r)))))))
                        (define sup-before (superseded))
                        (define-values (a b) (compact-manifest! r))
                        (list n-before ver sup-before a b (superseded)
                              (map entry-path (read-manifest r))
                              (equal? (statuses (check-root r)) all-ok))))))
   ;; 夹具共 10 次哈希请求（l1: 3, meta: 3, l2: 4），涉及 7 个不同文件
   (check-case "check/hash-cache-dedup" 'component '(#t 7)
               (λ () (with-project
                      (λ (r)
                        (define cache (make-hash-cache))
                        (list (equal? (statuses (check-root r #:hash-cache cache)) all-ok)
                              (hash-cache-count cache))))))
   ;; 子进程 stderr 200 KB（超过管道缓冲）时 run-proc 不死锁
   (check-case "proc/large-stderr" 'component '(0 0 200000)
               (λ ()
                 (define res (racket-run "" "-l" "racket/base" "-e"
                                       "(void (write-bytes (make-bytes 200000 65) (current-error-port)))"))
                 (list (car res) (string-length (cadr res)) (string-length (caddr res)))))
   ;; 子进程不读 stdin、写入 300 KB 时不卡在写入上
   (check-case "proc/unread-large-stdin" 'component 0
               (λ () (car (run-proc racket-exe '("-l" "racket/base" "-e" "(void)")
                                    #:stdin (make-string 300000 #\x) #:timeout 'quick))))
   ;; 超时：子进程 sleep 30 秒，1 秒超时 -> 'timeout，且 5 秒内返回
   (check-case "proc/timeout-kills" 'component '(timeout #t)
               (λ ()
                 (define t0 (current-inexact-milliseconds))
                 (define r (run-proc racket-exe '("-l" "racket/base" "-e" "(sleep 30)") #:timeout 1))
                 (list (car r) (< (- (current-inexact-milliseconds) t0) 5000))))
   (check-case "proc/timeout-tiers" 'component '(5 30 120 1800 2.5 raised)
               (λ () (append (map timeout-seconds '(probe quick standard long 2.5))
                             (list (with-handlers ([exn:fail:contract? (λ (_) 'raised)])
                                     (timeout-seconds 'forever))))))
   ;; check-case 自身超时：用例 sleep 5 秒，0.5 秒超时 -> error，诊断含「超时」
   (check-case "check-case/timeout" 'component '(error #t)
               (λ ()
                 (define c (check-case "inner" 'unit 1 (λ () (sleep 5) 1) #:timeout 0.5))
                 (list (cadr (assq 'status c))
                       (regexp-match? #rx"超时" (cadr (assq 'diag c))))))))

(define (edit-input root rel #:tool [tool "Edit"])
  (hasheq 'hook_event_name "PreToolUse" 'tool_name tool 'cwd (path->string root)
          'tool_input (hasheq 'file_path (path->string (build-path root rel)))))

(define pipeline-cases
  (list
   (check-case "hook/block-generated" 'pipeline
               '(2 generated-artifact l2-client
                   ("data/g2-spec.rktd" "data/s.rktd" "tools/g1.rkt" "tools/meta.rkt"))
               (λ () (with-project
                      (λ (r)
                        (define res (hook-run (edit-input r "gen/l2/client.rkt")))
                        (define d (cadr res))
                        (list (car res) (car (blocked-field d 'reason)) (car (blocked-field d 'stage))
                              (sort (blocked-field d 'roots) string<?))))))
   (check-case "hook/allow-source" 'pipeline 0
               (λ () (with-project (λ (r) (car (hook-run (edit-input r "data/s.rktd")))))))
   (check-case "hook/block-new-unregistered" 'pipeline '(2 unregistered-generated-path)
               (λ () (with-project
                      (λ (r)
                        (define res (hook-run (edit-input r "src/new.gen.rkt" #:tool "Write")))
                        (list (car res) (car (blocked-field (cadr res) 'reason)))))))
   (check-case "hook/relative-path-with-cwd" 'pipeline 2
               (λ () (with-project
                      (λ (r)
                        (car (hook-run (hasheq 'tool_name "Edit" 'cwd (path->string r)
                                               'tool_input (hasheq 'file_path "gen/l1/api.rktd"))))))))
   (check-case "hook/no-manifest-allows" 'pipeline 0
               (λ ()
                 (define r (make-temporary-directory "htgp-test-~a"))
                 (dynamic-wind void
                               (λ () (car (hook-run (edit-input r "gen/x.rktd"))))
                               (λ () (delete-directory/files r)))))
   (check-case "hook/bad-json-nonblocking" 'pipeline 1
               (λ () (car (hook-run "{not json"))))
   (check-case "checker-cli/exit-and-datum" 'pipeline '(1 manifest-check (modified 1))
               (λ () (with-project
                      (λ (r)
                        (put! r "gen/l1/api.rktd" "hand edit\n")
                        (define res (racket-run "" (path->string checker) (path->string r)))
                        (define d (read (open-input-string (cadr res))))
                        (list (car res) (car d) (assq 'modified (cdr (assq 'summary (cdr d)))))))))
   (check-case "checker-cli/usage" 'pipeline '(2 #t 2)
               (λ ()
                 (define a (racket-run "" (path->string checker)))
                 (define b (racket-run "" (path->string checker) "/nonexistent/htgp"))
                 (list (car a) (regexp-match? #rx"用法" (caddr a)) (car b))))
   ;; 2000 级链：输出被截断，总数保留，stderr 不超过 4 KB
   (check-case "hook/long-chain-capped" 'pipeline '(2 1 ("data/root") 2000 10 #t)
               (λ ()
                 (define r (make-temporary-directory "htgp-test-~a"))
                 (dynamic-wind
                  void
                  (λ ()
                    (put! r "gen/manifest.rktd"
                          (apply string-append
                                 (for/list ([i 2000])
                                   (format "~s\n"
                                           `((path ,(format "gen/c~a" i)) (stage s)
                                             (inputs (,(if (zero? i) "data/root" (format "gen/c~a" (sub1 i))) "h"))
                                             (output-hash "h"))))))
                    (define res (racket-run (jsexpr->string (edit-input r "gen/c1999")) (path->string hook)))
                    (define d (read (open-input-string (caddr res))))
                    (list (car res)
                          (car (blocked-field d 'roots-total))
                          (blocked-field d 'roots)
                          (car (blocked-field d 'via-total))
                          (length (blocked-field d 'via))
                          (< (bytes-length (string->bytes/utf-8 (caddr res))) 4096)))
                  (λ () (delete-directory/files r)))))
   ;; 锁文件与 compact 临时文件不算 unregistered
   (check-case "check/ignores-lock-and-tmp" 'pipeline all-ok
               (λ () (with-project
                      (λ (r)
                        (put! r "gen/manifest.rktd.lock" "")
                        (put! r "gen/rkttmp1797" "")
                        (statuses (check-root r))))))
   ;; 6 进程 × 100 条（单行约 5 KB）并发追加，同时 compact 10 次：退出码全 0，600 条全部登记且 ok
   (check-case "concurrency/append-and-compact" 'pipeline
               `(#t ,(* n-writers n-per-writer) ,(* n-writers n-per-writer) 0)
               (λ ()
                 (define d (cdr (run-concurrency)))
                 (define (f k) (cadr (assq k d)))
                 (list (andmap (λ (c) (equal? c 0)) (cdr (assq 'exit-codes d)))
                       (f 'unique) (f 'ok) (f 'unregistered))))))

(module+ main
  (define cases (append unit-cases component-cases pipeline-cases))
  (define meta (collect-meta repo-dir #:total-ms (round (- (current-inexact-milliseconds) t-start))))
  (define rep (report-datum "how-to-generate-programs" cases #:meta meta))
  (write-report! rep report-dir "test-report")
  (display (report->markdown rep))
  (newline)
  (exit (if (report-failed? rep) 1 0)))
