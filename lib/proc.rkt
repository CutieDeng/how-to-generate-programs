#lang racket/base
;; 子进程调用：不经 shell，stdout/stderr 并发读取，分级超时。
;; 超时后杀掉子进程，返回状态 'timeout。
(require racket/port)
(provide timeout-tiers timeout-seconds run-proc run-proc/datum)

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
;; 返回 (list status stdout stderr)，status 为退出码或 'timeout。
(define (run-proc exe args #:stdin [stdin-str ""] #:timeout [tier 'quick])
  (define-values (p out in err) (apply subprocess #f #f #f exe args))
  (define out-box (box ""))
  (define err-box (box ""))
  (define t-out (thread (λ () (set-box! out-box (port->string out)))))
  (define t-err (thread (λ () (set-box! err-box (port->string err)))))
  ;; stdin 也在线程里写：子进程不读 stdin 且内容超过管道缓冲时，主线程不会卡在写入上
  (define t-in (thread (λ ()
                         (with-handlers ([exn:fail? void]) ; 子进程先退出时写入失败，忽略
                           (write-string stdin-str in))
                         (with-handlers ([exn:fail? void])
                           (close-output-port in)))))
  (define finished (sync/timeout (timeout-seconds tier) p))
  (cond
    [finished
     (thread-wait t-in)
     (thread-wait t-out)
     (thread-wait t-err)]
    [else
     (subprocess-kill p #t)
     (subprocess-wait p)
     ;; 孙进程可能仍持有管道，读线程最多再等 2 秒
     (for ([t (list t-in t-out t-err)])
       (unless (sync/timeout 2 (thread-dead-evt t))
         (kill-thread t)))])
  (close-input-port out)
  (close-input-port err)
  (list (if finished (subprocess-status p) 'timeout) (unbox out-box) (unbox err-box)))

;; 同 run-proc，stdout 按单个 datum 读回；读不出时为 #f
(define (run-proc/datum exe args #:stdin [stdin-str ""] #:timeout [tier 'quick])
  (define r (run-proc exe args #:stdin stdin-str #:timeout tier))
  (list (car r)
        (with-handlers ([exn:fail:read? (λ (_) #f)])
          (let ([d (read (open-input-string (cadr r)))]) (if (eof-object? d) #f d)))
        (caddr r)))
