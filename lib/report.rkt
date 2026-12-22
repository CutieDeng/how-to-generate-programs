#lang racket/base
;; 结构化测试报告：用例记录 -> test-report datum -> .rktd / .md
;; 格式见 reference/formats.md。其他语言的测试框架通过适配器输出同一 datum。
(require racket/list racket/string racket/pretty racket/file racket/fixnum racket/date
         "proc.rkt")
(provide check-case skip-case readable-datum?
         summarize report-datum report-stable report->markdown write-report! report-failed?
         collect-meta)

(define levels '(unit component pipeline project))
(define statuses '(pass fail error skip))

;; v 经 write 再 read 后与自身 equal?。
;; procedure、非 prefab struct、void、path、可变 hash 不满足；带环的 vector/box 满足（打印为 #0= 形式）。
(define (readable-datum? v)
  (with-handlers ([exn:fail? (λ (_) #f)])
    (define in (open-input-string (format "~s" v)))
    (define r (read in))
    (and (eof-object? (read in)) (equal? r v))))

;; 运行一个用例。actual-thunk 返回实际值（须为可 read 回来的 datum）。
;; expected 或 actual 不可回读时记为 error，在记录中置 #f，诊断里给出其打印形式。
;; #:timeout 取 lib/proc.rkt 的分级（默认 standard）或秒数；超时记为 error，诊断写明秒数。
;; 每个用例在独立 custodian 中运行，结束后关闭：用例留下的线程、端口、子进程（含其进程组）都会回收，
;; 所以用例之间不能共享在用例内部创建的这类资源。
;; 超时先向用例线程发 break，最多等 2 秒让 dynamic-wind 清理执行（删临时目录等），再关闭 custodian。
(define (check-case id level expected actual-thunk
                    #:same? [same? equal?]
                    #:timeout [tier 'standard])
  (define secs (timeout-seconds tier))
  (define t0 (current-inexact-milliseconds))
  (define expected-ok? (readable-datum? expected))
  (define result (box #f))
  (define cust (make-custodian))
  (define th
    (parameterize ([current-custodian cust]
                   [current-subprocess-custodian-mode 'kill]
                   [subprocess-group-enabled #t])
      (thread
       (λ ()
         (set-box! result
                   (with-handlers ([(λ (_) #t)
                                    (λ (e) (list 'error #f (if (exn? e) (exn-message e) (format "~s" e))))])
                     (define a (actual-thunk))
                     (cond
                       [(not expected-ok?)
                        (list 'error #f (format "expected 不可 read 回读：~s" expected))]
                       [(not (readable-datum? a))
                        (list 'error #f (format "actual 不可 read 回读：~s" a))]
                       [else (list (if (same? expected a) 'pass 'fail) a #f)])))))))
  (define r
    (dynamic-wind
     void
     (λ ()
       (cond
         [(sync/timeout secs (thread-dead-evt th))
          (or (unbox result) (list 'error #f "用例线程被终止，没有结果"))]
         [else
          (break-thread th)
          (sync/timeout 2 (thread-dead-evt th))
          (list 'error #f (format "超时：~a 秒" secs))]))
     (λ () (custodian-shutdown-all cust))))
  `((id ,id) (level ,level) (status ,(car r))
    (ms ,(/ (round (* 100 (- (current-inexact-milliseconds) t0))) 100.0))
    (expected ,(and expected-ok? expected)) (actual ,(cadr r)) (diag ,(caddr r))))

;; 跳过的用例：reason 为字符串，写入 diag
(define (skip-case id level reason)
  `((id ,id) (level ,level) (status skip) (ms 0.0) (expected #f) (actual #f) (diag ,reason)))

;; 运行环境元数据。dir 为被测仓库目录；git 不可用或不在仓库中时 commit/dirty 为 #f。
(define (collect-meta dir #:total-ms [total-ms #f])
  (define git (find-executable-path "git"))
  (define (git-out . args)
    (and git
         (let ([r (run-proc git (list* "-C" (path->string dir) args) #:timeout 'probe)])
           (and (equal? (car r) 0) (string-trim (cadr r))))))
  (define commit (git-out "rev-parse" "HEAD"))
  (define porcelain (and commit (git-out "status" "--porcelain")))
  `(meta
    (commit ,commit)
    (dirty ,(and porcelain (not (string=? porcelain ""))))
    (racket ,(version))
    (vm ,(system-type 'vm))
    (os ,(system-type 'os*))
    (arch ,(system-type 'arch))
    (date ,(parameterize ([date-display-format 'iso-8601])
             (date->string (seconds->date (current-seconds)) #t)))
    (total-ms ,total-ms)))

(define (field c k) (cadr (assq k c)))

(define (level-index l)
  (case l [(unit) 0] [(component) 1] [(pipeline) 2] [(project) 3] [else #f]))
(define (status-index s)
  (case s [(pass) 0] [(fail) 1] [(error) 2] [(skip) 3] [else #f]))

;; 单遍计数：4 层级 × 4 状态 = 16 格 fxvector，外加 4 格合计。
;; 层级不在 levels 内的用例只计入合计。
(define (summarize cases)
  (define grid (make-fxvector 16 0))
  (define total (make-fxvector 4 0))
  (for ([c (in-list cases)])
    (define s (status-index (field c 'status)))
    (when s
      (fxvector-set! total s (fx+ 1 (fxvector-ref total s)))
      (define l (level-index (field c 'level)))
      (when l
        (define k (fx+ (fx* l 4) s))
        (fxvector-set! grid k (fx+ 1 (fxvector-ref grid k))))))
  (define (counts get)
    (for/list ([s (in-list statuses)] [i (in-naturals)]) (list s (get i))))
  (values (counts (λ (i) (fxvector-ref total i)))
          (for/list ([l (in-list levels)] [li (in-naturals)]
                     #:unless (for/and ([i 4]) (fx= 0 (fxvector-ref grid (fx+ (fx* li 4) i)))))
            (cons l (counts (λ (i) (fxvector-ref grid (fx+ (fx* li 4) i))))))))

;; meta：collect-meta 的结果，或 #f（不带元数据）
;; 每次运行都会变的内容（meta、各用例耗时）放在末尾的 meta / timing 节；
;; cases 里不含 ms，同样的代码和输入产出同样的 suite/summary/levels/cases。
(define (report-datum suite cases #:meta [meta #f])
  (define-values (total per-level) (summarize cases))
  `(test-report
    (suite ,suite)
    (summary ,@total)
    (levels ,@per-level)
    (cases ,@(for/list ([c (in-list cases)])
               (filter (λ (kv) (not (eq? (car kv) 'ms))) c)))
    ,@(if meta (list meta) '())
    (timing ,@(for/list ([c (in-list cases)] #:when (assq 'ms c))
                (list (field c 'id) (field c 'ms))))))

;; 去掉 meta 和 timing，只留确定性部分，用于两次运行之间 diff
(define (report-stable rep)
  (cons (car rep) (filter (λ (sec) (not (memq (car sec) '(meta timing)))) (cdr rep))))

(define (report-failed? rep)
  (define s (cdr (assq 'summary (cdr rep))))
  (> (+ (cadr (assq 'fail s)) (cadr (assq 'error s))) 0))

;; 诊断占 Markdown 列表的一行，换行替换为 " / "
(define (one-line s) (string-join (string-split s #rx"[\r\n]+") " / "))

;; 人读版只由 datum 生成
(define (report->markdown rep)
  (define body (cdr rep))
  (define (sec k) (cdr (assq k body)))
  (define (row name counts)
    (format "| ~a | ~a |" name
            (string-join (for/list ([s (in-list statuses)]) (format "~a" (cadr (assq s counts)))) " | ")))
  (define bad (filter (λ (c) (memq (field c 'status) '(fail error skip))) (sec 'cases)))
  (define meta (assq 'meta body))
  (string-join
   (append
    (list (format "# 测试报告：~a" (car (sec 'suite))) "")
    (if meta
        (list (string-join (for/list ([kv (in-list (cdr meta))])
                             (format "~a: ~a" (car kv) (cadr kv)))
                           " · ")
              "")
        '())
    (list "| 层级 | pass | fail | error | skip |"
          "|---|---|---|---|---|")
    (for/list ([l (in-list (sec 'levels))]) (row (car l) (cdr l)))
    (list (row "**合计**" (sec 'summary)) "" "## 失败与跳过明细" "")
    (if (null? bad)
        (list "无")
        (for/list ([c (in-list bad)])
          (if (eq? (field c 'status) 'skip)
              (format "- `~a` [~a/skip] 原因：~a" (field c 'id) (field c 'level) (one-line (field c 'diag)))
              (format "- `~a` [~a/~a] 期望 `~s` 实际 `~s`~a"
                      (field c 'id) (field c 'level) (field c 'status)
                      (field c 'expected) (field c 'actual)
                      (if (field c 'diag) (format " 诊断：~a" (one-line (field c 'diag))) ""))))))
   "\n"))

;; 写 <dir>/<name>.rktd 与 <dir>/<name>.md。
;; 整份报告不可 read 回读时报错、不写文件（适配器产出的 cases 也经过这一步）。
(define (write-report! rep dir name)
  (unless (readable-datum? rep)
    (raise-arguments-error 'write-report! "报告含不可 read 回读的值" "suite" (assq 'suite (cdr rep))))
  (make-directory* dir)
  (call-with-output-file (build-path dir (string-append name ".rktd")) #:exists 'truncate
    (λ (o) (pretty-write rep o)))
  (call-with-output-file (build-path dir (string-append name ".md")) #:exists 'truncate
    (λ (o) (write-string (report->markdown rep) o) (newline o))))
