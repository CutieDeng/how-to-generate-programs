#lang racket/base
;; PreToolUse hook（Edit|Write|MultiEdit|NotebookEdit）：拒绝手改生成产物。
;; 仅在目标文件所在项目存在 gen/manifest.rktd 时生效；否则放行。
;; 拒绝：exit 2，stderr 输出 blocked-edit datum（含追溯到的手写源头）。
;; 脚本自身异常：exit 1（非阻塞错误，放行）。
;; 输出上限：stderr 会进入 Claude 上下文，列表只给前若干项，另给总数。
(require json racket/pretty racket/list "../lib/manifest.rkt")

(define max-roots 20)
(define max-via 10)

(define (at-most n xs) (if (> (length xs) n) (take xs n) xs))

(define (decide input)
  (define ti (hash-ref input 'tool_input (hash)))
  (define fp (or (hash-ref ti 'file_path #f) (hash-ref ti 'notebook_path #f)))
  (define cwd (hash-ref input 'cwd #f))
  (define file
    (and (string? fp)
         (if (and cwd (relative-path? fp)) (build-path cwd fp) (string->path fp))))
  (define root (and file (find-root file)))
  (define rel (and root (rel-path root file)))
  (cond
    [(not (and rel (generated-path? rel))) #f]
    [else
     (define index (manifest-index (read-manifest root)))
     (define e (index-ref index rel))
     (define-values (roots via) (if e (trace index rel) (values '() '())))
     (define unreg (filter generated-path? roots))
     `(blocked-edit
       (path ,rel)
       (reason ,(if e 'generated-artifact 'unregistered-generated-path))
       (stage ,(and e (car (entry-ref e 'stage))))
       (roots-total ,(length roots))
       (roots ,@(at-most max-roots roots))
       (unregistered-in-chain-total ,(length unreg))
       (unregistered-in-chain ,@(at-most max-roots unreg))
       (via-total ,(length via))
       (via ,@(at-most max-via via))
       (hint ,(if e
                  "修改 roots 中的手写数据或生成器，然后重跑流水线"
                  "生成路径（gen/** 或 *.gen.*）只能由生成器写入并经 record-artifact! 登记")))]))

(module+ main
  (with-handlers ([(λ (_) #t)
                   (λ (e)
                     (eprintf "guard-generated: ~a\n" (if (exn? e) (exn-message e) e))
                     (exit 1))])
    (define verdict (decide (read-json (current-input-port))))
    (when verdict
      (pretty-write verdict (current-error-port))
      (exit 2))
    (exit 0)))
