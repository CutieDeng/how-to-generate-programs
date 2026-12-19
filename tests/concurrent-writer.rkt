#lang racket/base
;; 并发测试用子进程。
;; racket concurrent-writer.rkt <manifest.rkt 路径> <项目根> append <id> <n>
;;   写 n 个产物 gen/p<id>/a<j> 并逐个 record-artifact!；每条有 60 个输入，单行约 5 KB，超过端口缓冲。
;; racket concurrent-writer.rkt <manifest.rkt 路径> <项目根> compact <n>
;;   compact-manifest! n 次，每次间隔 20 ms。
;; manifest.rkt 路径作为参数传入，便于对旧版本代码复现问题。
(require racket/file)

(define args (current-command-line-arguments))
(define lib (string->path (vector-ref args 0)))
(define root (string->path (vector-ref args 1)))
(define mode (vector-ref args 2))
(define record-artifact! (dynamic-require lib 'record-artifact!))
(define compact-manifest! (dynamic-require lib 'compact-manifest!))

(define inputs (for/list ([k 60]) (format "data/in-~a" k)))

(case mode
  [("append")
   (define id (vector-ref args 3))
   (define n (string->number (vector-ref args 4)))
   (make-directory* (build-path root "gen" (format "p~a" id)))
   (for ([j n])
     (define rel (format "gen/p~a/a~a" id j))
     (call-with-output-file (build-path root rel) #:exists 'truncate
       (λ (o) (write (list id j) o)))
     (record-artifact! root #:path rel #:stage 's
                       #:generator "tools/g.rkt" #:generator-version "1"
                       #:inputs inputs))]
  [("compact")
   (define n (string->number (vector-ref args 3)))
   (for ([_ n])
     (compact-manifest! root)
     (sleep 0.02))])
