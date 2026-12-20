#lang racket/base
;; 生成产物 manifest：路径约定判定、读写、哈希、来源追溯。
;; manifest 文件 = 项目根下 gen/manifest.rktd，追加式日志：每行一条条目 datum，同 path 后者覆盖前者。
;; record-artifact! 只追加（O(1)），compact-manifest! 去重并按 path 排序重写。
;; 条目格式见 reference/formats.md。
;; 依赖定制 Racket 的 racket/swisstable。
;;
;; 并发协议：
;;   写者（record-artifact!、compact-manifest!）持 gen/manifest.rktd.lock 的排他文件锁。
;;     锁在独立文件上，因为 compact 用 rename 替换 manifest 的 inode，锁不能挂在会被替换的文件上。
;;     写者在拿到锁之后才打开 manifest，所以总是写到当前 inode。
;;     哈希在锁外计算，锁内只做一次追加写，持锁时间与 manifest 大小无关（compact 除外）。
;;   读者（read-manifest、hook、检查器）不加锁：
;;     compact 经 rename 原子替换，读者看到旧文件或新文件；
;;     追加写可能被读者读到一半，read-manifest 丢弃末尾不完整的那一行。
(require racket/list racket/string racket/file racket/path racket/swisstable file/sha1)
(provide manifest-rel manifest-lock-rel manifest-internal-path?
         current-manifest-lock-max-delay
         parse-manifest-bytes
         generated-path? normalize-rel
         entry-ref entry-path entry-deps
         manifest-index index-ref index-count index-entries
         trace
         find-root rel-path
         file-sha256 make-hash-cache hash-cache-count file-sha256/cache
         read-manifest record-artifact! compact-manifest!)

(define manifest-rel "gen/manifest.rktd")
(define manifest-lock-rel "gen/manifest.rktd.lock")

;; 取锁等待：首次等 2 ms，每次翻倍，等待间隔达到该值即放弃（默认累计约 2 秒）
(define current-manifest-lock-max-delay (make-parameter 2.0))

;; ---------- 纯计算 ----------

;; manifest 机制自身的文件：manifest、锁文件、compact 原子写的临时文件（gen/rkttmp*）
(define (manifest-internal-path? rel)
  (or (equal? rel manifest-rel)
      (equal? rel manifest-lock-rel)
      (string-prefix? rel "gen/rkttmp")))

;; 解析 manifest 字节。
;; 最后一个换行之前的内容严格解析（损坏即报错）；
;; 之后的尾部若能完整读出一个 datum 则收下（文件末尾缺换行），读不完整则视为并发追加中的半行，丢弃。
(define (parse-manifest-bytes bs)
  (define last-nl
    (let loop ([i (sub1 (bytes-length bs))])
      (cond [(< i 0) #f]
            [(= (bytes-ref bs i) 10) i]
            [else (loop (sub1 i))])))
  (define head-end (if last-nl (add1 last-nl) 0))
  (define (read-all in)
    (let loop ([acc '()])
      (define d (read in))
      (if (eof-object? d) (reverse acc) (loop (cons d acc)))))
  (define head (read-all (open-input-bytes (subbytes bs 0 head-end))))
  (define tail
    (with-handlers ([exn:fail:read? (λ (_) '())])
      (read-all (open-input-bytes (subbytes bs head-end)))))
  (append head tail))

;; rel：以 "/" 分隔的项目相对路径
(define (generated-path? rel)
  (or (string-prefix? rel "gen/")
      (regexp-match? #rx"(^|/)[^/]+[.]gen[.][^/]+$" rel)))

;; 项目相对路径规范化（纯字符串运算，不访问文件系统）：
;; 去掉 "." 和空段，消解 ".."；以 / 开头、越出项目根或为空时报错。
;; record-artifact! 写入前对所有路径做此规范化，manifest 中同一文件只有一种写法。
(define (normalize-rel rel)
  (when (or (string=? rel "") (char=? (string-ref rel 0) #\/))
    (raise-arguments-error 'normalize-rel "需要非空的项目相对路径" "path" rel))
  (define segs
    (for/fold ([acc '()]) ([s (in-list (string-split rel "/" #:trim? #f))])
      (cond [(member s '("" ".")) acc]
            [(equal? s "..")
             (when (null? acc) (raise-arguments-error 'normalize-rel "路径越出项目根" "path" rel))
             (cdr acc)]
            [else (cons s acc)])))
  (when (null? segs) (raise-arguments-error 'normalize-rel "路径指向项目根本身" "path" rel))
  (string-join (reverse segs) "/"))

(define (entry-ref e k)
  (define p (assq k e))
  (and p (cdr p)))

(define (entry-path e) (car (entry-ref e 'path)))

;; 产物的直接依赖：生成器文件 + 全部输入
(define (entry-deps e)
  (define g (entry-ref e 'generator))
  (append (if g (list (car g)) '())
          (map car (or (entry-ref e 'inputs) '()))))

;; 条目列表 -> 索引（swisstable，path -> entry），后者覆盖前者。
;; 构建后只读：调用方不得 set!/remove!。
(define (manifest-index entries)
  (define t (make-swisstable (length entries)))
  (for ([e (in-list entries)])
    (swisstable-set! t (entry-path e) e))
  t)

(define (index-ref index path) (swisstable-ref index path #f))
(define (index-count index) (swisstable-count index))

;; 按 path 升序的条目列表
(define (index-entries index)
  (sort (swisstable-values index) string<? #:key entry-path))

;; 从 start 沿依赖反向遍历。
;; 返回 (values roots via)：roots = 不在 manifest 中的源头（手写文件），via = 途经的生成产物，均按首次访问顺序。
;; 有环也会终止。seen 为局部 swisstable，不外泄，函数整体仍是纯的。
;; 工作栈用 list：只做 LIFO，实测比 mutable-sek 快 3.4 倍。
(define (trace index start)
  (define seen (make-swisstable))
  (let loop ([todo (list start)] [roots '()] [via '()])
    (cond
      [(null? todo) (values (reverse roots) (reverse via))]
      [(swisstable-has-key? seen (car todo)) (loop (cdr todo) roots via)]
      [else
       (define p (car todo))
       (swisstable-set! seen p #t)
       (define e (index-ref index p))
       (if e
           (loop (append (entry-deps e) (cdr todo)) roots (cons p via))
           (loop (cdr todo) (cons p roots) via))])))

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
                    (explode-path (find-relative-path (simplify-path (path->complete-path root))
                                                      (simplify-path (path->complete-path file)))))
               "/"))

(define (file-sha256 f)
  (string-append "sha256:" (bytes->hex-string (call-with-input-file f sha256-bytes))))

;; 文件哈希缓存：键为路径字符串。调用方保证缓存存活期间文件内容不变。
(define (make-hash-cache) (make-swisstable))
(define (hash-cache-count cache) (swisstable-count cache))
(define (file-sha256/cache cache f)
  (define k (if (path? f) (path->string f) f))
  (or (swisstable-ref cache k #f)
      (let ([h (file-sha256 f)])
        (swisstable-set! cache k h)
        h)))

;; 不加锁；末尾半行的处理见 parse-manifest-bytes
(define (read-manifest root)
  (define f (build-path root manifest-rel))
  (if (file-exists? f) (parse-manifest-bytes (file->bytes f)) '()))

;; 持排他锁执行 thunk。超时抛 exn:fail。
(define (with-manifest-lock root thunk)
  (define lf (build-path root manifest-lock-rel))
  (make-parent-directory* lf)
  (call-with-file-lock/timeout
   #f 'exclusive thunk
   (λ () (error 'manifest "取 ~a 排他锁超时" lf))
   #:lock-file lf
   #:delay 0.002
   #:max-delay (current-manifest-lock-max-delay)))

;; 供生成器调用：登记一个已写出的产物。
;; 路径可为项目相对路径（"./a"、"a/../b" 等写法会被规范化）或项目内的绝对路径；越出项目根时报错。
;; 哈希在锁外算；锁内只追加一行，与 manifest 大小无关。
(define (record-artifact! root
                          #:path path0
                          #:stage stage
                          #:generator gen-path0
                          #:generator-version ver
                          #:inputs inputs0)
  (define (to-rel p)
    (define s (if (path? p) (path->string p) p))
    (normalize-rel (if (absolute-path? s) (rel-path root s) s)))
  (define path (to-rel path0))
  (define gen-path (to-rel gen-path0))
  (define inputs (map to-rel inputs0))
  (define (h rel) (file-sha256 (build-path root rel)))
  (define entry
    `((path ,path)
      (stage ,stage)
      (generator ,gen-path ,ver ,(h gen-path))
      (inputs ,@(for/list ([i (in-list inputs)]) (list i (h i))))
      (output-hash ,(h path))))
  (define line (let ([o (open-output-string)]) (write entry o) (newline o) (get-output-string o)))
  (define f (build-path root manifest-rel))
  (with-manifest-lock
   root
   (λ () (call-with-output-file f #:exists 'append (λ (out) (write-string line out)))))
  entry)

;; 去重（同 path 保留最后一条）并按 path 排序，原子重写。
;; 返回 (values 压缩前条目数 压缩后条目数)。
;; 读、去重、重写都在排他锁内，期间的 record-artifact! 会等待；持锁时间与 manifest 大小成正比。
(define (compact-manifest! root)
  (with-manifest-lock
   root
   (λ ()
     (define entries (read-manifest root))
     (define kept (index-entries (manifest-index entries)))
     (call-with-atomic-output-file
      (build-path root manifest-rel)
      (λ (out _tmp)
        (for ([e (in-list kept)])
          (write e out)
          (newline out))))
     (values (length entries) (length kept)))))
