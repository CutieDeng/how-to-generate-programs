#lang racket/base
;; 产物检查器：校验 gen/manifest.rktd 与磁盘一致。
;; 用法：racket bin/check-manifest.rkt <项目根>
;; stdout 输出 manifest-check datum；存在非 ok 项时 exit 1；用法错误 exit 2。
;; 状态：ok / modified（产物哈希不符，被手改）
;;       / stale（输入或生成器已变，或上游登记产物非 ok，需重新生成）
;;       / missing（产物或依赖不存在）/ cycle（在依赖环上）/ invalid（条目缺必需字段）
;;       / unregistered（生成路径上未登记的文件）
(require racket/list racket/file racket/pretty racket/string racket/path
         racket/swisstable racket/pvector racket/compare
         (only-in racket/graph scc-tarjan)
         "../lib/manifest.rkt")
(provide check-root default-skip-dir?)

;; 条目缺少的必需字段名（桥接器漏写时出现）：generator 须为 (路径 版本 哈希)，inputs 每项须为 (路径 哈希)
(define (invalid-fields e)
  (define (strings? xs n) (and (list? xs) (= (length xs) n) (andmap string? xs)))
  (define g (entry-ref e 'generator))   ; 版本可为任意 datum
  (define ins (entry-ref e 'inputs))
  (append (if (and (list? g) (= (length g) 3) (string? (car g)) (string? (caddr g))) '() '(generator))
          (if (and (list? ins) (andmap (λ (i) (strings? i 2)) ins)) '() '(inputs))
          (if (strings? (entry-ref e 'output-hash) 1) '() '(output-hash))))

;; 只看本条目记录的直接依赖：返回 (cons status detail)
;; cache：路径 -> 哈希，一次检查内同一文件只算一次（检查期间假定文件不变）
(define (check-entry/direct root e cache)
  (define (abs rel) (build-path root rel))
  (define (file-sha256 f) (file-sha256/cache cache f))
  (define p (entry-path e))
  (define invalid (invalid-fields e))
  (cond
    [(pair? invalid) (cons 'invalid invalid)]
    [else
     (define g (entry-ref e 'generator))
     (define deps (cons (list (car g) (caddr g)) (entry-ref e 'inputs))) ; ((rel recorded-hash) ...)
     (define missing (filter (λ (rel) (not (file-exists? (abs rel)))) (cons p (map car deps))))
     (cond
       [(pair? missing) (cons 'missing missing)]
       [(not (equal? (file-sha256 (abs p)) (car (entry-ref e 'output-hash)))) (cons 'modified '())]
       [else
        (define changed (for/list ([d (in-list deps)]
                                   #:unless (equal? (file-sha256 (abs (car d))) (cadr d)))
                          (car d)))
        (if (pair? changed) (cons 'stale changed) (cons 'ok '()))])]))

;; 由直接状态算最终状态。direct、返回值均为 swisstable：path -> (cons status detail)
;; - 依赖环上的条目记为 cycle，detail 为它在环内的直接依赖；cycle 覆盖直接状态，因为环上的产物无法追到手写源头。
;; - 直接状态为 ok、但有登记过的直接依赖最终非 ok 的条目记为 stale，detail 为这些依赖。
;; scc-tarjan 按「依赖在前」的顺序给出强连通分量，所以一遍即可算完。
(define (propagate index direct)
  (define final (make-swisstable))
  (define (status-of p) (car (swisstable-ref final p)))
  (define succ (make-swisstable))       ; path -> 登记过的直接依赖；invalid 条目的依赖字段不可信，视为无依赖
  (for ([e (in-list (index-entries index))])
    (define p (entry-path e))
    (swisstable-set! succ p
                     (if (eq? 'invalid (car (swisstable-ref direct p)))
                         '()
                         (filter (λ (d) (index-ref index d)) (remove-duplicates (entry-deps e))))))
  (define nodes (list->pvector (map entry-path (index-entries index))))
  (for ([scc (in-pvector (scc-tarjan string-compare nodes
                                     (λ (p) (list->pvector (swisstable-ref succ p)))))])
    (define members (for/list ([p (in-pvector scc)]) p))
    (define first-deps (swisstable-ref succ (car members)))
    (cond
      [(or (pair? (cdr members)) (member (car members) first-deps))
       (define in-scc (for/hash ([p (in-list members)]) (values p #t)))
       (for ([p (in-list members)])
         (swisstable-set! final p
                          (cons 'cycle (filter (λ (d) (hash-ref in-scc d #f)) (swisstable-ref succ p)))))]
      [else
       (define p (car members))
       (define d (swisstable-ref direct p))
       (define bad (if (eq? (car d) 'ok)
                       (filter (λ (dep) (not (eq? (status-of dep) 'ok))) first-deps)
                       '()))
       (swisstable-set! final p (if (pair? bad) (cons 'stale bad) d))]))
  final)

;; 扫描时跳过的目录：隐藏目录（.git、.claude 等）、compiled、node_modules
(define (default-skip-dir? name)
  (or (string-prefix? name ".")
      (member name '("compiled" "node_modules"))))

;; 项目内所有符合生成路径约定（gen/** 或 *.gen.*）的文件，项目相对路径。
;; 不进入目录符号链接：链接可能成环，或指向项目外。
(define (generated-files root skip-dir?)
  (define (use-dir? d)
    (define-values (_b name _m) (split-path d))
    (not (or (link-exists? d) (skip-dir? (path->string name)))))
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
  (define final (propagate index direct))
  (define items
    (append
     (for/list ([e (in-list sorted)])
       (define r (swisstable-ref final (entry-path e)))
       `((path ,(entry-path e)) (status ,(car r)) (detail ,@(cdr r))))
     (for/list ([f (in-list (sort (generated-files root skip-dir?) string<?))]
                #:unless (manifest-internal-path? f)
                #:unless (index-ref index f))
       `((path ,f) (status unregistered) (detail)))))
  (define (n s) (count (λ (i) (eq? (cadr (assq 'status i)) s)) items))
  `(manifest-check
    (summary ,@(for/list ([s '(ok modified stale missing cycle invalid unregistered)]) (list s (n s)))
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
