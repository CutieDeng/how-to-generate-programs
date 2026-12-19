#lang racket/base
;; 多进程并发写 manifest：6 个追加进程各登记 100 条（单行约 5 KB），同时 1 个进程 compact 10 次。
;; racket tests/concurrency.rkt [manifest.rkt 路径 [compact 次数]]   ; 默认测本仓库、compact 10 次
;; 判定统一用本仓库的 read-manifest / check-root。
(require racket/file racket/list racket/runtime-path compiler/find-exe
         "../lib/manifest.rkt" "../lib/proc.rkt" "../bin/check-manifest.rkt")
(provide run-concurrency n-writers n-per-writer)

(define-runtime-path here ".")
(define writer (simplify-path (build-path here "concurrent-writer.rkt")))
(define repo-lib (simplify-path (build-path here 'up "lib" "manifest.rkt")))
(define n-writers 6)
(define n-per-writer 100)
(define default-compactions 10)

;; 在独立线程里跑 lib/proc.rkt 的 run-proc（standard 级超时），返回取结果的 thunk：(status stderr)
(define (spawn . args)
  (define r (box #f))
  (define t (thread (λ () (set-box! r (run-proc (find-exe) args #:timeout 'standard)))))
  (λ ()
    (thread-wait t)
    (list (car (unbox r)) (caddr (unbox r)))))

(define (run-concurrency [lib repo-lib] [n-compactions default-compactions])
  (define root (make-temporary-directory "htgp-conc-~a"))
  (dynamic-wind
   void
   (λ ()
     (make-directory* (build-path root "tools"))
     (make-directory* (build-path root "data"))
     (make-directory* (build-path root "gen"))
     (call-with-output-file (build-path root "tools/g.rkt") void)
     (for ([k 60])
       (call-with-output-file (build-path root (format "data/in-~a" k))
         (λ (o) (write k o))))
     (define t0 (current-inexact-milliseconds))
     (define waits
       (append
        (for/list ([i n-writers])
          (spawn (path->string writer) (path->string lib) (path->string root)
                 "append" (number->string i) (number->string n-per-writer)))
        (list (spawn (path->string writer) (path->string lib) (path->string root)
                     "compact" (number->string n-compactions)))))
     (define results (map (λ (w) (w)) waits))
     (define ms (- (current-inexact-milliseconds) t0))
     (define verdict
       (with-handlers ([exn:fail? (λ (e) `((error ,(exn-message e))))])
         (define rep (check-root root))
         (define summary (cdr (assq 'summary (cdr rep))))
         `((unique ,(index-count (manifest-index (read-manifest root))))
           (ok ,(cadr (assq 'ok summary)))
           (unregistered ,(cadr (assq 'unregistered summary)))
           (summary ,@summary)
           (non-ok-sample ,@(let ([xs (filter (λ (i) (not (memq (cadr (assq 'status i)) '(ok unregistered))))
                                              (cdr (assq 'items (cdr rep))))])
                              (take xs (min 3 (length xs))))))))
     `(concurrency
       (exit-codes ,@(map car results))
       (stderr-head ,@(for/list ([r results] #:unless (equal? 0 (car r)))
                        (let ([s (cadr r)]) (substring s 0 (min 160 (string-length s))))))
       ,@verdict
       (ms ,(round ms))))
   (λ () (delete-directory/files root))))

(module+ main
  (require racket/pretty)
  (define args (current-command-line-arguments))
  (define lib (if (> (vector-length args) 0)
                  (simplify-path (path->complete-path (vector-ref args 0)))
                  repo-lib))
  (define nc (if (> (vector-length args) 1)
                 (string->number (vector-ref args 1))
                 default-compactions))
  (pretty-write (run-concurrency lib nc)))
