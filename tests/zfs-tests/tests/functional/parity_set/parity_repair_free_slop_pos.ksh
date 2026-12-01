#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the text of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

#
# Copyright (c) 2026 John White. All rights reserved.
#

. $STF_SUITE/tests/functional/parity_set/parity_set.kshlib
#
# DESCRIPTION:
# The repair barrier runs before metaslab_sync_done() is dispatched (#236,
# #252: it runs on spa_sync_tq right after the convergence loop). Near slop
# the free delay is off, so a range freed in txg T is allocatable from
# metaslab_sync_done(T) on. A repair write that the free voided must end
# before that point, or an open-context allocation can take the range and
# the late write lands over the new block.
#
# STRATEGY:
# 1. Write one uncompressed 4 KiB data block; read it with a checksum error
#    so a repair request waits for the daemon (as parity_repair_free_race_pos).
# 2. (Before step 1 in the script, so that the request is fresh.) Fill the
#    pool until a write fails with no space, then free a 32 MiB file and
#    sync: the space comes back to the datasets at once, but the metaslabs
#    hold it in the free delay for two txgs.
# 3. Send the bytes; each repair write is held 10 s after its last check
#    (inject bit 512), so the free voids it too late. Remove
#    the file of step 1 and sync. In the held time, write many 4 KiB sync
#    blocks with logbias=throughput: each is allocated in open context
#    (dmu_sync()).
# 4. While the voided write is in flight, its range is never allocatable
#    (inject bit 1024 asks the allocator with a dry-run claim), and the
#    pool is clean after a scrub: no late repair write landed on a
#    block that reused the freed range.
#

verify_runnable "global"
parity_require

typeset PARITY_TOOL_PID=""
typeset PARITY_LOOP_PID=""
typeset PARITY_SOURCE=$PARITY_DIR/source.$$
typeset PARITY_READY=$PARITY_DIR/ready.$$
typeset PARITY_GO=$PARITY_DIR/go.$$
typeset PARITY_STARTED=$PARITY_DIR/started.$$
typeset PARITY_OUT=$PARITY_DIR/out.$$
typeset PARITY_STOP=$PARITY_DIR/stop.$$

function cleanup
{
	set_tunable32 PARITY_TEST_INJECT 0
	set_tunable32 SLOP_SHIFT $orig_slop
	touch $PARITY_STOP
	for p in $PARITY_TOOL_PID $PARITY_LOOP_PID; do
		kill -9 $p 2>/dev/null
		wait $p 2>/dev/null
	done
	zinject -c all >/dev/null 2>&1
	rm -f $PARITY_SOURCE $PARITY_READY $PARITY_GO $PARITY_STARTED \
	    $PARITY_OUT $PARITY_STOP
	parity_cleanup
}
log_onexit cleanup

# 4 KiB sync writes to new files until $PARITY_STOP exists
function sync_loop
{
	typeset -i i=0
	while [[ ! -e $PARITY_STOP ]]; do
		dd if=/dev/urandom of=/$TESTPOOL/sync/f.$i bs=4096 count=1 \
		    oflag=sync 2>/dev/null || sleep 0.1
		((i += 1))
	done
	echo $i
}

typeset orig_slop=$(get_tunable SLOP_SHIFT)

log_assert "a voided repair write ends before freed space is reused"

parity_create_pool
parity_require_tunable PARITY_TEST_AUTO_APPLY
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
parity_require_tunable PARITY_TEST_INJECT
log_must zfs set compression=off recordsize=4k primarycache=none $TESTPOOL
log_must zfs create -o logbias=throughput -o sync=always $TESTPOOL/sync
parity_arm
log_must dd if=/dev/urandom of=$PARITY_SOURCE bs=4096 count=1

# Fill until about 60 MiB stay available (the pool then has about 190 MiB
# free: the datasets keep the slop, at least spa_min_slop 128 MiB, back).
# That is below the slop of spa_slop_shift 1 (about half the pool, raised
# below while the free syncs), and writes still work.  First, so that the
# repair request below is fresh: a request expires after
# zfs_parity_repair_timeout_ms.
typeset -i fill_mb=$(( ($(get_prop available $TESTPOOL) - 62914560) / 1048576 ))
log_must test $fill_mb -gt 0
log_must dd if=/dev/urandom of=/$TESTPOOL/fill bs=1M count=$fill_mb
sync_pool $TESTPOOL
log_note "filled: $(zpool list -Hp -o size,alloc,free $TESTPOOL)"

# A free that is not held: the space of a held free returns only at its
# release, long after the late write. During a drain (parityset=off with
# records not yet applied) a block born after the stop txg is outside the
# record window: its free goes to the allocator in its own txg. Auto-apply
# stays off, so the pool stays DRAINING until the free has synced.
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 0
log_must zpool set parityset=off $TESTPOOL
sync_pool $TESTPOOL
log_must test "$(parity_state)" == "draining"
log_must cp $PARITY_SOURCE /$TESTPOOL/data
sync_pool $TESTPOOL

parity_repair_wait late $TESTPOOL $PARITY_SOURCE $PARITY_READY \
	$PARITY_GO $PARITY_STARTED > $PARITY_OUT 2>&1 &
PARITY_TOOL_PID=$!
log_must parity_wait 15 "test -f $PARITY_READY"
log_must zinject -a -t data -e checksum -f 100 /$TESTPOOL/data
log_mustnot dd if=/$TESTPOOL/data of=/dev/null bs=4096 count=1
log_must zinject -c all

# The tool sends the bytes now; the write is held 10 s.  Free, write, sync.
# The datasets stop writes at slop, so free space never reaches it by
# itself: raise the slop (spa_slop_shift 5 -> 1, read in each txg) while
# the free syncs, so that metaslab_sync_done() turns the free delay off
# (bit 128 logs it), then lower it again so that the sync writes, which
# allocate in open context, can take the freed range while the barrier of
# the old position would still wait.
log_must set_tunable32 PARITY_TEST_INJECT $((1024 | 512 | 128))
log_must touch $PARITY_GO
log_must parity_wait 15 "test -f $PARITY_STARTED"
sleep 1
sync_loop > $PARITY_DIR/loop.$$ &
PARITY_LOOP_PID=$!
# Keep the slop raised until the txg of the free has passed the barrier (rm
# frees the block a little later, through the unlinked set): the probe
# (bit 1024) logs there.  The sync writes may fail with no space meanwhile;
# the probe needs no allocation, only the allocator's answer.
log_must set_tunable32 SLOP_SHIFT 1
log_must rm /$TESTPOOL/data
log_must parity_wait 30 "zpool sync $TESTPOOL; grep -q \
    'parity barrier probe: spa=$TESTPOOL ' /proc/spl/kstat/zfs/dbgmsg"
log_must set_tunable32 SLOP_SHIFT $orig_slop
wait $PARITY_TOOL_PID || log_fail "the tool failed: $(<$PARITY_OUT)"
PARITY_TOOL_PID=""
log_must set_tunable32 PARITY_TEST_INJECT 0
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
sleep 2
log_must touch $PARITY_STOP
wait $PARITY_LOOP_PID
PARITY_LOOP_PID=""
log_note "sync writes in the window: $(<$PARITY_DIR/loop.$$); the tool: \
$(<$PARITY_OUT)"
rm -f $PARITY_DIR/loop.$$
log_must eval "grep -q 'parity repair barrier: $TESTPOOL waits' \
    /proc/spl/kstat/zfs/dbgmsg"
# the txg under test really ran with the free delay off (register Part 10)
log_must eval "grep -q 'metaslab free delay off: spa=$TESTPOOL ' \
    /proc/spl/kstat/zfs/dbgmsg"
# bit 1024: while the voided write was in flight, its range was never
# allocatable (with the barrier after the dispatch of metaslab_sync_done()
# it is); freed=1: the free fell in the probed txg and is still in ms_freed
log_must eval "grep -q 'parity barrier probe: spa=$TESTPOOL .* freed=1 ' \
    /proc/spl/kstat/zfs/dbgmsg"
log_note "$(grep "parity barrier probe: spa=$TESTPOOL " \
    /proc/spl/kstat/zfs/dbgmsg)"
log_mustnot eval "grep -q 'parity barrier probe: spa=$TESTPOOL .*ALLOCATABLE' \
    /proc/spl/kstat/zfs/dbgmsg"

sync_pool $TESTPOOL
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "a voided repair write ends before freed space is reused"
