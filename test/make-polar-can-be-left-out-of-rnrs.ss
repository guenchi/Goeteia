;; expect: #t
;; make-polar is an (rnrs) export (ledger R124, since M68), so a program may leave it out of its import and define
;; its own.  The other half of the export, that a program's own definition under a plain (import (rnrs)) is refused,
;; is a row of test/import-refusals.mjs, since the .ss runner cannot expect a compile error.
;;
;; Why this cell exists: removing make-polar from $rnrs-exports leaves it visible to programs (bound-in-scope? binds
;; every prelude definition that is not exported), so no M68 cell saw that mutant (M68 mutant j).  Here the except
;; clause names make-polar, which is an error when (rnrs) does not export it.
;;
;; ON THE TREE BEFORE M68 (7938e6a), and under M68's mutant j, the stage0 compile fails: except names a name (rnrs)
;; does not export.
(import (except (rnrs) make-polar))

(define (make-polar m a) (list 'mine m a))

(display (equal? (make-polar 1 2) '(mine 1 2)))
