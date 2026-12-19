#lang racket/base
;; 生成产物 manifest：路径约定判定、读写、哈希、来源追溯。
;; manifest 文件 = 项目根下 gen/manifest.rktd，内容为若干条目 datum，同 path 后者覆盖前者。
;; 条目格式见 reference/formats.md。
(require racket/list racket/string racket/file racket/path file/sha1)
(provide manifest-rel
         generated-path?
         entry-ref entry-path entry-deps
         manifest-index trace
         find-root rel-path
         file-sha256 read-manifest record-artifact!)

(define manifest-rel "gen/manifest.rktd")

;; ---------- 纯计算 ----------

;; rel：以 "/" 分隔的项目相对路径
(define (generated-path? rel)
  (or (string-prefix? rel "gen/")
      (regexp-match? #rx"(^|/)[^/]+[.]gen[.][^/]+$" rel)))

(define (entry-ref e k)
  (define p (assq k e))
  (and p (cdr p)))

(define (entry-path e) (car (entry-ref e 'path)))

;; 产物的直接依赖：生成器文件 + 全部输入
(define (entry-deps e)
  (define g (entry-ref e 'generator))
  (append (if g (list (car g)) '())
          (map car (or (entry-ref e 'inputs) '()))))

;; 条目列表 -> hash path->entry，后者覆盖前者
(define (manifest-index entries)
  (for/fold ([h (hash)]) ([e (in-list entries)])
    (hash-set h (entry-path e) e)))

;; 从 start 沿依赖反向遍历。
;; 返回 (values roots via)：roots = 不在 manifest 中的源头（手写文件），via = 途经的生成产物。
;; 有环也会终止。
(define (trace index start)
  (let loop ([todo (list start)] [seen (hash)] [roots '()] [via '()])
    (cond
      [(null? todo) (values (reverse roots) (reverse via))]
      [(hash-ref seen (car todo) #f) (loop (cdr todo) seen roots via)]
      [else
       (define p (car todo))
       (define e (hash-ref index p #f))
       (define seen* (hash-set seen p #t))
       (if e
           (loop (append (entry-deps e) (cdr todo)) seen* roots (cons p via))
           (loop (cdr todo) seen* (cons p roots) via))])))

;; ---------- IO ----------

;; 从文件路径向上找含 gen/manifest.rktd 的目录；找不到返回 #f
(define (find-root file)
  (let loop ([dir (let-values ([(d _n _m) (split-path (simplify-path (path->complete-path file)))])
                    (and (path? d) d))])
    (cond
      [(not dir) #f]
      [(file-exists? (build-path dir manifest-rel)) dir]
      [else
       (define-values (up _n _m) (split-path dir))
       (loop (and (path? up) up))])))

(define (rel-path root file)
  (string-join (map path->string
                    (explode-path (find-relative-path (simplify-path root)
                                                      (simplify-path (path->complete-path file)))))
               "/"))

(define (file-sha256 f)
  (string-append "sha256:" (bytes->hex-string (call-with-input-file f sha256-bytes))))

(define (read-manifest root)
  (define f (build-path root manifest-rel))
  (if (file-exists? f) (file->list f) '()))

;; 供生成器调用：登记一个已写出的产物（路径均为项目相对路径）
(define (record-artifact! root
                          #:path path
                          #:stage stage
                          #:generator gen-path
                          #:generator-version ver
                          #:inputs inputs)
  (define (h rel) (file-sha256 (build-path root rel)))
  (define entry
    `((path ,path)
      (stage ,stage)
      (generator ,gen-path ,ver ,(h gen-path))
      (inputs ,@(for/list ([i (in-list inputs)]) (list i (h i))))
      (output-hash ,(h path))))
  (define kept (filter (λ (e) (not (equal? (entry-path e) path))) (read-manifest root)))
  (define f (build-path root manifest-rel))
  (make-parent-directory* f)
  (call-with-atomic-output-file
   f
   (λ (out _tmp)
     (for ([e (in-list (append kept (list entry)))])
       (write e out)
       (newline out))))
  entry)
