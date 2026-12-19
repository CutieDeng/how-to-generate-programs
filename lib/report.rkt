#lang racket/base
;; 结构化测试报告：用例记录 -> test-report datum -> .rktd / .md
;; 格式见 reference/formats.md。其他语言的测试框架通过适配器输出同一 datum。
(require racket/list racket/string racket/pretty racket/file racket/fixnum racket/date
         "proc.rkt")
(provide check-case summarize report-datum report->markdown write-report! report-failed?
         collect-meta)

(define levels '(unit component pipeline project))
(define statuses '(pass fail error skip))

;; 运行一个用例。actual-thunk 返回实际值（须为可 read 回来的 datum）。
;; #:timeout 取 lib/proc.rkt 的分级（默认 standard）或秒数；超时记为 error，诊断写明秒数。
;; 超时的用例线程被 kill-thread，其 dynamic-wind 清理不会执行（临时目录可能残留）。
(define (check-case id level expected actual-thunk
                    #:same? [same? equal?]
                    #:timeout [tier 'standard])
  (define t0 (current-inexact-milliseconds))
  (define result (box #f))
  (define th
    (thread
     (λ ()
       (set-box! result
                 (with-handlers ([(λ (_) #t)
                                  (λ (e) (list 'error #f (if (exn? e) (exn-message e) (format "~s" e))))])
                   (define a (actual-thunk))
                   (list (if (same? expected a) 'pass 'fail) a #f))))))
  (define secs (timeout-seconds tier))
  (define r
    (cond
      [(sync/timeout secs (thread-dead-evt th)) (unbox result)]
      [else (kill-thread th)
            (list 'error #f (format "超时：~a 秒" secs))]))
  `((id ,id) (level ,level) (status ,(car r))
    (ms ,(/ (round (* 100 (- (current-inexact-milliseconds) t0))) 100.0))
    (expected ,expected) (actual ,(cadr r)) (diag ,(caddr r))))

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
(define (report-datum suite cases #:meta [meta #f])
  (define-values (total per-level) (summarize cases))
  `(test-report
    (suite ,suite)
    ,@(if meta (list meta) '())
    (summary ,@total)
    (levels ,@per-level)
    (cases ,@cases)))

(define (report-failed? rep)
  (define s (cdr (assq 'summary (cdr rep))))
  (> (+ (cadr (assq 'fail s)) (cadr (assq 'error s))) 0))

;; 人读版只由 datum 生成
(define (report->markdown rep)
  (define body (cdr rep))
  (define (sec k) (cdr (assq k body)))
  (define (row name counts)
    (format "| ~a | ~a |" name
            (string-join (for/list ([s (in-list statuses)]) (format "~a" (cadr (assq s counts)))) " | ")))
  (define bad (filter (λ (c) (memq (field c 'status) '(fail error))) (sec 'cases)))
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
    (list (row "**合计**" (sec 'summary)) "" "## 失败明细" "")
    (if (null? bad)
        (list "无")
        (for/list ([c (in-list bad)])
          (format "- `~a` [~a/~a] 期望 `~s` 实际 `~s`~a"
                  (field c 'id) (field c 'level) (field c 'status)
                  (field c 'expected) (field c 'actual)
                  (if (field c 'diag) (format " 诊断：~a" (field c 'diag)) "")))))
   "\n"))

;; 写 <dir>/<name>.rktd 与 <dir>/<name>.md
(define (write-report! rep dir name)
  (make-directory* dir)
  (call-with-output-file (build-path dir (string-append name ".rktd")) #:exists 'truncate
    (λ (o) (pretty-write rep o)))
  (call-with-output-file (build-path dir (string-append name ".md")) #:exists 'truncate
    (λ (o) (write-string (report->markdown rep) o) (newline o))))
