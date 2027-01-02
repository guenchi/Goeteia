;; Copyright 2026 guenchi
;;
;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;     http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.
;; Small water waves: one spectrum, and everything a shader needs from it.
;;
;;   (define waves (make-waves 10 0.14 3.2 0.02 0.6 1.2))
;;   `((precision highp float) ... ,@(waves-shader-functions waves) ...)
;;
;; The surface is a sum of sine waves whose lengths run geometrically
;; from the shortest to the longest, each carrying the same slope and
;; moving at the speed water gives a wave of its length.  Because the sum
;; is analytic, its slope, its curvature and the light it focuses on the
;; bottom are all exact and all agree: the bright net on the bed moves
;; with the ripples that cast it.
;;
;; The shader functions take world units (metres), seconds, and a
;; footprint -- the width of a pixel on the surface -- over which waves
;; too short to be seen are faded rather than left to alias:
;;   vec2  wave_slope(vec2 p, float time, float footprint)
;;           dh/dx and dh/dz; the normal is normalize(vec3(-s.x, 1, -s.y))
;;   vec3  wave_curvature(vec2 p, float time, float footprint)
;;           hxx, hzz, hxz
;;   float caustic_light(vec2 p, float depth, float time, float footprint)
;;           sunlight reaching a point of the bed at that depth, relative
;;           to flat water: 1 on average, above 1 under a crest.  For a
;;           slanting sun, pass the place where the ray met the surface.
;;
;; wave-height and wave-slope are the same surface on the CPU, for things
;; that float.
;;
(library (gfx waves)
  (export make-waves waves? waves-count waves-ref
          wave-height wave-slope waves-shader-functions)
  (import (rnrs))

  ;; rows: a vector of #(kx kz amplitude omega phase)
  (define-record-type ($waves $make-waves waves?)
    (fields (immutable rows $waves-rows)))
  (define (waves-count w) (vector-length ($waves-rows w)))
  (define (waves-ref w i) (vector-ref ($waves-rows w) i))

  ;; The common ratio of a geometric run, by bisection: x in (0,1] and n >= 1.
  (define ($waves-power x n)
    (let loop ((n n) (y 1.0)) (if (= n 0) y (loop (- n 1) (* y x)))))
  (define ($waves-root x n)
    (let loop ((low 0.0) (high 1.0) (left 60))
      (let ((middle (* 0.5 (+ low high))))
        (cond ((= left 0) high)
              ((< ($waves-power middle n) x) (loop middle high (- left 1)))
              (else (loop low middle (- left 1)))))))

  ;; count waves from length shortest to longest; slope is the steepest
  ;; slope of EACH wave; wind is a heading in radians and spread how far
  ;; to either side of it the waves travel
  (define (make-waves count shortest longest slope wind spread)
    (unless (and (integer? count) (exact? count) (> count 1)
                 (> shortest 0) (>= longest shortest) (>= slope 0))
      (error 'make-waves "needs two or more waves, 0 < shortest <= longest, slope >= 0"
             count shortest longest slope))
    (let ((rows (make-vector count))
          (ratio ($waves-root (/ (exact->inexact shortest) longest) (- count 1))))
      (do ((i 0 (+ i 1))) ((= i count) ($make-waves rows))
        (let* ((len (* longest ($waves-power ratio i)))
               (k (/ 6.283185307179586 len))
               ;; golden-ratio steps spread headings without a repeat
               (turn (* 0.6180339887 (+ i 1)))
               (heading (+ wind (* spread (- (* 2.0 (- turn (floor turn))) 1.0))))
               ;; gravity and surface tension: w^2 = g k + (sigma/rho) k^3
               (omega (sqrt (+ (* 9.81 k) (* 0.0000728 k k k))))
               (shift (* 2.399963 i i)))
          (vector-set! rows i
            (vector (* k (cos heading)) (* k (sin heading)) (/ slope k) omega shift))))))

  (define ($waves-sum w each)
    (let loop ((i 0) (sum 0.0))
      (if (= i (waves-count w)) sum (loop (+ i 1) (+ sum (each (waves-ref w i)))))))
  (define ($wave-angle r x z time)
    (- (+ (* (vector-ref r 0) x) (* (vector-ref r 1) z) (vector-ref r 4)) (* (vector-ref r 3) time)))
  (define (wave-height w x z time)
    ($waves-sum w (lambda (r) (* (vector-ref r 2) (sin ($wave-angle r x z time))))))
  (define (wave-slope w x z time)
    (define (along k)
      ($waves-sum w (lambda (r) (* (vector-ref r 2) (vector-ref r k) (cos ($wave-angle r x z time))))))
    (cons (along 0) (along 1)))

  ;; a GLSL literal with six decimals: number->string may choose an
  ;; exponent or many digits, and a shader's text should not depend on it
  (define ($waves-number x)
    (let* ((n (exact (floor (+ (* (abs x) 1000000.0) 0.5))))
           (digits (number->string (mod n 1000000))))
      (string-append (if (and (< x 0) (> n 0)) "-" "") (number->string (div n 1000000)) "."
                     (make-string (- 6 (string-length digits)) #\0) digits)))

  ;; The loop over waves is unrolled into the text, so the spectrum costs
  ;; no uniforms and may differ between two waters in one scene.
  (define (waves-shader-functions w)
    (define (angle r)
      `(+ (dot p (vec2 ,($waves-number (vector-ref r 0)) ,($waves-number (vector-ref r 1))))
          (- ,($waves-number (vector-ref r 4)) (* ,($waves-number (vector-ref r 3)) time))))
    (define (wavenumber r)
      (sqrt (+ (* (vector-ref r 0) (vector-ref r 0)) (* (vector-ref r 1) (vector-ref r 1)))))
    ;; a wave fades as the pixel approaches half its length
    (define (seen r) `(wave_seen (* footprint ,($waves-number (wavenumber r)))))
    (define (each make) (map make (vector->list ($waves-rows w))))
    `((define (wave_seen (float phase_step)) float
        (return (- (fl 1) (smoothstep (fl 1) (fl 3) phase_step))))
      (define (wave_slope (vec2 p) (float time) (float footprint)) vec2
        (local vec2 sum (vec2 (fl 0)))
        ,@(each (lambda (r)
            (let ((a (vector-ref r 2)))
              `(set! sum (+ sum (* (vec2 ,($waves-number (* a (vector-ref r 0))) ,($waves-number (* a (vector-ref r 1))))
                                   (* (cos ,(angle r)) ,(seen r))))))))
        (return sum))
      (define (wave_curvature (vec2 p) (float time) (float footprint)) vec3
        (local vec3 sum (vec3 (fl 0)))
        ,@(each (lambda (r)
            (let ((a (vector-ref r 2)) (x (vector-ref r 0)) (z (vector-ref r 1)))
              `(set! sum (- sum (* (vec3 ,($waves-number (* a x x)) ,($waves-number (* a z z)) ,($waves-number (* a x z)))
                                   (* (sin ,(angle r)) ,(seen r))))))))
        (return sum))
      (define (caustic_light (vec2 p) (float depth) (float time) (float footprint)) float
        ;; Refraction turns a vertical ray by (1 - 1/1.333) of the slope, so
        ;; the ray through x lands at x + bend * slope(x).  Find the x that
        ;; lands here, then see how much the mapping squeezed the area.
        (local float bend (* "0.25" (clamp depth (fl 0) (fl 4))))
        (local vec2 x (- p (* bend (wave_slope p time footprint))))
        (set! x (- p (* bend (wave_slope x time footprint))))
        (local vec3 c (* bend (wave_curvature x time footprint)))
        (local float area (- (* (+ (fl 1) c.x) (+ (fl 1) c.y)) (* c.z c.z)))
        ;; the sun's width and the murk keep a focus from being a point
        (local float soft (+ "0.12" (* "0.1" bend)))
        (return (/ (sqrt (+ (fl 1) (* soft soft))) (sqrt (+ (* area area) (* soft soft)))))))))
