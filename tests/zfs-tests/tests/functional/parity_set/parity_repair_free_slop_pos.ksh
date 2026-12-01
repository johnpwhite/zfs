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
# The repair barrier runs before metaslab_sync_done() (#236). Near slop the
# free delay is off, so a range freed in txg T is allocatable from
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
# 4. The pool is clean after a scrub: no late repair write landed on a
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
log_must cp $PARITY_SOURCE /$TESTPOOL/data
log_must dd if=/dev/urandom of=/$TESTPOOL/spare bs=1M count=32
sync_pool $TESTPOOL

# Fill to the slop limit (the write fails with no space).  First, so that
# the repair request below is fresh: a request expires after
# zfs_parity_repair_timeout_ms.
dd if=/dev/urandom of=/$TESTPOOL/fill bs=1M 2>/dev/null
sync_pool $TESTPOOL
log_note "full: $(zpool list -Hp -o size,alloc,free $TESTPOOL)"
log_must rm /$TESTPOOL/spare
log_must zpool sync $TESTPOOL

parity_repair_wait late $TESTPOOL $PARITY_SOURCE $PARITY_READY \
	$PARITY_GO $PARITY_STARTED > $PARITY_OUT 2>&1 &
PARITY_TOOL_PID=$!
log_must parity_wait 15 "test -f $PARITY_READY"
log_must zinject -a -t data -e checksum -f 100 /$TESTPOOL/data
log_mustnot dd if=/$TESTPOOL/data of=/dev/null bs=4096 count=1
log_must zinject -c all

# The tool sends the bytes now; the write is held 10 s.  Free, write, sync.
# The datasets stop writes at slop, so free space never reaches it by
# itself: raise the slop (spa_slop_shift 5 -> 2, read in each txg) while
# the free syncs, so that metaslab_sync_done() turns the free delay off
# (bit 128 logs it), then lower it again so that the sync writes, which
# allocate in open context, can take the freed range while the barrier of
# the old position would still wait.
log_must set_tunable32 PARITY_TEST_INJECT $((512 | 128))
log_must touch $PARITY_GO
log_must parity_wait 15 "test -f $PARITY_STARTED"
sleep 1
sync_loop > $PARITY_DIR/loop.$$ &
PARITY_LOOP_PID=$!
log_must rm /$TESTPOOL/data
log_must set_tunable32 SLOP_SHIFT 2
zpool sync $TESTPOOL &
typeset sync_pid=$!
sleep 0.5
log_must set_tunable32 SLOP_SHIFT $orig_slop
log_must wait $sync_pid
wait $PARITY_TOOL_PID || log_fail "the tool failed: $(<$PARITY_OUT)"
PARITY_TOOL_PID=""
log_must set_tunable32 PARITY_TEST_INJECT 0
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

sync_pool $TESTPOOL
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "a voided repair write ends before freed space is reused"
