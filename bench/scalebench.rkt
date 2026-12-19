#lang racket/base
;; 规模基准：racket bench/scalebench.rkt [skill 目录]，默认为本仓库。
;; 只用公开 API（manifest-index trace record-artifact! check-root report-datum report->markdown），
;; 可对任意版本的 skill 目录运行，用于改写前后对比。
;; 输出 bench datum：每项 3 次取最小值（ms）；record-artifact 与 compact 为单次。
(require racket/file racket/pretty racket/runtime-path)
(define-runtime-path repo "..")
(define args (current-command-line-arguments))
(define dir (if (> (vector-length args) 0) (vector-ref args 0) (simplify-path repo)))
(define (lib f) (build-path dir f))
(define manifest-index (dynamic-require (lib "lib/manifest.rkt") 'manifest-index))
(define trace (dynamic-require (lib "lib/manifest.rkt") 'trace))
(define record-artifact! (dynamic-require (lib "lib/manifest.rkt") 'record-artifact!))
(define check-root (dynamic-require (lib "bin/check-manifest.rkt") 'check-root))
(define report-datum (dynamic-require (lib "lib/report.rkt") 'report-datum))
(define report->markdown (dynamic-require (lib "lib/report.rkt") 'report->markdown))

(define (best-of thunk)
  (for/fold ([b +inf.0]) ([_ 3])
    (collect-garbage)
    (define t0 (current-inexact-milliseconds))
    (thunk)
    (min b (- (current-inexact-milliseconds) t0))))

;; 链：gen/c0 <- data/root；gen/ci <- gen/c(i-1)
(define (chain n)
  (for/list ([i n])
    `((path ,(format "gen/c~a" i)) (stage s) (generator "tools/g.rkt" "1" "h")
      (inputs (,(if (zero? i) "data/root" (format "gen/c~a" (sub1 i))) "h")) (output-hash "h"))))

;; 分层 DAG：每层 w 个节点，每个节点依赖上一层全部节点
(define (layered w d)
  (for*/list ([l d] [k w])
    `((path ,(format "gen/l~a/n~a" l k)) (stage s) (generator "tools/g.rkt" "1" "h")
      (inputs ,@(if (zero? l)
                    (list (list (format "data/d~a" k) "h"))
                    (for/list ([j w]) (list (format "gen/l~a/n~a" (sub1 l) j) "h"))))
      (output-hash "h"))))

(define chain-es (chain 20000))
(define dag-es (layered 60 60))

(define (cases n)
  (for/list ([i n])
    `((id ,(format "c~a" i)) (level ,(vector-ref #(unit component pipeline project) (modulo i 4)))
      (status ,(if (zero? (modulo i 97)) 'fail 'pass)) (ms 0.1) (expected 1) (actual 1) (diag #f))))
(define cs (cases 50000))

(define n-art 800)
(define root (make-temporary-directory "htgp-bench-~a"))
(make-directory* (build-path root "data"))
(make-directory* (build-path root "tools"))
(make-directory* (build-path root "gen"))
(void (call-with-output-file (build-path root "tools/g.rkt") (λ (o) (write-string "g" o))))
(void (call-with-output-file (build-path root "data/in") (λ (o) (write-string "in" o))))
(for ([i n-art])
  (call-with-output-file (build-path root (format "gen/a~a" i)) (λ (o) (write i o))))

(define results
  `(bench
    (trace-chain-20000 ,(best-of (λ () (trace (manifest-index chain-es) "gen/c19999"))))
    (trace-dag-60x60 ,(best-of (λ () (trace (manifest-index dag-es) "gen/l59/n0"))))
    (record-artifact-800
     ,(let ([t0 (current-inexact-milliseconds)])
        (for ([i n-art])
          (record-artifact! root #:path (format "gen/a~a" i) #:stage 's
                            #:generator "tools/g.rkt" #:generator-version "1"
                            #:inputs '("data/in")))
        (- (current-inexact-milliseconds) t0)))
    (check-root-800 ,(best-of (λ () (check-root root))))
    (report-50000 ,(best-of (λ () (report->markdown (report-datum "b" cs)))))))
(define compact (dynamic-require (lib "lib/manifest.rkt") (quote compact-manifest!) (λ () #f)))
(define compact-ms (and compact (let ([t0 (current-inexact-milliseconds)]) (compact root) (- (current-inexact-milliseconds) t0))))
(delete-directory/files root)
(pretty-write (append results (list (list (quote compact-800) compact-ms))))
