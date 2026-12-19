#lang racket/base
;; 产物检查器：校验 gen/manifest.rktd 与磁盘一致。
;; 用法：racket bin/check-manifest.rkt <项目根>
;; stdout 输出 manifest-check datum；存在非 ok 项时 exit 1。
;; 状态：ok / modified（产物哈希不符，被手改）/ stale（输入或生成器已变，需重新生成）
;;       / missing（产物或依赖不存在）/ unregistered（gen 路径下未登记的文件）
(require racket/list racket/file racket/pretty racket/string "../lib/manifest.rkt")
(provide check-root)

;; cache：路径 -> 哈希，一次检查内同一文件只算一次（检查期间假定文件不变）
(define (check-entry root e cache)
  (define (abs rel) (build-path root rel))
  (define (file-sha256 f) (file-sha256/cache cache f))
  (define p (entry-path e))
  (define g (entry-ref e 'generator))
  (define deps                          ; ((rel recorded-hash) ...)
    (append (if (and g (= (length g) 3)) (list (list (car g) (caddr g))) '())
            (or (entry-ref e 'inputs) '())))
  (define missing (filter (λ (rel) (not (file-exists? (abs rel)))) (cons p (map car deps))))
  (define changed (for/list ([d (in-list deps)]
                             #:when (file-exists? (abs (car d)))
                             #:unless (equal? (file-sha256 (abs (car d))) (cadr d)))
                    (car d)))
  (define-values (status detail)
    (cond
      [(pair? missing) (values 'missing missing)]
      [(not (equal? (file-sha256 (abs p)) (car (entry-ref e 'output-hash)))) (values 'modified '())]
      [(pair? changed) (values 'stale changed)]
      [else (values 'ok '())]))
  `((path ,p) (status ,status) (detail ,@detail)))

(define (gen-files root)
  (define gdir (build-path root "gen"))
  (if (directory-exists? gdir)
      (for/list ([f (in-directory gdir)] #:when (file-exists? f))
        (rel-path root f))
      '()))

;; hash-cache 可由调用方传入，以便跨多次检查复用或观测命中情况
(define (check-root root #:hash-cache [cache (make-hash-cache)])
  (define entries (read-manifest root))
  (define index (manifest-index entries))
  (define items
    (append
     (for/list ([e (in-list (index-entries index))])
       (check-entry root e cache))
     (for/list ([f (in-list (sort (gen-files root) string<?))]
                #:unless (manifest-internal-path? f)
                #:unless (index-ref index f))
       `((path ,f) (status unregistered) (detail)))))
  (define (n s) (count (λ (i) (eq? (cadr (assq 'status i)) s)) items))
  `(manifest-check
    (summary ,@(for/list ([s '(ok modified stale missing unregistered)]) (list s (n s)))
             ;; 被同 path 后续条目覆盖的旧条目数；>0 时可运行 compact-manifest!
             (superseded ,(- (length entries) (index-count index))))
    (items ,@items)))

(module+ main
  (define root (vector-ref (current-command-line-arguments) 0))
  (define rep (check-root root))
  (pretty-write rep)
  (exit (if (andmap (λ (i) (eq? (cadr (assq 'status i)) 'ok)) (cdr (assq 'items (cdr rep)))) 0 1)))
