#!/bin/zsh
# usage: run.sh "seeds" N [gens]   -> generates with QEMU, runs BeigeBox against it, prints summary
cd /tmp/diff; tags=()
for s in ${=1}; do [ -n "$REUSE" ] || python3 gen.py $s $2 d$s $3 | cut -c1-80; tags+=(d$s); done
cd /Users/toddbruss/Documents/GitHub/BeigeBox
BB_DIFF_TAGS=${(j:,:)tags} swift test ${=BB_CONF} --filter OracleReplayTests 2>&1 | grep -E "error:|Executed 1 test" | head -3
cd /tmp/diff; for t in $tags; do cat $t.res; done > all.res; grep -c MISMATCH all.res; grep TESTED all.res | tr '\n' ' '; echo
python3 summ.py ${4:-2} ${5:-300} < all.res
