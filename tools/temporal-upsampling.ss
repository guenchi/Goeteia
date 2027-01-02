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

;; The program test/temporal-upsampling-on-gpu.mjs runs in a browser: it
;; drives (gfx temporal) over frames the host object Fixture draws from
;; an analytic scene, and records what came out.  It judges nothing; the
;; .mjs cell knows the scene and compares.
(import (rnrs) (web js) (gfx gl) (gfx fx) (gfx mat) (gfx temporal))

(define host (js-get (js-global) "Fixture"))
(define out (js->number (js-get host "out")))
(define in (js->number (js-get host "in")))
(fx-init! (js-get host "canvas"))

(define (input name)
  (let ((slot (fx-texture!))) (js-method host "adopt" name) slot))
(define color (input "color"))
(define depth (input "depth"))
(define motion (input "motion"))

;; the host reads distance from this projection: near 0.1, far 200
(define inverse (m4-inverse (m4-perspective 0.9 1.0 0.1 200.0)))
(define ta (make-temporal out out in in))
(js-set! host "phases" (temporal-phases ta))

(define (frame! name k)
  (let ((j (temporal-jitter ta)))
    (js-method host "frame" name k (car j) (cdr j))
    (cmd-begin!) (cmd-blend! 'off) (cmd-depth! #f)
    (temporal-run! ta color depth motion inverse)
    (cmd-bind-texture! 0 (temporal-texture ta)) (cmd-flush!)
    (js-method host "record" name k)))
(define (sequence! name count)
  (temporal-reset! ta)
  (do ((k 0 (+ k 1))) ((= k count)) (frame! name k)))

(sequence! "still" 36)
(sequence! "moving" 36)
(sequence! "flowing" 36)
(sequence! "flowing-unmarked" 36)
(sequence! "wave" 1)
;; frame 1 shows another picture; only its depth decides what survives
(sequence! "same-surface" 2)
(sequence! "revealed" 2)
(sequence! "background" 2)
(js-method host "finish")
