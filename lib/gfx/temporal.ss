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

;; Temporal anti-aliasing, and upsampling from a smaller render.
;;
;;   (define ta (make-temporal 1920 1080 1280 720))
;;   ;; per frame: shift the projection by less than a pixel ...
;;   (define j (temporal-jitter ta))
;;   (define vp (jitter-projection unjittered-vp (car j) (cdr j)))
;;   ;; ... draw color, depth and motion at 1280x720 with vp, then,
;;   ;; with blending and the depth test off:
;;   (temporal-run! ta color depth motion (m4-inverse unjittered-vp))
;;   (grade-run! grade (temporal-texture ta) #f 'aces 1.0 1920 1080)
;;
;; Each frame samples the scene at slightly different places; the result
;; of earlier frames is carried along the motion of each surface and the
;; new samples are mixed in.  Equal sizes give anti-aliasing, a smaller
;; input gives detail finer than any one of its frames holds.
;;
;; Inputs are texture slots of the input size:
;;   color    linear radiance
;;   depth    hardware depth in [0,1], 1 meaning nothing was drawn
;;   motion   what motion_vector returns, in a float texture:
;;              xy  how far the surface moved on screen, in texture units,
;;                  from clip positions that both carry their jitter --
;;                  so the previous position is this frame's vertex under
;;                  the last frame's jittered matrix
;;              z   clip w of the previous position, which is compared
;;                  with the w kept in the history
;;              w   reactivity, below
;;
;; Reactivity says how far the motion vector can be trusted.  0 is an
;; ordinary surface.  Up to 1 discounts the history, for content that
;; changes in place.  A NEGATIVE value discounts it by the same amount
;; and says the content flows although its vector reports rest, as an
;; image mirrored in water does: every pixel is then refreshed at one
;; rate, since favouring the pixels nearest a sample would print the
;; input grid onto the moving image.
;;
;; The result keeps clip w in alpha, 0 for background; read its rgb.
;; Background keeps no history, so a silhouette against it is smoothed
;; within one frame only.
;;
(library (gfx temporal)
  (export make-temporal temporal? temporal-jitter temporal-phases
          jitter-projection temporal-run! temporal-reset! temporal-texture
          motion-shader-functions temporal-shaders)
  (import (rnrs) (gfx gl) (gfx fx))

  ;; ---- jitter ----

  (define ($halton n base)
    (let loop ((n n) (f (/ 1.0 base)) (sum 0.0))
      (if (= n 0) sum
          (loop (div n base) (/ f base) (+ sum (* f (mod n base)))))))

  ;; Shifting clip x by jx * w moves the image by jx in clip units at
  ;; every depth.  m is column-major, as in (gfx mat).
  (define (jitter-projection m jx jy)
    (let ((out (make-vector 16 0.0)))
      (do ((c 0 (+ c 4))) ((= c 16) out)
        (let ((w (vector-ref m (+ c 3))))
          (vector-set! out c (+ (vector-ref m c) (* jx w)))
          (vector-set! out (+ c 1) (+ (vector-ref m (+ c 1)) (* jy w)))
          (vector-set! out (+ c 2) (vector-ref m (+ c 2)))
          (vector-set! out (+ c 3) w)))))

  ;; now and before are clip positions, interpolated undivided
  (define $motion-shader-functions
    '((define (motion_vector (vec4 now) (vec4 before) (float reactive)) vec4
        (return (vec4 (* (- (/ now.xy now.w) (/ before.xy before.w)) (fl 0 5))
                      before.w reactive)))))
  (define (motion-shader-functions) $motion-shader-functions)

  ;; ---- the resolve ----

  (define $temporal-fs
    '((precision highp float) (precision highp sampler2D)
      (uniform sampler2D u_current) (uniform sampler2D u_history)
      (uniform sampler2D u_depth) (uniform sampler2D u_motion)
      (uniform vec2 u_size) (uniform vec2 u_source) (uniform vec2 u_linear)
      (uniform vec2 u_jitter) (uniform vec2 u_before)
      (uniform float u_valid) (uniform float u_weight)
      (define (to_ycocg (vec3 c)) vec3
        (return (vec3 (dot c (vec3 "0.25" "0.5" "0.25"))
                      (* (- c.r c.b) (fl 0 5))
                      (dot c (vec3 "-0.25" "0.5" "-0.25")))))
      (define (from_ycocg (vec3 c)) vec3
        (return (vec3 (- (+ c.x c.y) c.z) (+ c.x c.z) (- c.x c.y c.z))))
      ;; Bilinear, but each texel is judged by its own depth first:
      ;; blending depths would admit the background behind a thin edge.
      (define (surface_history (vec2 uv) (float expected)) vec4
        (local vec2 p (- (* uv u_size) (fl 0 5)))
        (local vec2 base (floor p)) (local vec2 f (- p base))
        (local vec3 sum (vec3 (fl 0))) (local float total (fl 0))
        (for (int y 0 (< y 2) (+ y 1))
          (for (int x 0 (< x 2) (+ x 1))
            (local vec2 o (vec2 (float x) (float y)))
            (local vec2 at (clamp (+ base o) (vec2 (fl 0)) (- u_size (fl 1))))
            (local vec4 h (texture2D u_history (/ (+ at (fl 0 5)) u_size)))
            (local vec2 w (mix (- (fl 1) f) f o))
            (local float k (* w.x w.y (- (fl 1)
              (smoothstep (* expected "0.004") (* expected "0.01") (abs (- h.a expected))))))
            (set! sum (+ sum (* h.rgb k)))
            (set! total (+ total k))))
        (return (vec4 (/ sum (max total "0.00001")) total)))
      (define (main) void
        (local vec2 uv (/ gl_FragCoord.xy u_size))
        (local vec2 scale (/ u_size u_source))
        ;; input texel i holds the scene at (i + 0.5) / source - jitter / 2
        (local vec2 p (- (* (+ uv (* u_jitter (fl 0 5))) u_source) (fl 0 5)))
        (local vec2 base (floor (+ p (fl 0 5))))
        (local vec3 low (vec3 "10000000000.0")) (local vec3 high (vec3 "-10000000000.0"))
        (local vec3 sum (vec3 (fl 0))) (local vec3 square (vec3 (fl 0)))
        ;; Two reconstructions.  The narrow one is measured in OUTPUT
        ;; pixels, which is what lets a still view converge to output
        ;; detail; alone, in one frame, it shows the input grid.  The
        ;; wide one spans the spacing of the samples and stands in
        ;; wherever there is no history to fill the gaps.
        (local vec3 near (vec3 (fl 0))) (local float near_total (fl 0))
        (local vec3 soft (vec3 (fl 0))) (local float soft_total (fl 0))
        (local float spread (/ (fl 4) (+ (fl 1) (* "2.8" (- (* scale.x scale.y) (fl 1))))))
        (local float confidence (fl 0))
        (for (int y -1 (< y 2) (+ y 1))
          (for (int x -1 (< x 2) (+ x 1))
            (local vec2 at (clamp (+ base (vec2 (float x) (float y))) (vec2 (fl 0)) (- u_source (fl 1))))
            (local vec4 s (texture2D u_current (/ (+ at (fl 0 5)) u_source)))
            (local vec3 c (to_ycocg s.rgb))
            (local vec2 d (* (- at p) scale))
            (local float n (exp (* (fl -4) (dot d d))))
            (local float w (exp (- (* spread (dot d d)))))
            (set! near (+ near (* s.rgb n))) (set! near_total (+ near_total n))
            (set! soft (+ soft (* s.rgb w))) (set! soft_total (+ soft_total w))
            (set! confidence (max confidence n))
            (set! low (min low c)) (set! high (max high c))
            (set! sum (+ sum c)) (set! square (+ square (* c c)))))
        (set! near (/ near (max near_total "0.00001")))
        (set! soft (/ soft (max soft_total "0.00001")))
        (local vec2 center (/ (+ (clamp base (vec2 (fl 0)) (- u_source (fl 1))) (fl 0 5)) u_source))
        (local vec4 depth (texture2D u_depth center))
        (if (>= depth.r "0.999999")
          (set! gl_FragColor (vec4 soft (fl 0)))
          (return))
        (local float here (/ (fl 1) (max (+ (* u_linear.x depth.r) u_linear.y) "0.0000001")))
        (set! gl_FragColor (vec4 soft here))
        ;; the vector holds the difference of the two jitters; the
        ;; history has none, so put it back
        (local vec4 motion (texture2D u_motion center))
        (local vec2 old_uv (+ (- uv motion.xy) (* (- u_jitter u_before) (fl 0 5))))
        (local vec2 inside (* (step (vec2 (fl 0)) old_uv) (step old_uv (vec2 (fl 1)))))
        (local float trust (* u_valid inside.x inside.y (- (fl 1) (step "0.99" (abs motion.w)))))
        (if (< trust (fl 0 5)) (return))
        (local vec4 old (surface_history old_uv motion.z))
        (if (< old.a "0.1") (return))
        ;; Clip the history to the colors around the pixel, toward their
        ;; middle so that hue survives.  The neighborhood was sampled at
        ;; input size, so the box widens by the ratio: detail finer than
        ;; the input lies outside a tight one.
        (local vec3 mean (/ sum (fl 9)))
        (local vec3 sigma (* (sqrt (max (- (/ square (fl 9)) (* mean mean)) (vec3 (fl 0))))
                             "1.25" (max scale.x (fl 1))))
        (set! low (max low (- mean sigma))) (set! high (min high (+ mean sigma)))
        (local vec3 middle (* (+ low high) (fl 0 5)))
        (local vec3 extent (max (* (- high low) (fl 0 5)) (vec3 "0.0001")))
        (local vec3 offset (- (to_ycocg old.rgb) middle))
        (local vec3 over (/ (abs offset) extent))
        (local vec3 kept (+ middle (/ offset (max (fl 1) (max over.x (max over.y over.z))))))
        (local float weight (* u_weight (- (fl 1) (abs motion.w)) old.a))
        ;; motion in input pixels: resampling softens the history a
        ;; little every frame, most visibly where contrast is high
        (local float speed (length (* (- uv old_uv) u_source)))
        (local float contrast (/ (- high.x low.x) (max mean.x "0.05")))
        (set! weight (* weight (mix (fl 1) "0.55" (smoothstep (fl 0) (fl 12) speed))
                        (mix (fl 1) "0.35" (* (smoothstep "0.25" (fl 1) contrast)
                                              (smoothstep (fl 0 5) (fl 5) speed)))))
        ;; How far clipping had to move the history, not how far it is
        ;; from this sample: jittered samples differ at an edge every
        ;; frame, and that difference is the detail being collected.
        (local float was (dot old.rgb (vec3 "0.25" "0.5" "0.25")))
        (local float change (/ (abs (- kept.x was)) (max "0.05" (max kept.x was))))
        (set! weight (* weight (- (fl 1) (smoothstep "0.1" "0.45" change))))
        ;; A sample far from this pixel says little about it.  Lean on
        ;; that, and on the narrow kernel, only as far as the history is
        ;; there to fill in between samples.
        (local float held (* (step (fl 0) motion.w) (smoothstep "0.45" "0.95" (/ weight u_weight))))
        (set! confidence (mix (fl 1) confidence held))
        (local float fresh (* (- (fl 1) weight) confidence confidence))
        (local vec3 past (max (from_ycocg kept) (vec3 (fl 0))))
        (set! gl_FragColor
              (vec4 (/ (+ (* (mix soft near held) fresh) (* past weight))
                       (max (+ fresh weight) "0.00001"))
                    here)))))

  (define-record-type ($temporal $make-temporal temporal?)
    (fields (immutable quad $temporal-quad)
            (immutable targets $temporal-targets)
            (immutable w $temporal-w) (immutable h $temporal-h)
            (immutable weight $temporal-weight)
            (immutable phases temporal-phases)
            (mutable frame $temporal-frame $temporal-frame!)
            ;; jitter of the frame in the history, #f when there is none
            (mutable before $temporal-before $temporal-before!)))

  ;; weight is the share of the history in a still pixel (0.82)
  (define (make-temporal width height input-width input-height . options)
    (let ((weight (if (pair? options) (car options) 0.82)))
      (unless (and (> input-width 0) (> input-height 0)
                   (<= input-width width) (<= input-height height)
                   (> weight 0) (< weight 1))
        (error 'make-temporal "needs 0 < input size <= output size, 0 < weight < 1"
               width height input-width input-height weight))
      ;; eight samples per output pixel before the pattern repeats
      (let ((phases (exact (ceiling (/ (* 8.0 width height) (* input-width input-height))))))
        ($make-temporal (fx-fullscreen! $temporal-fs)
                        (vector (fx-target-hdr! width height) (fx-target-hdr! width height))
                        input-width input-height weight phases 0 #f))))

  ;; clip-space x and y for the frame about to be drawn; the same answer
  ;; until temporal-run! finishes that frame
  (define (temporal-jitter t)
    (let ((n (+ 1 (mod ($temporal-frame t) (temporal-phases t)))))
      (cons (/ (- (* 2.0 ($halton n 2)) 1.0) ($temporal-w t))
            (/ (- (* 2.0 ($halton n 3)) 1.0) ($temporal-h t)))))

  ;; forget the history: after a cut, or a jump of the camera
  (define (temporal-reset! t) ($temporal-before! t #f))

  (define ($temporal-target t offset)
    (vector-ref ($temporal-targets t) (mod (+ ($temporal-frame t) offset) 2)))
  ;; the last finished frame; a different slot every frame
  (define (temporal-texture t) (fx-target-texture ($temporal-target t 1)))

  ;; inverse is that of the UNJITTERED view-projection.  Leaves its own
  ;; target bound; texture units 0 to 3 are used and released.
  (define (temporal-run! t color depth motion inverse)
    (let* ((target ($temporal-target t 0)) (quad ($temporal-quad t)) (p (fx-quad-program quad))
           (jitter (temporal-jitter t)) (before (or ($temporal-before t) jitter))
           ;; the last row of an inverse perspective is affine in depth
           (x (vector-ref inverse 11)) (y (vector-ref inverse 15)))
      (define (sampler! name unit texture)
        (cmd-bind-texture! unit texture)
        (fx-uniform! p name unit))
      (do ((unit 0 (+ unit 1))) ((= unit 4)) (cmd-unbind-texture! unit))
      (fx-bind-target! target)
      (fx-fullscreen-use! quad 0.0)
      (sampler! 'u_current 0 color)
      (sampler! 'u_history 1 (temporal-texture t))
      (sampler! 'u_depth 2 depth)
      (sampler! 'u_motion 3 motion)
      (fx-uniform! p 'u_size (fx-target-width target) (fx-target-height target))
      (fx-uniform! p 'u_source ($temporal-w t) ($temporal-h t))
      (fx-uniform! p 'u_linear (* 2.0 x) (- y x))
      (fx-uniform! p 'u_jitter (car jitter) (cdr jitter))
      (fx-uniform! p 'u_before (car before) (cdr before))
      (fx-uniform! p 'u_valid (if ($temporal-before t) 1.0 0.0))
      (fx-uniform! p 'u_weight ($temporal-weight t))
      (fx-fullscreen-draw! quad)
      (do ((unit 0 (+ unit 1))) ((= unit 4)) (cmd-unbind-texture! unit))
      ($temporal-before! t jitter)
      ($temporal-frame! t (+ ($temporal-frame t) 1))))

  ;; every shader this library compiles, as (name dialect vertex fragment)
  (define (temporal-shaders)
    (list (list 'resolve 'es100 #f $temporal-fs))))
