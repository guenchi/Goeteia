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

;; The program test/ambient-air-waves-on-gpu.mjs runs in a browser: it
;; drives (gfx gtao), (gfx shafts) and (gfx waves) against fixtures whose
;; answers are known in closed form.  It lives in tools/ and not in test/
;; because it needs a page and a GPU, and judges nothing itself: the host
;; object Fixture fills the input textures and records what was drawn,
;; and the .mjs cell computes the expected values and compares.
(import (rnrs) (web js) (gfx gl) (gfx glsl) (gfx fx) (gfx mat)
        (gfx gtao) (gfx shafts) (gfx waves))

(define host (js-get (js-global) "Fixture"))
(define size (js->number (js-get host "size")))
(fx-init! (js-get host "canvas"))

;; a command slot whose texture the host uploads as RGBA32F
(define (input name)
  (let ((slot (fx-texture!))) (js-method host "adopt" name) slot))
(define (record! name texture)
  (cmd-bind-texture! 0 texture) (cmd-flush!)
  (js-method host "record" name)
  (cmd-begin!))
(define (record-canvas-target! name target)
  (record! name (fx-target-texture target)))

(define depth (input "depth"))
(define normals (input "normals"))
(define color (input "color"))
(define albedo (input "albedo"))
(define shadow (input "shadow"))

(define eye (v3 0.0 3.0 5.0))
(define vp (m4-mul (m4-perspective 0.9 1.0 0.1 200.0)
                   (m4-look-at eye (v3 0.0 0.0 -1.0) (v3 0.0 1.0 0.0))))
(define inverse (m4-inverse vp))
(define (publish-matrix! name m)
  (do ((i 0 (+ i 1))) ((= i 16)) (js-method host "matrix" name i (vector-ref m i))))
(publish-matrix! "vp" vp)
(publish-matrix! "inverse" inverse)

(define ao (make-gtao (quotient size 2) (quotient size 2) 1.5 0.5 0.0 4 12))
(define full (fx-target-hdr! size size))
(define (ao-case! name)
  (js-method host "scene" name)
  (cmd-begin!) (cmd-blend! 'off) (cmd-depth! #f)
  (gtao-run! ao depth normals color size size inverse eye 0.0 0.0 0)
  (record! (string-append name "/reduced") (gtao-texture ao))
  (fx-bind-target! full)
  (gtao-apply! ao depth albedo 'buffer)
  (record-canvas-target! (string-append name "/buffer") full)
  (fx-bind-target! full)
  (gtao-apply! ao depth albedo 'overlay)
  (record-canvas-target! (string-append name "/overlay") full))
(for-each ao-case! '("floor" "crease" "gap"))

;; an even medium, so the integral along a ray is a single exponential
(define air (make-shafts (quotient size 4) (quotient size 4) 24))
(define light-vp (m4-ortho -50.0 50.0 -50.0 50.0 -100.0 100.0))
(define (air-case! name scene)
  (js-method host "scene" scene)
  (cmd-begin!) (cmd-blend! 'off) (cmd-depth! #f)
  (shafts-run! air depth size size inverse eye 0.0 0.0 0 shadow light-vp shadow light-vp
               (v3 0.0 1.0 0.0) (v3 6.0 5.0 4.0) (v3 0.3 0.4 0.5)
               (vector 0.02 0.0 1000000.0 0.6 40.0))
  (fx-bind-target! full)
  (shafts-apply! air depth size size)
  (record-canvas-target! name full))
(air-case! "air/lit" "open")
(air-case! "air/shaded" "shaded")

;; GPU waves against the CPU's, and the caustic's average
(define waves (make-waves 16 0.16 1.9 0.019 0.6 3.1416))
(define (wave-quad expression)
  (fx-fullscreen!
   `((precision highp float) (uniform vec2 u_scale)
     ,@(waves-shader-functions waves)
     (define (main) void
       (local vec2 p (* (- gl_FragCoord.xy (fl 0 5)) u_scale))
       (set! gl_FragColor ,expression)))))
(define (wave-case! name expression scale)
  (let ((quad (wave-quad expression)))
    (cmd-begin!) (cmd-blend! 'off) (cmd-depth! #f)
    (fx-bind-target! full)
    (fx-fullscreen-use! quad 0.0)
    (fx-uniform! (fx-quad-program quad) 'u_scale scale scale)
    (fx-fullscreen-draw! quad)
    (record-canvas-target! name full)))
(wave-case! "wave/slope" '(vec4 (wave_slope p (fl 2 5) (fl 0)) (fl 0) (fl 1)) 0.01)
(wave-case! "wave/curvature" '(vec4 (wave_curvature p (fl 2 5) (fl 0)) (fl 1)) 0.01)
(wave-case! "wave/caustic" '(vec4 (vec3 (caustic_light p (fl 1) (fl 2 5) (fl 0))) (fl 1)) 0.05)
(wave-case! "wave/far" '(vec4 (wave_slope p (fl 2 5) (fl 2)) (caustic_light p (fl 1) (fl 2 5) (fl 2)) (fl 1)) 0.05)
(do ((i 0 (+ i 1))) ((= i 8))
  (let* ((x (* i 0.17)) (z (* i 0.09)) (s (wave-slope waves x z 2.5)) (e 0.0001))
    (js-method host "cpu" i x z (car s) (cdr s)
      (/ (- (wave-height waves (+ x e) z 2.5) (wave-height waves (- x e) z 2.5)) (* 2.0 e))
      (/ (- (wave-height waves x (+ z e) 2.5) (wave-height waves x (- z e) 2.5)) (* 2.0 e)))))
(js-method host "finish")
