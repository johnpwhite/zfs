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
# A read that waits for a parity repair answer waits on the pool's parity
# taskq, not on a read-completion thread, and the wait ends when the
# provider closes (#220).
#
# STRATEGY:
# 1. Write one uncompressed 4 KiB block to an applied parity member.
# 2. Register a provider that never answers, and read the block with a
#    checksum error: the read waits (repair wait 30 s).
# 3. While it waits: a z_parity_wait thread holds the wait, no z_rd_int
#    thread does, and "zpool status -v" answers.
# 4. Kill the provider: the read fails within 10 s, not after 30 s.
#

verify_runnable "global"
parity_require

typeset PARITY_PROVIDER_PID=""
typeset PARITY_READER_PID=""
typeset PARITY_READY=$PARITY_DIR/hold-ready.$$
typeset PARITY_RESULT=$PARITY_DIR/hold-result.$$

function cleanup
{
	for p in $PARITY_PROVIDER_PID $PARITY_READER_PID; do
		kill -9 $p 2>/dev/null
		wait $p 2>/dev/null
	done
	zinject -c all >/dev/null 2>&1
	rm -f $PARITY_READY $PARITY_RESULT
	parity_cleanup
}
log_onexit cleanup

function wait_stacks # thread-name
{
	typeset p
	for p in $(pgrep -x $1); do
		grep -q spa_parity_repair_wait /proc/$p/stack 2>/dev/null &&
		    return 0
	done
	return 1
}

log_assert "a repair wait runs on the parity taskq and ends at close"

parity_create_pool
log_must set_tunable64 PARITY_REPAIR_WAIT_MS 30000
parity_require_tunable PARITY_TEST_AUTO_APPLY
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
log_must zfs set compression=off recordsize=4k primarycache=none $TESTPOOL
parity_arm
log_must dd if=/dev/urandom of=/$TESTPOOL/data bs=4096 count=1
sync_pool $TESTPOOL
parity_write /$TESTPOOL/mark 1

parity_repair_wait hold $TESTPOOL $PARITY_READY $PARITY_RESULT &
PARITY_PROVIDER_PID=$!
log_must parity_wait 15 "test -f $PARITY_READY"
log_must zinject -a -t data -e checksum -f 100 /$TESTPOOL/data
dd if=/$TESTPOOL/data of=/dev/null bs=4096 count=1 2>/dev/null &
PARITY_READER_PID=$!
log_must parity_wait 15 "test -s $PARITY_RESULT"
log_must parity_wait 10 "wait_stacks z_parity_wait"
log_mustnot wait_stacks z_rd_int
log_must kill -0 $PARITY_READER_PID
log_must timeout 10 zpool status -v $TESTPOOL

typeset -i t0=$SECONDS
log_must kill -9 $PARITY_PROVIDER_PID
wait $PARITY_PROVIDER_PID 2>/dev/null
PARITY_PROVIDER_PID=""
log_must parity_wait 10 '! kill -0 $PARITY_READER_PID 2>/dev/null'
log_mustnot wait $PARITY_READER_PID
PARITY_READER_PID=""
log_note "the read ended $((SECONDS - t0)) s after the provider closed"
log_must zinject -c all

log_pass "a repair wait runs on the parity taskq and ends at close"
