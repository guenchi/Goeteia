;; expect: #t
;; Print every shader this tree can emit, so that something outside
;; Scheme can hand them to a real GLSL compiler.
;;
;; This is not a test -- it is the first half of
;; test/shader-compile.mjs, which runs it and compiles what it prints.
;;
;; It lives in tools/ and not in test/ because in test/ a program's whole
;; stdout IS its verdict: this one printed twenty-two shaders where the
;; runner expected `#t`, and failed on all three targets.  That is the
;; same trap that made a test's own stand-down announcement fail it
;; earlier the same night, in a second form: a directory where printing
;; is the answer is no place for a program whose job is to print.
;;
;; The last entry is deliberately invalid.  Without it, "everything
;; compiled" could also mean the compiler was never reached: the page
;; verifier's GL answers true to every shader it is shown, so a run
;; against a stub would look identical to a run against a compiler.
(import (rnrs) (gfx glsl) (gfx surface)
        (gfx fx) (gfx ibl) (gfx post) (gfx sprite) (gfx scene)
        (gfx mat) (gfx lod) (gfx srgb)
        (gfx gltf) (gfx mesh) (gfx particles)
        (gfx gtao) (gfx shafts) (gfx waves) (gfx temporal))

(define (render dialect forms)
  (cond ((not forms) "")
        ((string=? dialect "es300") (glsl300-fs->string forms))
        (else (glsl->string forms))))
(define (render-vs dialect forms)
  (cond ((not forms) "")
        ((string=? dialect "es300") (glsl300-vs->string forms))
        (else (glsl->string forms))))

(define (emit! lib rows)
  (for-each
   (lambda (row)
     (let ((name (car row)) (dialect (symbol->string (cadr row)))
           (vs (caddr row)) (fs (cadddr row)))
       (display "=== ") (display lib) (display "/") (display name)
       (display " ") (display dialect) (newline)
       (display "--- vertex ---") (newline)
       (display (render-vs dialect vs)) (newline)
       (display "--- fragment ---") (newline)
       (display (render dialect fs)) (newline)))
   rows))

;; A function set is not a program, so a real compiler cannot read one
;; on its own.  Wrapping it in the smallest program that CALLS every
;; function is stronger than compiling the text would have been,
;; because the call sites make the compiler check the SIGNATURES.
;;
;; This comment used to add "and a function nobody calls is dead code a
;; driver is free to discard before it ever looks at the body", and that
;; half was wrong.  Measured against the compiler this tree actually
;; uses, with nothing calling the function: a call to an undefined
;; function, a reference to an undeclared identifier, a dimension
;; mismatch, and an int declared from a float literal were all four
;; refused, each with a line number.  A body is checked whether or not
;; it is reached.
;;
;; So what a call site buys is precise, and it is the part no other
;; check here covers: a parameter list nothing calls is a parameter list
;; nothing has ever disagreed with.
;; The dialect is a parameter because derivatives are not in every
;; one: dFdx and dFdy are core in ES 3.00 and need
;; GL_OES_standard_derivatives in ES 1.00, and a set that uses them
;; compiled here as es100 fails on a real compiler with "no matching
;; overloaded function" -- which is the emitter doing its job.
(define (emit-functions! lib fns calls . dialect)
  (emit! lib
         (list (list "functions" (if (pair? dialect) (car dialect) 'es100)
                     '((attribute vec2 a_pos)
                       (define (main) void
                         (set! gl_Position (vec4 a_pos (fl 0) (fl 1)))))
                     (append '((precision highp float)) fns
                             (list (list 'define '(main) 'void
                                         (list 'set! 'gl_FragColor calls))))))))

(emit! "fx" (fx-quad-shaders))
(emit! "ibl" (ibl-shaders))
(emit! "post" (post-shaders))
(emit! "gtao" (gtao-shaders))
(emit! "shafts" (shafts-shaders))
(emit! "temporal" (temporal-shaders))
(emit! "sprite" (sprite-shaders))
(emit! "scene" (scene-shaders))
(emit! "gltf" (gltf-shaders))
(emit-functions! "mat" (mat-shader-functions)
                 '(vec4 (safe_unit (vec3 (fl 1) (fl 2) (fl 2)))
                        (dot (rot_axis (vec3 (fl 1) (fl 0) (fl 0))
                                       (vec3 (fl 0) (fl 1) (fl 0)))
                             (vec3 (fl 1) (fl 1) (fl 1)))))
(emit-functions! "lod" (lod-shader-functions)
                 '(vec4 (lod_interval (fl 5) (fl 1) (vec2 (fl 1) (fl 2))
                                      (vec2 (fl 3) (fl 4)) (fl 1))
                        (dither_threshold gl_FragCoord.xy)
                        (fl 1)))
;; two waves are the fewest make-waves takes; wave_seen is called by the
;; other three, with a footprint that puts one wave on its fading slope
(emit-functions! "waves" (waves-shader-functions (make-waves 2 0.2 2.0 0.02 0.5 1.0))
                 '(vec4 (wave_slope gl_FragCoord.xy (fl 1 5) "0.06")
                        (dot (wave_curvature gl_FragCoord.xy (fl 1 5) "0.06")
                             (vec3 (fl 1) (fl 2) (fl 3)))
                        (caustic_light gl_FragCoord.xy (fl 0 8) (fl 1 5) "0.06")))
(emit-functions! "motion" (motion-shader-functions)
                 '(vec4 (* (motion_vector (vec4 gl_FragCoord.xy (fl 0) (fl 50))
                                          (vec4 gl_FragCoord.yx (fl 0) (fl 40)) (fl 0 5))
                           (fl 1))))
;; Distinct arguments per curve, none at a fixed point: channels below
;; and above the knee for Reinhard and Narkowicz's fit, a saturated
;; colour for Hill's (it is the case its output matrix handles
;; differently), and a mode taken from the pixel so that tonemap's
;; intervals are not all decided by one constant.
(emit-functions! "tonemap" (tonemap-shader-functions)
                 '(vec4 (+ (tonemap_reinhard (vec3 (fl 0 18) (fl 0 5) (fl 2)))
                           (tonemap_aces (vec3 (fl 0 25) (fl 1) (fl 3)))
                           (tonemap_aces_hill (vec3 (fl 4) (fl 0 1) "0.05"))
                           (tonemap (vec3 (fl 0 6) (fl 0 3) (fl 0 9)) gl_FragCoord.x))
                        (fl 1)))
;; Each call has one component on the straight segment near black --
;; 0.02 is at or below decode's 0.04045, 0.002 at or below encode's
;; 0.0031308 -- and the others on the curve, so both sides of each
;; step are reached.  0 and 1 are fixed points of both directions and
;; would reach neither side in a way that shows.
(emit-functions! "srgb" (srgb-shader-functions)
                 '(vec4 (+ (decode_srgb (vec3 "0.02" (fl 0 5) (fl 0 8)))
                           (encode_srgb (vec3 "0.002" (fl 0 25) (fl 0 6))))
                        (fl 1)))
;; EVERY function in the set is called from main, and that is the point
;; of the calls expression rather than a flourish: an uncalled function
;; is one whose PARAMETER LIST nothing has ever disagreed with, and
;; registering a set without reaching all of it checks every body and no
;; signature. The bodies are covered either way -- see the paragraph
;; below, which is a reading and not a belief. The sampler is declared
;; here because triplanar_color and triplanar_srgb take one, and it
;; rides in front of the function list so it lands after the precision
;; line. The srgb list is spliced ahead of surface-srgb's because
;; triplanar_srgb calls decode_srgb, in the order the DEPENDENCY note
;; in (gfx surface) gives; its result goes through encode_srgb so that
;; every function this entry emits is called.
;;
;; What a call buys, measured against ANGLE rather than assumed: a body
;; is checked whether or not anything calls it, and a call adds exactly
;; two objections, to the TYPES and to the ARITY. Transposing two
;; parameters of DIFFERENT types is refused; adding one is refused;
;; transposing two parameters of the SAME type compiles, with the call
;; left untouched, and returns the wrong number in silence. No argument
;; list can buy that one back, because a call site compares types and
;; never values.
;;
;; So the distinct values here are not for the compiler. They are for
;; anything that DRAWS these -- a transposition shows up in the pixels
;; only where the two arguments differ, and an argument list that
;; passed 1.0 twice would hide it there too. Seven of these lists
;; passed a repeated value when first written.
;;
;; water_shore_foam's depth is 0.15 and not something rounder because
;; the function returns before its body on a depth at or past
;; band + max(footprint, 0.001), which is 0.35 here. The first version
;; passed 0.5 and every pixel took that branch, so the call reached the
;; function and computed nothing -- reachable and dead at once. The
;; arithmetic: smoothstep(0, 0.1, 0.5) is 1, smoothstep(0.0625, 0.35,
;; 0.5) is 1, so contact is 0. At 0.15 contact is 0.78.
;;
;; The two bump vectors are 0.61, 0.38, 0.92 and not 0.5, 0.5, 1.0 for
;; the same kind of reason, one layer further in. apply_normal_map turns
;; a bump into bump*2-1, so 0.5, 0.5, 1.0 is exactly the z axis, and the
;; caller normalises what comes back -- which removes everything an
;; axis-aligned vector can carry about the basis it was multiplied by.
;; tangent_frame was therefore reached and could not affect the result:
;; perturbing its entire body left the drawn frame identical. Off the
;; axis it contributes again. Only these two occurrences are bumps; the
;; same triple appears as other arguments elsewhere and means something
;; else there.
(define surface-calls
  '(vec4 (+ (surface_normal (vec3 (fl 0) (fl 1) (fl 0))
                              (vec3 gl_FragCoord.x gl_FragCoord.y (fl 0))
                              gl_FragCoord.xy
                              (vec3 (fl 0 61) (fl 0 38) (fl 0 92))
                              (fl 1)
                              (?: (> gl_FragCoord.x (fl 0)) true false))
              (triplanar_color u_surface_tex
                              (vec3 gl_FragCoord.x gl_FragCoord.y (fl 0))
                              (vec3 (fl 0 5) (fl 0 25) (fl 0 25)))
              (triplanar_normal (vec3 (fl 0) (fl 1) (fl 0))
                               (vec3 (fl 0 5) (fl 0 5) (fl 1))
                               (vec3 (fl 0 6) (fl 0 4) (fl 0 9))
                               (vec3 (fl 0 45) (fl 0 55) (fl 0 8))
                               (vec3 (fl 0 5) (fl 0 25) (fl 0 25)))
              (surface_tangent (vec3 gl_FragCoord.x gl_FragCoord.y (fl 0))
                              gl_FragCoord.xy
                              (vec3 (fl 0) (fl 1) (fl 0)))
              (skin_diffuse (vec3 (fl 0) (fl 1) (fl 0))
                           (vec3 (fl 0 6) (fl 0 8) (fl 0))
                           (vec3 (fl 0 5) (fl 0 5) (fl 1)))
              (leaf_transmission (vec3 (fl 0 5) (fl 0 5) (fl 1))
                                (vec3 (fl 0) (fl 0) (fl 1))
                                (vec3 (fl 0 6) (fl 0 8) (fl 0))
                                (vec3 (fl 0) (fl 1) (fl 0))
                                gl_FragCoord.x)
              (water_transmission (vec3 (fl 0 5) (fl 0 5) (fl 1))
                                 (vec3 (fl 0 2) (fl 0 4) (fl 0 6))
                                 (vec3 (fl 0 1) (fl 0 2) (fl 0 3))
                                 gl_FragCoord.x)
              (ambient_diffuse (vec3 (fl 0 5) (fl 0 5) (fl 1))
                              (fl 0 5)
                              (vec3 (fl 0) (fl 1) (fl 0))
                              (vec3 (fl 0 2) (fl 0 2) (fl 0 2))
                              (vec3 (fl 0 6) (fl 0 7) (fl 0 9))))
           (+ (dot (apply_normal_map
                    (tangent_frame (vec3 (fl 0) (fl 1) (fl 0))
                                   (vec3 gl_FragCoord.x gl_FragCoord.y (fl 0))
                                   gl_FragCoord.xy
                                   true)
                    (vec3 (fl 0 61) (fl 0 38) (fl 0 92))
                    (fl 1))
                   (vec3 (fl 1) (fl 1) (fl 1)))
              (fiber_specular (vec3 (fl 1) (fl 0) (fl 0))
                             (vec3 (fl 0) (fl 1) (fl 0))
                             (fl 0 5))
              (cloth_sheen (vec3 (fl 0) (fl 1) (fl 0))
                          (vec3 (fl 0) (fl 0) (fl 1))
                          (vec3 (fl 0 6) (fl 0 8) (fl 0)))
              (filtered_roughness (vec3 (fl 0) (fl 1) (fl 0)) (fl 0 5))
              (surface_height_blend gl_FragCoord.x (fl 0 5) (fl 0 3) (fl 0 1))
              (shore_wetness gl_FragCoord.x (fl 0 5) (fl 0 25))
              (water_path_length (vec3 gl_FragCoord.x (fl 2) (fl 0))
                               (vec3 (fl 0) (fl 0) (fl 0))
                               (fl 1))
              (water_foam_hash gl_FragCoord.xy)
              (water_foam_noise gl_FragCoord.xy)
              (water_shore_foam gl_FragCoord.xy (fl 0 15) (fl 0 1)
                                gl_FragCoord.x (fl 0 25))
              (dot (rot_axis (vec3 (fl 1) (fl 0) (fl 0))
                             (vec3 (fl 0) (fl 1) (fl 0)))
                   (vec3 (fl 1) (fl 1) (fl 1))))))
(emit-functions! "surface" (append '((uniform sampler2D u_surface_tex))
                                   (mat-shader-functions)
                                   (srgb-shader-functions)
                                   (surface-shader-functions)
                                   (surface-srgb-shader-functions))
                 `(vec4 (+ (encode_srgb
                            (triplanar_srgb u_surface_tex
                                            (vec3 gl_FragCoord.y gl_FragCoord.x (fl 0))
                                            (vec3 (fl 0 2) (fl 0 3) (fl 0 5))))
                           ,(cadr surface-calls))
                        ,(caddr surface-calls))
                 'es300)
;; The same list without (gfx srgb): mat and surface alone, as a caller
;; that never uses triplanar_srgb splices them.  That combination has
;; to keep compiling.  The entry above supplies srgb, so it cannot show
;; a function in surface's main list coming to depend on srgb; this one
;; is refused by the compiler when that happens.
(emit-functions! "surface-alone" (append '((uniform sampler2D u_surface_tex))
                                         (mat-shader-functions)
                                         (surface-shader-functions))
                 surface-calls
                 'es300)

(emit! "mesh" (mesh-shaders))
(emit! "particles" (particles-shaders))

;; Forms rather than a library: parameter qualifiers, a top-level
;; constant and the two loop exits, which no library shader uses yet.
;; They are the forms test/glsl-qualifiers-const-and-loop-exits.ss
;; reads as text; here a real compiler reads them, in both dialects --
;; the call passes an inout and an out argument, so the compiler checks
;; that both are l-values of the declared types.
(define glsl-forms-vs
  '((attribute vec2 a_pos)
    (define (main) void (set! gl_Position (vec4 a_pos (fl 0) (fl 1))))))
(define glsl-forms-fs
  '((precision mediump float)
    (const float K (fl 2))
    (define (f (inout vec3 a) (out float b) (in float c) (float d)) float
      (set! a (* a c)) (set! b (+ c d)) (return K))
    (define (main) void
      (local vec3 v (vec3 (fl 1)))
      (local float w (fl 0))
      (local float r (fl 0))
      (for (int i 0 (< i 4) (+ i 1))
        (if (== i 2) (continue))
        (if-else (> i 2) ((break)) ((set! r (f v w K (fl 1))))))
      (set! gl_FragColor (vec4 v (+ w r))))))
(emit! "glsl-forms"
       (list (list "qualifiers-const-loop-exits" 'es100 glsl-forms-vs glsl-forms-fs)
             (list "qualifiers-const-loop-exits" 'es300 glsl-forms-vs glsl-forms-fs)))

;; A call statement: a void function whose effect is its inout argument,
;; called with (call ...), in both dialects -- the compiler checks that the
;; argument is an l-value of the parameter's type.  The same forms as
;; test/glsl-call-statement.ss reads as text.
(define glsl-call-fs
  '((precision mediump float)
    (define (bump (inout vec3 a) (in float k)) void (set! a (* a k)))
    (define (main) void
      (local vec3 v (vec3 (fl 1)))
      (call bump v (fl 2))
      (set! gl_FragColor (vec4 v (fl 1))))))
(emit! "glsl-forms"
       (list (list "call-statement" 'es100 glsl-forms-vs glsl-call-fs)
             (list "call-statement" 'es300 glsl-forms-vs glsl-call-fs)))

;; the control: a vertex shader a real compiler must refuse
(display "=== control/known-bad es100") (newline)
(display "--- vertex ---") (newline)
(display (glsl->string '((define (main) void (local int n (fl 1 0)))))) (newline)
(display "--- fragment ---") (newline)
(newline)
(display #t)
