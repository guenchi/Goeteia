#!/bin/sh
# Compile and run every test, with the Chez-hosted compiler (stage0)
# and, if goeteia.wasm is present, with the self-hosted compiler
# (stage1).  Each test also compiles and runs on the JS target, whose
# emitted text must agree between hosts byte-for-byte.  Each test's
# first line declares the expected output as ";; expect: <value>".
cd "$(dirname "$0")"
# The files whose contents identify the tree under test.  It is defined
# here, before anything is printed, because it is also answered on its
# own: `run-tests.sh --digest-files` prints the list and stops, and
# test/digest-reach-is-decided.mjs reads that answer rather than keeping
# a second copy of it.  Why each line is here is told beside digest_now.
digest_files() {
    printf '%s\n' run-tests.sh goeteia.wasm bin/goeteiac \
        build.sh build-self.sh rebuild.sh package.json
    find test src lib rt bin tools docs examples -type f \
         \( -name '*.ss' -o -name '*.mjs' -o -name '*.sh' -o -name '*.json' \
            -o -name '*.sc' -o -name '*.tsv' -o -name '*.glb' \
            -o -name '*.html' -o -name '*.py' -o -name '*.input' \
            -o -name '*.md' \) \
         2>/dev/null | sort
}
if [ "${1-}" = --digest-files ]; then digest_files; exit 0; fi
fail=0
# Compiler output goes to a directory unique to THIS invocation.  The
# paths used to be fixed (/tmp/goeteia-test*.wasm), so two runs of this
# script at once overwrote each other's artifacts: the second run's
# `cmp` compared bytes from two different tests and reported cross-host
# failures for most of the tree, with a `got` from whichever test wrote
# last.  Three times across two batches, and every time the red looked
# exactly like a real defect -- so the cost is not the wasted run, it is
# that the evidence from a colliding run is worthless in BOTH
# directions.
T=$(mktemp -d "${TMPDIR:-/tmp}/goeteia-tests.XXXXXX") || exit 1
# CLEANUP ON EXIT, AND EXIT ON A SIGNAL -- two traps and not one, because
# one was measured doing something worse than not cleaning up.
#
# `trap 'rm -rf "$T"' EXIT INT TERM` runs the handler on TERM and then
# LETS THE SCRIPT CONTINUE: a handler that does not exit returns to where
# the signal arrived.  So the whole artifact directory was removed while
# the run kept going, and every remaining cell failed trying to write
# into it.  Measured, in this tree, on two runs stopped on 2026-09-18:
#
#   FAIL test/import-specs.ss (stage0 compile error)
#   Exception in open-file-output-port: ... /goeteia-tests.7KlYFA/test.wasm:
#     no such file or directory
#
# One of those logs reports 12 failures of which 6 are real.  That is the
# expensive part: an interrupted run does not merely stop, it MANUFACTURES
# failures that name real test files, and a reader who counts them gets a
# number that is wrong in the direction of alarm.
#
# So the signal traps only exit, and the EXIT trap -- which they reach --
# does the removing.  128+signo is the conventional status for dying of a
# signal, and it keeps "stopped" distinguishable from any cell's verdict.
trap 'rm -rf "$T"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# enable JSPI (js-await suspension) when this node accepts the flag
JSPI=""
if ${NODE-node} --experimental-wasm-jspi -e 1 >/dev/null 2>&1; then
    JSPI="--experimental-wasm-jspi"
fi
# A HANG is the one failure this harness could not report.  A test
# that never returns produces no output and no exit status, so the run
# sits there and any notification about it reads as "still going" --
# which is what a slow run looks like too.  Three hangs happened while
# this batch was written (a prelude predicate spinning on a circular
# list, the JSON writer following one, and a mutation run), and none
# of them would have failed a gate: they would have stalled it.
#
# So every compile and every run gets a wall-clock bound, and going
# past it prints a line naming the suite.  Where timeout(1) is absent
# the run still works -- and SAYS so, loudly, because a guard that is
# quietly not there is the shape of defect this was added for.
ERRF="$T/stderr.txt"
TLIMIT=${GOETEIA_TEST_TIMEOUT-180}
if command -v timeout >/dev/null 2>&1; then CAP="timeout $TLIMIT"
elif command -v gtimeout >/dev/null 2>&1; then CAP="gtimeout $TLIMIT"
else
    CAP=""
    echo "WARNING: no timeout(1) here -- a hanging test will STALL this run,"
    echo "         not fail it.  Install coreutils to get the bound back."
fi
# 124 is timeout(1)'s own code for "the command outlived the bound".
timed_out() { [ -n "$CAP" ] && [ "$1" -eq 124 ]; }

# A run that TRAPPED did not answer the question wrongly -- it stopped.
# Every cell after the trap silently did not run, so the failures on
# screen are a LOWER BOUND on what is broken, and a reader who counts
# them gets a smaller number than the truth.  This matters here because
# a wasm type trap (`illegal cast`) is not a Scheme condition: `guard`
# cannot catch it, a test file cannot report it, and the only outward
# sign is a non-zero exit beside a partial transcript.  Measured once,
# on a mutant that broke the audio graph: one FAIL line was printed and
# four more cells never ran.
crashed() { [ "$1" -ne 0 ] && ! timed_out "$1"; }

# The verdict for one run of one test, from BOTH of the things a run
# produces.  Matching stdout used to be the whole test: a program
# that printed the expected answer and then exited 7 was reported ok,
# and the round exited 0.  A process that answers correctly and dies is
# not a process that passed -- it is one whose answer arrived before
# whatever killed it, and the two are only the same if nothing after the
# answer mattered.  So the exit code is a second, independent condition,
# and the message says which of the two failed.
verdict() { # stage want got exitcode -> prints, sets fail
    _stage=$1; _want=$2; _got=$3; _ec=$4
    if [ "$_got" = "$_want" ] && [ "$_ec" -eq 0 ]; then
        # stage0's ok line carries no suffix, as it always has.  Not
        # cosmetic: the gate's reader and three months of logs are
        # written against these exact lines, and a refactor that made
        # every passing line different would be a change to the output
        # of the whole suite smuggled in with a change to one condition.
        if [ "$_stage" = stage0 ]; then echo "ok   $t"; else echo "ok   $t ($_stage)"; fi
        return 0
    fi
    if [ "$_got" = "$_want" ]; then
        echo "FAIL $t ($_stage: the answer was right and the process exited $_ec)"
    else
        echo "FAIL $t ($_stage: want '$_want', got '$_got')"
        say_if_crashed "$_ec"
    fi
    fail=1
}

# Every .mjs test goes through here, and through $CAP.  Thirty copies of
# the same four lines is how two thirds of this script's surface came to
# have no timeout on it at all: the bound was added to the .ss runs, and
# each new .mjs check was written by copying the block above it, which
# did not have one.  A hanging .mjs test STALLED the whole round
# rather than failing it -- the exact failure the cap exists for.
#
# Some of these print a transcript worth seeing when they fail and
# nothing worth seeing when they pass; `quiet` is that case.
run_mjs() { # testfile [quiet]
    if [ "$2" = quiet ]; then
        $CAP ${NODE-node} "$1" >/dev/null 2>&1; ec=$?
    else
        $CAP ${NODE-node} "$1"; ec=$?
    fi
    if [ $ec -eq 0 ]; then
        echo "ok   $1"
    else
        if [ "$2" = quiet ]; then $CAP ${NODE-node} "$1" 2>&1 | tail -20; fi
        if timed_out $ec; then
            echo "TIMEOUT $1 after ${TLIMIT}s"
        else
            echo "FAIL $1"
        fi
        fail=1
    fi
}
say_if_crashed() {
    crashed "$1" && echo "     ^ the run ENDED EARLY (exit $1): cells after that point did not run," \
                 && echo "       so the failures above are a lower bound, not the whole list"
}

# A test that could not measure what it wanted says so on a line of its
# own.  That line is a note to the reader, not part of the value under
# test: leaving it in the captured output makes the ANNOUNCEMENT fail the
# test (which is what happened -- a discard path went red the first time
# it ran, on stdout being the verdict), and dropping it makes the discard
# invisible, which is the shape the announcement exists to prevent.  So
# it is lifted out of the comparison and printed.
NOTE_RE='^[[:space:]]*NOT (MEASURED|EXERCISED) HERE'
lift_notes() { # raw-output -> prints notes, sets $got to the rest
    printf '%s\n' "$1" | grep -E "$NOTE_RE" || true
    got=$(printf '%s\n' "$1" | grep -vE "$NOTE_RE" || true)
}

# stderr is kept, not thrown away.  A callback that raises cannot
# carry the error back into the host, so lib/web/js.ss answers undefined
# and REPORTS to the console -- deliberately, because an error on every
# animation frame is otherwise invisible.  That report went to stderr,
# and this script compares stdout, so the report nobody reads was being
# printed fifty-one times a round while every test involved passed.
# A diagnostic that is written and never read is worse than none: it
# costs the run its cycles and buys a belief that someone is watching.
run_one() { # wasmfile testfile   -- stdout to the caller, stderr to $ERRF
    input="${2%.ss}.input"
    if [ -f "$input" ]; then
        $CAP ${NODE-node} $JSPI rt/run.mjs "$1" "$input" 2>"$ERRF"
    else
        $CAP ${NODE-node} $JSPI rt/run.mjs "$1" 2>"$ERRF"
    fi
}

# What a run wrote to stderr that is a REPORT rather than a diagnostic
# of a failure the verdict already covers.  Counted per run and named,
# so a residual one is attributable to the test that produced it.
check_stderr() { # stage
    [ -s "$ERRF" ] || return 0
    # `grep -c` prints 0 AND exits non-zero when nothing matches, so
    # `|| echo 0` fired as well and n became two lines -- "0\n0" -- which
    # is not an integer, so the test below errored, did not return, and
    # fell through to print a failure.  The fallback triggered
    # precisely when it was not needed, and twelve passing tests were
    # reported as failing with `0\n0 callback error(s)`.
    #
    # It survived because this path had only ever been exercised WITH
    # a report present.  A check needs a case where it must stay silent
    # as much as one where it must speak, and the silent case is the one
    # nobody thinks to write.
    n=$(grep -c "callback error:\|callback raise:" "$ERRF" 2>/dev/null) || n=0
    [ "$n" -eq 0 ] && return 0
    echo "FAIL $t ($1: $n callback error(s) reported to the console)"
    grep "callback error:\|callback raise:" "$ERRF" | sort -u | head -3 \
        | sed 's/^/       /'
    fail=1
}
run_js() { # jsfile testfile
    input="${2%.ss}.input"
    if [ -f "$input" ]; then
        $CAP ${NODE-node} rt/runjs.mjs "$1" "$input" 2>"$ERRF"
    else
        $CAP ${NODE-node} rt/runjs.mjs "$1" 2>"$ERRF"
    fi
}
# GOETEIA_TESTS narrows the loop to named files, so a change to the
# verdict machinery can be exercised on one test instead of all of
# them.  Unset -- which is how the gate runs it -- it is every test.
# A name in GOETEIA_TESTS that is not a file used to reach the
# compiler, which failed to open it, and the round printed
# `(stage0 compile error)` -- so a test that DOES NOT EXIST read exactly
# like a test that failed.  Measured: a session put an invented filename
# in this variable and spent time reading the resulting red as a defect.
# The two are different facts and now say different things.
# The glob below is expanded ONCE, here, and that is correct -- a run
# should measure one consistent snapshot of the tree rather than a
# moving one.  What was NOT correct was reporting as though the run
# covered the tree: on 2026-09-12 two cells were committed while a run
# was in flight and neither appeared in its log at all, not late and not
# skipped, just absent, so a newly committed red witness was invisible
# rather than merely delayed.
#
# Three ways the ground can move under a run, and they are not equally
# bad.  A cell ARRIVING or LEAVING changes the list.  A cell being
# MODIFIED leaves the list identical and changes what was measured.
# This script BEING REWRITTEN is the one that corrupts rather than
# mis-measures: the shell re-reads a script by byte offset as it runs,
# so an edit under it can send control somewhere that was never a line.
# All three happened here on 2026-09-12, the third caused by a commit
# that was itself fixing the first.
#
# So the digest covers this file AND the contents of every cell, not
# just the list of names.
# A RUN STATES WHICH VERSION IT MEASURED, as a fact and not a verdict.
#
# The digest below answers "did this change under me".  It cannot answer
# "was this already old when I began", and that is a different failure:
# a checkout pinned to an older commit never moves, so the digest is
# silent all the way through while every line of the log describes a
# tree nobody meant to measure.  It happened twice today -- a worktree
# pinned behind master measured a new reader against a stale oracle, and
# eight reds were reported of which three were about the change.
#
# Pinning to an old commit is legitimate and often the point; believing
# you are current when you are not is the defect.  So this states the
# position rather than refusing to run, which is the same discipline as
# printing the digest when nothing moved: it turns "I thought I was
# measuring current" into a line someone can check afterwards.

# The digest covers THE SUBJECT as well as the instrument, and that
# distinction cost a run to learn.  The first version hashed this script
# and test/*.ss -- the harness and the cells -- and said nothing when an
# implementation file changed under a run in flight.  That is the worse
# half: when a cell moves you get a wrong answer about a stable thing,
# but when the SUBJECT moves the log is not a measurement of anything --
# the early cells and the late cells read different programs and no
# single verdict describes the run.
#
# Verified in both directions in isolation before being trusted: a
# change under src/, lib/, rt/, the snapshot, or a cell each moves it,
# and an untouched tree leaves it alone across repeated calls made
# DURING a run, so the suite's own temporary files do not disturb it.
# THREE PLACES BELOW, and none of them is redundant.  The first version
# named four source extensions under four directories, and that one
# shape lost three different kinds of file the cells depend on.  Each
# line here closes one of them, and deleting any one reopens it.
#
# The cat line takes what is NAMED and has no extension to match on.
# bin/goeteiac is a five-line driver that every stage0 compile in this
# file executes, and no -name pattern here would catch it; adding bin
# to the find below catches bin/goeteia.mjs and still misses goeteiac,
# which is the opposite of the intent.
#
# The find line takes whole DIRECTORIES.  Three cells import
# tools/cdp.mjs and two execute tools/shader-emit.ss, and tools was
# outside the digest entirely, as was bin.
#
# The extension list takes what the filter's own question got wrong.
# It asked "is this source", and the question is "does a cell read it".
# A fixture is by definition not source, so the fixtures fell out while
# sitting inside directories this digest already covered:
# test/number-face.tsv is 138KB of golden data read row by row,
# test/lib/c02-products.sc is an instrument the cells run under chez,
# test/glbcheck.py is a checker a cell executes, and test/read.input is
# stdin for test/read.ss reached through a name this harness computes
# rather than writes, so neither a search for the name nor a scan for
# directory-walking consumers would have turned it up.
#
# The list is derived rather than remembered: it is every extension
# actually excluded under these directories, and .py and .input are the
# two nobody would have listed from memory.  Widening this to every
# file instead would trade a gate for a noise source -- it would hash
# editor leftovers and anything anyone drops under test/ -- so the
# omissions are meant to be found by a check that shouts, not by a
# pattern that guesses.
#
# docs came in the same way and shows why the directory and the
# extension list have to move together.  Cells read the documentation
# and assert against it -- api-index.mjs reads docs/api.md and requires
# every exported name to be listed there, docs.mjs and llm-substrate.mjs
# read several more -- so docs is part of the subject.  But adding docs
# to the find alone would have hashed the six files nobody reads
# (docs/llm/examples/t1..t5.ss and a manifest) and missed all sixteen
# .md, which is everything the cells actually open.
#
# That is the third dress on one mistake, and the three belong side by
# side because each was found only after the previous one had been
# fixed.  Naming bin as a directory catches bin/goeteia.mjs and misses
# bin/goeteiac, which has no extension -- so goeteiac went on the cat
# line.  Naming test as a directory was never the problem; its
# extension filter dropped the fixtures.  Naming docs as a directory
# catches the files no cell opens and drops the ones every cell does.
# In each case the half that was added looked sufficient on its own.
#
# No .md exists under test, src, lib, rt, bin or tools, so the
# extension costs nothing outside docs.
#
# A FOURTH DRESS, and the reason the list is now checked rather than
# trusted.  examples/ was outside the digest while two cells compiled all
# forty-six examples/*.ss and ran examples/mk-counter-embedded.sh; the
# root scripts build-self.sh and rebuild.sh were outside it while a cell
# read their trap lines; build.sh was outside it while rt/dev.mjs, run by
# a cell, executes it; and package.json was outside it while
# bin/goeteia.mjs, run by a cell, reads its version.  The last two are
# second-order -- a cell runs code that opens the file -- and no search
# of test/ for the name finds them.
#
# So the list is not the end of it.  test/digest-reach-is-decided.mjs
# takes every tracked file this list leaves out and requires each to be
# named in test/digest-exemptions.tsv with a reason that can be checked
# again.  It does not judge what is a dependency -- both textual tests
# for that have counterexamples here -- it requires a DECISION, so the
# next file that falls outside is a red and not a discovery.
digest_now() {
    digest_files | tr '\n' '\0' | xargs -0 cat 2>/dev/null \
        | { md5 -q 2>/dev/null || md5sum 2>/dev/null | cut -d' ' -f1; }
}
# The self-hosted half of every .ss cell runs only "if goeteia.wasm is
# present", and until now its absence said nothing at all.  That is the
# silent skip this harness already refuses elsewhere: the missing
# timeout(1) gets a WARNING two screens up for exactly this reason.
#
# It is not a hypothetical.  The snapshot was deleted from a scratch
# worktree by an `rm -f *.wasm` meant to clear stale build products --
# goeteia.wasm is tracked, and .gitignore's *.wasm line makes it look
# like it is not -- and the round that followed compiled all 1154 cells
# with stage0 only.  What gave it away was twenty .mjs cells failing at
# once on ENOENT; the .ss half, which is most of the suite, reported
# nothing missing and finished with the same "ok" lines as a full run.
#
# So the absence is announced, and the count is announced with it: a
# reader comparing two runs can see that one of them measured half as
# much.
if [ -f goeteia.wasm ]; then
    echo "stage1: goeteia.wasm present ($(wc -c < goeteia.wasm | tr -d ' ') bytes) -- self-hosted compile runs for every .ss cell"
else
    echo "WARNING: no goeteia.wasm here -- the self-hosted (stage1) compile and"
    echo "         the cross-host byte comparison DID NOT RUN for any .ss cell."
    echo "         That is roughly half of what this suite normally checks, and"
    echo "         the cells still print ok.  Run ./rebuild.sh to restore it."
fi
ss_at_start=$(ls test/*.ss 2>/dev/null | tr '\n' ' ')
digest_at_start=$(digest_now)

# WHICH TREE, and not only which commit.  This block used to sit above,
# before the digest existed, and printed the commit alone.  git rev-list
# reads COMMITTED HISTORY -- it has no access to a working tree at all --
# so "measuring <head> (level with master)" answered how far this commit
# is from master, a fact about history, while claiming to state which
# version was measured, a fact about what got compiled.  Two different
# objects, and the instrument was pointed at the one the claim was not
# about.
#
# It was not carelessness: the intent above is checkability, and the line
# IS checkable -- a reader can confirm the commit is level with master,
# find it true, and be no closer to knowing what was compiled.  Both
# sessions hit it the same day, and the worse case was a run that existed
# to measure one modified file whose header named the commit that does
# not contain it.
#
# The digest is the part that identifies the tree, and it was already
# computed here and printed only at the end.  It goes in the header too,
# so the first line and the last line name the same thing.
#
# The counts print EVEN WHEN ZERO.  A printed zero is evidence the
# question was asked; an absent line cannot be told from a run that never
# looked, which is the failure this whole block is about.
if git rev-parse --git-dir >/dev/null 2>&1; then
    head_id=$(git rev-parse --short HEAD 2>/dev/null)
    behind=$(git rev-list --count "HEAD..master" 2>/dev/null || echo '?')
    modified=$(git status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' ')
    untracked=$(git status --porcelain --untracked-files=all 2>/dev/null | grep -c '^??' || true)
    if [ "$behind" = "0" ]; then
        echo "measuring $head_id (level with master) + $modified modified, $untracked untracked -- tree digest $digest_at_start"
    else
        echo "measuring $head_id -- BEHIND master by $behind commit(s); this run does not describe master"
        echo "  + $modified modified, $untracked untracked -- tree digest $digest_at_start"
    fi
    if [ "$modified" != "0" ]; then
        echo "  the commit named above does NOT contain those $modified file(s); the digest does"
        git status --porcelain --untracked-files=no 2>/dev/null | sed 's/^/    /'
    fi
    # HOW FAR BEHIND THE SNAPSHOT IS, because nothing else can say.
    #
    # goeteia.wasm is the self-hosted compiler, and the stage1 and js
    # columns below are compiled BY it.  When src/ moves and the snapshot
    # is not rebuilt, those columns describe an older compiler than the
    # one in the tree -- and the drift is invisible in everything the
    # artifact produces, because the snapshot reads src/prelude.ss at
    # compile time and so still emits current output.  Measured: 927
    # bytes behind, with every cell green.
    #
    # It is a NOTE and not a failure on purpose.  Source moves between
    # rebuilds as a matter of course, so a red here would be lit most of
    # the time, and an alarm that is usually on is one nobody reads.  A
    # count that is usually small and occasionally large is readable; a
    # rebuild is ./rebuild.sh.
    #
    # This gap has opened twice.  11b31d0 closed it after the script had
    # not run since 09-11, and it reopened as soon as src changed again.
    snap_commit=$(git log -1 --format=%H -- goeteia.wasm 2>/dev/null)
    if [ -n "$snap_commit" ]; then
        src_since=$(git rev-list --count "$snap_commit..HEAD" -- src/ 2>/dev/null || echo '?')
        if [ "$src_since" != "0" ] && [ -n "$src_since" ]; then
            echo "  NOTE: src/ has moved in $src_since commit(s) since goeteia.wasm was built;"
            echo "        the stage1 and js columns describe that older compiler (./rebuild.sh)"
        fi
    fi
else
    echo "measuring an unversioned tree -- digest $digest_at_start"
fi

for t in ${GOETEIA_TESTS-test/*.ss}; do
    if [ ! -f "$t" ]; then
        echo "FAIL $t (no such file -- named in GOETEIA_TESTS but not on disk)"
        fail=1; continue
    fi
    want=$(head -1 "$t" | sed 's/^;; expect: //')
    $CAP ./bin/goeteiac "$t" "$T/test.wasm"; ec=$?
    if timed_out $ec; then
        echo "TIMEOUT $t (stage0 compile) after ${TLIMIT}s"; fail=1; continue
    elif [ $ec -ne 0 ]; then
        echo "FAIL $t (stage0 compile error)"; fail=1; continue
    fi
    raw=$(run_one "$T/test.wasm" "$t"); ec=$?; lift_notes "$raw"
    if timed_out $ec; then
        echo "TIMEOUT $t (stage0 run) after ${TLIMIT}s"; fail=1; continue
    fi
    verdict stage0 "$want" "$got" "$ec"
    check_stderr stage0
    if [ -f goeteia.wasm ]; then
        $CAP ${NODE-node} rt/compile.mjs goeteia.wasm "$t" "$T/test1.wasm" 2>/dev/null; ec=$?
        if timed_out $ec; then
            echo "TIMEOUT $t (stage1 compile) after ${TLIMIT}s"; fail=1; continue
        elif [ $ec -ne 0 ]; then
            echo "FAIL $t (stage1 compile error)"; fail=1; continue
        fi
        raw=$(run_one "$T/test1.wasm" "$t"); ec=$?; lift_notes "$raw"
        if timed_out $ec; then
            echo "TIMEOUT $t (stage1 run) after ${TLIMIT}s"; fail=1; continue
        fi
        verdict stage1 "$want" "$got" "$ec"
        check_stderr stage1
        # both hosts must emit identical bytes from identical source
        if ! cmp -s "$T/test.wasm" "$T/test1.wasm"; then
            echo "FAIL $t (cross-host: stage0/stage1 bytes differ)"; fail=1
        fi
    fi
    # the JS target answers to the same oracle
    if ! $CAP ./bin/goeteiac --js "$t" "$T/test.js"; then
        echo "FAIL $t (js compile error)"; fail=1; continue
    fi
    raw=$(run_js "$T/test.js" "$t"); ec=$?; lift_notes "$raw"
    if timed_out $ec; then
        echo "TIMEOUT $t (js run) after ${TLIMIT}s"; fail=1; continue
    fi
    verdict js "$want" "$got" "$ec"
    check_stderr js
    if [ -f goeteia.wasm ]; then
        $CAP ${NODE-node} rt/compile.mjs --js goeteia.wasm "$t" "$T/test1.js" 2>/dev/null; ec=$?
        if timed_out $ec; then
            echo "TIMEOUT $t (stage1 js compile) after ${TLIMIT}s"; fail=1; continue
        elif [ $ec -ne 0 ]; then
            echo "FAIL $t (stage1 js compile error)"; fail=1; continue
        fi
        if ! cmp -s "$T/test.js" "$T/test1.js"; then
            echo "FAIL $t (cross-host: stage0/stage1 JS text differs)"; fail=1
        fi
    fi
done
run_mjs test/js-backend-division.mjs
run_mjs test/js-backend-bounds.mjs
run_mjs test/run-errors.mjs
run_mjs test/gltf-p1.mjs
run_mjs test/glb-p1.mjs
run_mjs test/js-backend-arity.mjs
run_mjs test/js-backend-exports.mjs
run_mjs test/js-backend-memory-bounds.mjs
run_mjs test/js-backend-fl-conversion.mjs
run_mjs test/js-backend-flonum-types.mjs
run_mjs test/js-backend-pair-types.mjs
run_mjs test/js-backend-i31-types.mjs
run_mjs test/js-backend-collection-types.mjs
run_mjs test/js-backend-tco.mjs
run_mjs test/js-backend-jspi.mjs
if $CAP ${NODE-node} test/jsbridge-instance.mjs >/dev/null 2>&1; then
    echo "ok   test/jsbridge-instance.mjs"
else
    echo "FAIL test/jsbridge-instance.mjs"; fail=1
fi
if $CAP ${NODE-node} test/fx-loop-generation.mjs >/dev/null 2>&1; then
    echo "ok   test/fx-loop-generation.mjs"
else
    echo "FAIL test/fx-loop-generation.mjs"; fail=1
fi
if $CAP ${NODE-node} test/fx-loop-coexistence.mjs >/dev/null 2>&1; then
    echo "ok   test/fx-loop-coexistence.mjs"
else
    echo "FAIL test/fx-loop-coexistence.mjs"; fail=1
fi
if $CAP ${NODE-node} test/web-compile-diagnostics.mjs >/dev/null 2>&1; then
    echo "ok   test/web-compile-diagnostics.mjs"
else
    echo "FAIL test/web-compile-diagnostics.mjs"; fail=1
fi
if $CAP ${NODE-node} test/reader-diagnostics.mjs >/dev/null 2>&1; then
    echo "ok   test/reader-diagnostics.mjs"
else
    echo "FAIL test/reader-diagnostics.mjs"; fail=1
fi
if $CAP ${NODE-node} test/web-external-fallback-fresh.mjs >/dev/null 2>&1; then
    echo "ok   test/web-external-fallback-fresh.mjs"
else
    echo "FAIL test/web-external-fallback-fresh.mjs"; fail=1
fi
if $CAP ${NODE-node} test/glyphs-listener-cleanup.mjs >/dev/null 2>&1; then
    echo "ok   test/glyphs-listener-cleanup.mjs"
else
    echo "FAIL test/glyphs-listener-cleanup.mjs"; fail=1
fi
if $CAP ${NODE-node} test/glyphs-loop-generation.mjs >/dev/null 2>&1; then
    echo "ok   test/glyphs-loop-generation.mjs"
else
    echo "FAIL test/glyphs-loop-generation.mjs"; fail=1
fi
if $CAP ${NODE-node} test/glyphs-scope-dispose.mjs >/dev/null 2>&1; then
    echo "ok   test/glyphs-scope-dispose.mjs"
else
    echo "FAIL test/glyphs-scope-dispose.mjs"; fail=1
fi
run_mjs test/dev-nocache.mjs
run_mjs test/web-fs-nofs.mjs
run_mjs test/args.mjs
run_mjs test/exit-and-command-line.mjs
run_mjs test/determinism.mjs
run_mjs test/raster-diff.mjs
run_mjs test/verify.mjs
run_mjs test/pack.mjs
run_mjs test/llm-substrate.mjs
if $CAP ${NODE-node} --test test/sexpr-mjs.mjs >/dev/null 2>&1; then
    echo "ok   test/sexpr-mjs.mjs"
else
    echo "FAIL test/sexpr-mjs.mjs"; fail=1
fi
# Its output is kept in a file rather than discarded: a cell that stands
# down (the website manual checks, when the website checkout is not
# beside this tree) announces itself with NOT EXERCISED HERE, and that
# line has to reach the log or the skip is silent -- and a red run's
# output is the part worth reading.
DOCS_OUT="$T/docs-mjs.out"
# Two questions about the emitted GLSL that need no browser: is every
# function actually reached by a main (an unreached one is dead code a
# driver may discard before reading its body, so registering it does not
# mean a compiler read it), and is it named like its neighbours.  It runs
# through run_mjs and not beside the browser checks below precisely
# because it must not stand down with them.
run_mjs test/shader-functions-are-reached.mjs
# Which generic bitwise calls the bundled decoders' hot functions still
# emit: only the ones M56 leaves for later.
run_mjs test/decoder-hot-loops-are-typed.mjs
# Whether the tree digest's reach was DECIDED for every tracked file:
# each one is hashed or exempted with a check that is re-run here.
run_mjs test/digest-reach-is-decided.mjs
# The harness measuring itself, which is unusual enough to say why: it
# does NOT run the suite, it lifts run-tests.sh's own trap lines into a
# small script and signals that.  An interrupted run used to delete its
# artifact directory and keep going, manufacturing failures that named
# real test files.
run_mjs test/suite-stops-when-signalled.mjs
# The only check here that leaves the machine.  It stands down loudly
# when no browser is present rather than failing, because a suite that
# cannot run without Chrome is a suite people stop running; but on a
# machine that has one, this is the only thing between an invalid
# shader and a release -- the GL that test/pages/* runs against accepts
# every shader it is shown.
if $CAP ${NODE-node} --test test/shader-compile.mjs > "$DOCS_OUT" 2>&1; then
    grep -E 'NOT EXERCISED HERE|^EXERCISED HERE' "$DOCS_OUT"
    echo "ok   test/shader-compile.mjs"
else
    cat "$DOCS_OUT"
    echo "FAIL test/shader-compile.mjs"; fail=1
fi
# withBrowser's extra launch flags, and the refusals that need no
# browser at all -- those rows run even where Chrome is absent.
run_mjs test/cdp-launch-flags.mjs
# Reachable is not executed: each emitted function's last return is
# perturbed and the frame must change, under two GL implementations.
run_mjs test/shader-functions-are-executed.mjs
# No shader converts colour with the gamma 2.2 approximation, and the
# sRGB transfer functions give the sRGB values on two GL implementations.
run_mjs test/no-gamma-approximation.mjs
run_mjs test/srgb-transfer-on-gpu.mjs
# The tone-mapping curves give their published values on two GL
# implementations, and limits.md names the glTF maps a model drawn with
# the library's shaders never shows.
run_mjs test/tonemap-curves-on-gpu.mjs
# (gfx gtao), (gfx shafts) and (gfx waves) against closed-form answers
run_mjs test/ambient-air-waves-on-gpu.mjs
# (gfx temporal) against the scene its input frames were sampled from
run_mjs test/temporal-upsampling-on-gpu.mjs
run_mjs test/gltf-unapplied-maps-are-documented.mjs
# The multisampled multi render target resolves to what a raw-WebGL2
# resolve gives in the same context, on two GL implementations.
run_mjs test/mrt-msaa-on-gpu.mjs
# An if with more than three parts or fewer than two is refused at
# compile time, on both compilers and both targets.
run_mjs test/if-arity-is-checked.mjs
# A comparison with fewer than two arguments, or a not with other than
# one, is refused at compile time and named, on every compiler.
run_mjs test/comparison-and-not-counts-are-checked.mjs
# An import set may nest -- only, except, rename and prefix over another
# set -- on both compilers and both targets.
run_mjs test/import-sets-nest.mjs
# The lets the expander generates for let* and letrec bodies are not
# captured by a program's own let macro where they were not before.
run_mjs test/generated-let-is-not-captured.mjs
# A quoted literal is built once, outside every function: a large one
# leaves main and the code section small, dead ones are not built, and
# one reachable only through an export is, on both targets.
run_mjs test/large-literal-stays-out-of-main.mjs
# The self-hosted compiler reads and compiles long quoted lists in
# constant stack, to wasm and to JS, and the values come out in order.
run_mjs test/long-lists-are-read.mjs
# A call of 20,000 arguments and a body of 20,000 expressions compile
# under node's default stack on the self-hosted compiler, and run.
run_mjs test/long-code-is-compiled.mjs
# Twenty thousand top-level forms -- a begin, defines, expressions --
# compile in seconds, on both compilers, not in time quadratic in them.
run_mjs test/top-level-forms-compile-in-linear-time.mjs
# Tens of thousands of definitions -- values, procedures, chains of
# either -- compile in seconds, not in time quadratic in them.
run_mjs test/many-definitions-compile-in-linear-time.mjs
# An only, except or rename naming what its import set does not
# provide is refused, in a program's import and a library's.
run_mjs test/import-sets-name-only-what-is-there.mjs
# A malformed asset ends a decode in a condition that names the decoder,
# never in a trap or a timeout (ledger R98): a fixed sample of mutations,
# and the sample the census of tools/mutate.mjs found trapping, decoded
# through the harness's --sample mode.
run_mjs test/decoders-never-trap.mjs
run_mjs test/decoders-never-trap-sample.mjs
# The same for the glTF loader (batch M55b): a sample of the mutations
# that trapped, each refused in its name, and the two targets agreeing.
run_mjs test/gltf-never-traps-sample.mjs
# The first check that judges a shader by what it PUTS ON THE SCREEN
# rather than by whether it compiles.  Stands down loudly without a
# browser, like the one above.
if $CAP ${NODE-node} --test test/gfx-tint-alpha.mjs > "$DOCS_OUT" 2>&1; then
    grep -E 'NOT EXERCISED HERE' "$DOCS_OUT" || true
    echo "ok   test/gfx-tint-alpha.mjs"
else
    cat "$DOCS_OUT"
    echo "FAIL test/gfx-tint-alpha.mjs"; fail=1
fi
if $CAP ${NODE-node} --test test/manual-long-form.mjs > "$DOCS_OUT" 2>&1; then
    grep -E 'NOT EXERCISED HERE|^EXERCISED HERE' "$DOCS_OUT"
    echo "ok   test/manual-long-form.mjs"
else
    cat "$DOCS_OUT"
    echo "FAIL test/manual-long-form.mjs"; fail=1
fi
if $CAP ${NODE-node} --test test/shader-accessors.mjs > "$DOCS_OUT" 2>&1; then
    echo "ok   test/shader-accessors.mjs"
else
    cat "$DOCS_OUT"
    echo "FAIL test/shader-accessors.mjs"; fail=1
fi
if $CAP ${NODE-node} --test test/docs.mjs > "$DOCS_OUT" 2>&1; then
    grep -E 'NOT EXERCISED HERE|^EXERCISED HERE' "$DOCS_OUT"
    echo "ok   test/docs.mjs"
else
    cat "$DOCS_OUT"
    echo "FAIL test/docs.mjs"; fail=1
fi
# Output is kept and shown only on failure: when the index drifts, the
# useful part IS the list of names, and a pipe here would report the
# exit status of the pager instead of the test.
API_OUT="$T/api-index.out"
if $CAP ${NODE-node} test/api-index.mjs > "$API_OUT" 2>&1; then
    echo "ok   test/api-index.mjs"
else
    head -40 "$API_OUT"
    echo "FAIL test/api-index.mjs"; fail=1
fi
# The cache decides whether a compile is skipped, so a defect in its key
# hands back yesterday's artifact and calls it today's -- the one failure
# this suite cannot see from outside, because a stale artifact and a
# fresh one both just sit there being green.  Its own checks were not in
# this round until now: 185 lines deciding what counts as the same
# compile, and nothing checking them.
run_mjs test/compile-cache.mjs quiet
# The two 2026-09-06 defects whose counterexample is a compile-time
# fact rather than a wrong value.  Both are green now and kept as
# regression guards; this line said "RED until they are fixed" long
# after they were, which is the same decay the cells' own markers had.
run_mjs test/gfx-gpu-attrs.mjs
run_mjs test/defect-c01-c04-compile-time.mjs quiet
if $CAP ${NODE-node} test/duplicate-top-level.mjs >/dev/null 2>&1; then
    echo "ok   test/duplicate-top-level.mjs"
else
    echo "FAIL test/duplicate-top-level.mjs"; fail=1
fi
if $CAP ${NODE-node} test/trig-single-supply.mjs >/dev/null 2>&1; then
    echo "ok   test/trig-single-supply.mjs"
else
    echo "FAIL test/trig-single-supply.mjs"; fail=1
fi

# Three cells added on 2026-09-09.  They sat in test/ for hours
# without running, which is what the check below is for.
for m in test/macro-toplevel-hygiene.mjs \
         test/defect-r02-driver-block-comment.mjs \
         test/cdp-teardown.mjs \
         test/defect-library-export-unchecked.mjs \
         test/defect-r03-r04-repl.mjs \
         test/defect-r09-worker-listener-revocation.mjs \
         test/defect-d01-doc-uv-offset.mjs \
         test/ascii-only.mjs \
         test/every-mjs-cell-is-listed-in-run-tests.mjs \
         test/defect-exact-of-nan-never-returns.mjs \
         test/defect-nonfinite-numbers-do-not-survive-text.mjs \
         test/examples-all-compile.mjs \
         test/gpu-examples-set-a-command-region.mjs \
         test/large-arity-host.mjs \
         test/keyword-shadowing-refusals.mjs \
         test/compile-cli-ends-with-the-compilers-message.mjs \
         test/records-refusals.mjs \
         test/records-chain-limit.mjs \
         test/conditions-with-no-handler.mjs \
         test/uncaught-report-on-its-own-line.mjs \
         test/web-libraries-without-eval.mjs \
         test/loader-url-fallback-without-eval.mjs \
         test/glyphs-gradient-numbers.mjs \
         test/counter-embedded-is-current.mjs \
         test/defect-v01-shader-check-can-vanish-unnoticed.mjs \
         test/c02-product-fn-specs.mjs \
         test/c02-product-trampoline.mjs \
         test/c02-product-float-emission.mjs \
         test/c02-product-int-emission.mjs \
         test/spec-product-unshadowed-forwarding.mjs \
         test/expected-fail-markers-are-honest.mjs \
         test/sexpr-escapes.mjs \
         test/defect-inline-library-export-crashes-the-compiler.mjs \
         test/library-reexports-imported-bindings.mjs \
         test/spec-product-unshadowed-operator-position.mjs \
         test/defect-spec-candidate-by-name.mjs \
         test/defect-dce-binder-counts-as-reference.mjs \
         test/defect-spec-prelude-binder-collides-with-user-name.mjs \
         test/spec-scan-binding-forms.mjs \
         test/dce-binding-forms.mjs \
         test/prelude-survives-primitive-redefinition.mjs \
         test/intrinsic-head-costs-nothing.mjs \
         test/js-lowered-head-costs-nothing.mjs \
         test/import-refusals.mjs \
         test/import-unbound-reference.mjs \
         test/import-legal-programs.mjs \
         test/embed-body-clause-inheritance.mjs \
         test/defect-import-rule-holes.mjs \
         test/defect-prelude-procedure-excluded.mjs \
         test/source-has-no-duplicate-toplevel-define.mjs \
         test/source-obstacles-keys-identities-with-string-hash.mjs \
         test/reader-exact-exponent-cost.mjs \
         test/defect-renamed-syntax-and-literals.mjs \
         test/defect-b01-build-ignores-library-deps.mjs; do
    if $CAP ${NODE-node} --test "$m" >/dev/null 2>&1; then
        echo "ok   $m"
    else
        echo "FAIL $m"; fail=1
    fi
done

# The .ss set is checked for having MOVED under the run.  A cell that
# lands after the glob expanded does not run and prints nothing, so
# without this the log of a run that missed it is indistinguishable from
# the log of a run where it passed.
# Reported in BOTH directions on purpose.  A check that only speaks when
# it is unhappy leaves the ordinary log with no positive evidence, and
# then "the reading is probably fine" never becomes a statement anyone
# can point at afterwards.
if [ -z "${GOETEIA_TESTS+x}" ]; then
    ss_at_end=$(ls test/*.ss 2>/dev/null | tr '\n' ' ')
    digest_at_end=$(digest_now)
    if [ "$ss_at_start" != "$ss_at_end" ]; then
        echo "FAIL the set of cells changed while the run was in flight -- this run did NOT cover the current tree, re-run it"
        echo "  at start: $ss_at_start"
        echo "  at end:   $ss_at_end"
        fail=1
    elif [ "$digest_at_start" != "$digest_at_end" ]; then
        echo "FAIL the tree under test was MODIFIED while the run was in flight -- same file names, different content, so the reading is void; re-run it"
        echo "  the digest covers run-tests.sh, goeteia.wasm, and every .ss/.mjs/.sh/.json under test src lib rt -- so this names none of them; look at what you edited, not only at test/"
        echo "  digest at start: $digest_at_start"
        echo "  digest at end:   $digest_at_end"
        fail=1
    else
        echo "tree under test unchanged across the run -- harness, cells, src, lib, rt and the snapshot (digest $digest_at_start)"
    fi
else
    # SAID OUT LOUD BECAUSE SILENCE HERE WOULD READ AS PROTECTION.
    # A narrowed run is the one made WHILE the tree is being edited, which
    # is exactly when a mid-run edit is likely -- so the absence of the
    # check matters most in the case where it is absent.  It is skipped
    # rather than run because the set of cells legitimately differs from
    # the glob here, and because a narrowed run is a probe rather than a
    # reading.  A probe that is treated as a reading is the failure this
    # line exists to prevent.
    echo "note: GOETEIA_TESTS narrowed this run, so the mid-run modification check did NOT run -- this is a probe, not a reading of the tree"
fi

# EVERY test/*.mjs MUST BE NAMED IN THIS FILE.
#
# The .ss cells are a glob, and the check just above is what makes a
# late arrival visible -- the glob alone does NOT pick one up.  The
# .mjs cells are named one at a time, and a list by name cannot shout
# for what is missing from it: on 2026-09-09 three .mjs cells were
# written, committed, reported as delivered, and never run.  One of
# them was the hygiene guard -- the cell whose whole job is to fail if
# a fix reaches too far -- so for several hours a fix could have broken
# hygiene and nothing in the gate would have said a word.
#
# This checks that each file is MENTIONED, not that it ran.  That is
# weaker than it sounds only in a way nobody does by accident: naming a
# file here without running it takes deliberate effort, while adding a
# file to test/ and forgetting this list is one keystroke.  -> It covers
# the failure that happened, and it says which one it covers.
for m in test/*.mjs; do
    grep -q "$m" "$0" || {
        echo "FAIL $m (exists in test/ but is not named in run-tests.sh -- it never runs)"
        fail=1
    }
done

exit $fail
