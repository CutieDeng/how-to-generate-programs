#lang racket/base
;; racket bench/indexbench.rkt
;; 索引候选：immutable hash / omap(string-compare) / swisstable；建表 + 全量查找 + 有序导出
(require racket/list racket/omap racket/compare racket/swisstable racket/sek racket/pretty)
(define-omap pmap #:key-compare string-compare)
(define n 20000)
(define keys (shuffle (for/list ([i n]) (format "gen/l~a/n~a.rktd" (modulo i 37) i))))
(define (best thunk)
  (for/fold ([b +inf.0]) ([_ 5])
    (collect-garbage)
    (define t0 (current-inexact-milliseconds)) (thunk)
    (min b (- (current-inexact-milliseconds) t0))))
(define h (for/fold ([h (hash)]) ([k keys]) (hash-set h k k)))
(define o (for/fold ([m pmap-empty]) ([k keys]) (pmap-set m k k)))
(define s (let ([t (make-swisstable n)]) (for ([k keys]) (swisstable-set! t k k)) t))
(define (lookups ref) (for ([_ 5]) (for ([k keys]) (ref k))))
(pretty-write
 `(index-bench (n ,n)
   (build (hash ,(best (λ () (for/fold ([h (hash)]) ([k keys]) (hash-set h k k)))))
          (omap ,(best (λ () (for/fold ([m pmap-empty]) ([k keys]) (pmap-set m k k)))))
          (swisstable ,(best (λ () (let ([t (make-swisstable n)]) (for ([k keys]) (swisstable-set! t k k))))))
          (mutable-hash ,(best (λ () (let ([t (make-hash)]) (for ([k keys]) (hash-set! t k k)))))))
   (lookup-x5 (hash ,(best (λ () (lookups (λ (k) (hash-ref h k #f))))))
              (omap ,(best (λ () (lookups (λ (k) (pmap-ref o k #f))))))
              (swisstable ,(best (λ () (lookups (λ (k) (swisstable-ref s k #f)))))))
   (sorted-export (hash+sort ,(best (λ () (sort (hash-keys h) string<?))))
                  (omap ,(best (λ () (map car (pmap->pairs o))))))
   (worklist-push-pop-200k
    (list ,(best (λ () (let loop ([st '()] [i 0])
                         (cond [(< i 100000) (loop (cons i st) (add1 i))]
                               [else (let drain ([st st]) (unless (null? st) (drain (cdr st))))])))))
    (mutable-sek ,(best (λ () (define q (mutable-sek))
                          (for ([i 100000]) (mutable-sek-push-back! q i))
                          (let drain () (unless (mutable-sek-empty? q) (mutable-sek-pop-back! q) (drain)))))))))
