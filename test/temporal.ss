;; expect: #t
;; (gfx temporal), the part that needs no GPU: what the jitter does to a
;; projection, the refusals, and that the forms render.  The filter and
;; the jitter pattern are measured in test/temporal-upsampling-on-gpu.mjs.
(import (rnrs) (gfx mat) (gfx temporal) (gfx glsl))
(define fails '())
(define (check name ok) (unless ok (set! fails (cons name fails))))
(define (near a b t) (<= (abs (- a b)) t))

(define (clip m x y z r)
  (+ (* (vector-ref m r) x) (* (vector-ref m (+ r 4)) y)
     (* (vector-ref m (+ r 8)) z) (vector-ref m (+ r 12))))
(define vp (m4-mul (m4-perspective 0.9 1.5 0.1 200.0)
                   (m4-look-at (v3 1.0 3.0 5.0) (v3 0.0 0.0 -1.0) (v3 0.0 1.0 0.0))))
(define moved (jitter-projection vp 0.25 -0.125))

;; the image shifts by the same clip distance near and far, and depth
;; does not change
(for-each
 (lambda (p)
   (let* ((x (car p)) (y (cadr p)) (z (caddr p)) (w (clip vp x y z 3)))
     (check (list 'x p) (near (/ (clip moved x y z 0) w) (+ (/ (clip vp x y z 0) w) 0.25) 1e-9))
     (check (list 'y p) (near (/ (clip moved x y z 1) w) (- (/ (clip vp x y z 1) w) 0.125) 1e-9))
     (check (list 'z p) (= (clip moved x y z 2) (clip vp x y z 2)))
     (check (list 'w p) (= (clip moved x y z 3) w))))
 '((0.0 0.0 0.0) (1.5 0.5 2.0) (-20.0 3.0 -90.0)))

;; refused before anything touches a GL context
(define (refused? . args) (guard (e (#t #t)) (apply make-temporal args) #f))
(check 'input-wider (refused? 64 64 65 64))
(check 'input-taller (refused? 64 64 64 65))
(check 'input-empty (refused? 64 64 0 64))
(check 'weight-one (refused? 64 64 32 32 1.0))
(check 'weight-zero (refused? 64 64 32 32 0))

;; the forms pass the checker
(check 'renders (string? (glsl->string (append '((precision highp float)) (motion-shader-functions)))))
(check 'resolve (string? (glsl->string (cadddr (car (temporal-shaders))))))

(if (null? fails) (display #t) (write (reverse fails)))
