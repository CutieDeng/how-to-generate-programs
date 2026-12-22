#lang racket/base
;; 子进程调用：不经 shell，stdout/stderr 并发读取，分级超时。
;; 超时后杀掉子进程所在的进程组，返回状态 'timeout。
(require racket/port)
(provide timeout-tiers timeout-seconds run-proc)

;; 超时分级（秒），按用途选：
;;   probe     状态探针：git rev-parse、版本查询、文件状态
;;   quick     单次工具调用：hook、检查器、小型 CLI
;;   standard  集成测试：多进程、真实文件系统
;;   long      构建、完整流水线、基准
(define timeout-tiers '((probe . 5) (quick . 30) (standard . 120) (long . 1800)))

;; tier：上表中的符号，或正实数秒
(define (timeout-seconds tier)
  (cond [(and (real? tier) (positive? tier)) tier]
        [(assq tier timeout-tiers) => cdr]
        [else (raise-argument-error 'timeout-seconds "(or/c 'probe 'quick 'standard 'long positive-real?)" tier)]))

;; 运行 exe args...，stdin 写入 stdin-str 后关闭。
;; 返回 (list status stdout stderr)，status 为退出码或 'timeout；超时时 stdout/stderr 是已读到的部分。
;; 超时覆盖整个调用：进程退出、且 stdout/stderr 读完才算结束（孙进程占着管道时也会按时返回）。
;; 子进程在自己的进程组里，超时或收到 break 时杀整个组，孙进程一并结束。两种杀不到的情况：
;; 自己另建会话的后代；组长先正常退出、只剩后代占着管道的（返回 'timeout，后代继续运行）。
(define (run-proc exe args #:stdin [stdin-str ""] #:timeout [tier 'quick])
  (define deadline (+ (current-inexact-milliseconds) (* 1000.0 (timeout-seconds tier))))
  (define-values (p out in err)
    (parameterize ([subprocess-group-enabled #t]
                   [current-subprocess-custodian-mode 'kill])
      (apply subprocess #f #f #f exe args)))
  (define out-str (open-output-string))
  (define err-str (open-output-string))
  (define readers (list (thread (λ () (copy-port out out-str)))
                        (thread (λ () (copy-port err err-str)))))
  ;; stdin 也在线程里写：子进程不读 stdin 且内容超过管道缓冲时，主线程不会卡在写入上
  (define writer (thread (λ ()
                           (with-handlers ([exn:fail? void]) ; 子进程先退出时写入失败，忽略
                             (write-string stdin-str in))
                           (with-handlers ([exn:fail? void])
                             (close-output-port in)))))
  (define (done-by-deadline? evt)
    (and (sync/timeout (max 0 (/ (- deadline (current-inexact-milliseconds)) 1000.0)) evt) #t))
  (define (kill-group!) (subprocess-kill p #t))
  (define finished?
    (with-handlers ([exn:break? (λ (e) (kill-group!) (raise e))])
      (and (done-by-deadline? p)
           (andmap (λ (t) (done-by-deadline? (thread-dead-evt t))) readers))))
  (unless finished?
    (kill-group!)
    ;; 组被杀后管道通常立即关闭，两个读线程合计最多再等 0.5 秒收完已写出的内容
    (let ([grace (alarm-evt (+ (current-inexact-milliseconds) 500.0))])
      (for ([t (in-list readers)]) (sync grace (thread-dead-evt t)))))
  (for-each kill-thread (cons writer readers))
  (close-input-port out)
  (close-input-port err)
  (list (if finished? (subprocess-status p) 'timeout)
        (get-output-string out-str)
        (get-output-string err-str)))
