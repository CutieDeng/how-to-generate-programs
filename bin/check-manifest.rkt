#lang racket/base
;; 产物检查器：校验 gen/manifest.rktd 与磁盘一致。
;; 用法：racket bin/check-manifest.rkt <项目根>
;; stdout 输出 manifest-check datum；存在非 ok 项时 exit 1；用法错误 exit 2。
;; 状态：ok / modified（产物哈希不符，被手改）
;;       / stale（输入或生成器已变，或上游登记产物非 ok，需重新生成）
;;       / missing（产物或依赖不存在）/ unregistered（生成路径上未登记的文件）
(require racket/list racket/file racket/pretty racket/string racket/path
         racket/swisstable "../lib/manifest.rkt")
(provide check-root default-skip-dir?)

;; 只看本条目记录的直接依赖：返回 (cons status detail)
;; cache：路径 -> 哈希，一次检查内同一文件只算一次（检查期间假定文件不变）
(define (check-entry/direct root e cache)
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
  (cond
    [(pair? missing) (cons 'missing missing)]
    [(not (equal? (file-sha256 (abs p)) (car (entry-ref e 'output-hash)))) (cons 'modified '())]
    [(pair? changed) (cons 'stale changed)]
    [else (cons 'ok '())]))

;; 传递性：直接检查为 ok、但有登记过的上游产物（生成器或输入）最终状态非 ok 的条目，记为 stale，
;; detail 列出这些上游路径。DFS + 备忘；遇到环时把环上正在求值的节点当作 ok（不在此报环）。
(define (propagate index direct)
  (define final (make-swisstable))
  (define visiting (make-swisstable))
  (define (resolve p)
    (cond
      [(swisstable-ref final p #f)]
      [(swisstable-has-key? visiting p) (cons 'ok '())]
      [else
       (swisstable-set! visiting p #t)
       (define d (swisstable-ref direct p))
       (define r
         (if (eq? (car d) 'ok)
             (let ([bad (for/list ([dep (in-list (entry-deps (index-ref index p)))]
                                   #:when (index-ref index dep)
                                   #:unless (eq? (car (resolve dep)) 'ok))
                          dep)])
               (if (pair? bad) (cons 'stale bad) d))
             d))
       (swisstable-remove! visiting p)
       (swisstable-set! final p r)
       r]))
  resolve)

;; 扫描时跳过的目录：隐藏目录（.git、.claude 等）、compiled、node_modules
(define (default-skip-dir? name)
  (or (string-prefix? name ".")
      (member name '("compiled" "node_modules"))))

;; 项目内所有符合生成路径约定（gen/** 或 *.gen.*）的文件，项目相对路径
(define (generated-files root skip-dir?)
  (define (use-dir? d)
    (define-values (_b name _m) (split-path d))
    (not (skip-dir? (path->string name))))
  (for*/list ([f (in-directory root use-dir?)]
              #:when (file-exists? f)
              [rel (in-value (rel-path root f))]
              #:when (generated-path? rel))
    rel))

;; hash-cache 可由调用方传入，以便跨多次检查复用或观测命中情况
(define (check-root root
                    #:hash-cache [cache (make-hash-cache)]
                    #:skip-dir? [skip-dir? default-skip-dir?])
  (define entries (read-manifest root))
  (define index (manifest-index entries))
  (define sorted (index-entries index))
  (define direct (make-swisstable))
  (for ([e (in-list sorted)])
    (swisstable-set! direct (entry-path e) (check-entry/direct root e cache)))
  (define resolve (propagate index direct))
  (define items
    (append
     (for/list ([e (in-list sorted)])
       (define r (resolve (entry-path e)))
       `((path ,(entry-path e)) (status ,(car r)) (detail ,@(cdr r))))
     (for/list ([f (in-list (sort (generated-files root skip-dir?) string<?))]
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
  (define args (current-command-line-arguments))
  (define (usage msg)
    (eprintf "~a\n用法：racket bin/check-manifest.rkt <项目根>\n" msg)
    (exit 2))
  (unless (= (vector-length args) 1) (usage "需要恰好一个参数"))
  (define root (vector-ref args 0))
  (unless (directory-exists? root) (usage (format "不是目录：~a" root)))
  (define rep (check-root root))
  (pretty-write rep)
  (exit (if (andmap (λ (i) (eq? (cadr (assq 'status i)) 'ok)) (cdr (assq 'items (cdr rep)))) 0 1)))
