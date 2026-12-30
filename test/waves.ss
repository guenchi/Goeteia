;; expect: #t
;; (gfx waves) without a GPU: the CPU surface, its slope, the spectrum it
;; is built from, and the refusals.  The shader half is compared with this
;; half in test/ambient-air-waves-on-gpu.mjs.
(import (rnrs) (gfx waves) (gfx glsl))

(define fails '())
(define (check name ok) (unless ok (set! fails (cons name fails))))
(define (near a b tolerance) (< (abs (- a b)) tolerance))

(define w (make-waves 7 0.25 4.0 0.02 0.6 1.0))
(define (wavenumber r)
  (sqrt (+ (* (vector-ref r 0) (vector-ref r 0)) (* (vector-ref r 1) (vector-ref r 1)))))
(define (wavelength i) (/ 6.283185307179586 (wavenumber (waves-ref w i))))

(check 'count (= (waves-count w) 7))
(check 'longest (near (wavelength 0) 4.0 1e-9))
(check 'shortest (near (wavelength 6) 0.25 1e-9))
;; 16 to 1 over six equal ratios puts the middle wave at the geometric mean
(check 'geometric (near (wavelength 3) 1.0 1e-9))
(do ((i 0 (+ i 1))) ((= i 7))
  (let* ((r (waves-ref w i)) (k (wavenumber r)) (omega (vector-ref r 3)))
    (check (list 'slope i) (near (* k (vector-ref r 2)) 0.02 1e-12))
    (check (list 'dispersion i)
           (near (* omega omega) (+ (* 9.81 k) (* 0.0000728 k k k)) 1e-9))))

;; slope is the derivative of height, away from any symmetric point
(let* ((e 1e-5) (x 0.37) (z -1.21) (t 2.5) (s (wave-slope w x z t)))
  (check 'slope-x (near (car s) (/ (- (wave-height w (+ x e) z t) (wave-height w (- x e) z t)) (* 2 e)) 1e-8))
  (check 'slope-z (near (cdr s) (/ (- (wave-height w x (+ z e) t) (wave-height w x (- z e) t)) (* 2 e)) 1e-8))
  (check 'moving (not (near (wave-height w x z t) (wave-height w x z (+ t 0.3)) 1e-6))))

(define (refused? thunk) (guard (e (#t #t)) (thunk) #f))
(check 'one-wave (refused? (lambda () (make-waves 1 0.2 2.0 0.02 0.0 0.0))))
(check 'order (refused? (lambda () (make-waves 4 2.0 0.2 0.02 0.0 0.0))))
(check 'zero-length (refused? (lambda () (make-waves 4 0 2.0 0.02 0.0 0.0))))

;; the forms are accepted by the checker and render: a negative or tiny
;; constant must not come out as an exponent or a double minus
(let ((text (glsl->string (append '((precision highp float)) (waves-shader-functions w)))))
  (define (contains? needle)
    (let ((n (string-length text)) (k (string-length needle)))
      (let loop ((i 0)) (and (<= (+ i k) n)
                             (or (string=? (substring text i (+ i k)) needle) (loop (+ i 1)))))))
  (check 'rendered (contains? "caustic_light("))
  (check 'no-decrement (not (contains? "--")))
  (check 'no-exponent (not (contains? "e-"))))

(if (null? fails) (display #t) (write (reverse fails)))
