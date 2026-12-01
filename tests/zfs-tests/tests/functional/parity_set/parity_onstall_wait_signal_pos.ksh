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
# With parity_onstall=wait, a signal to a writer that waits at the hard
# limit never panics the host (#217). A plain write may return EINTR. The
# first fsync on a dataset creates its intent log (zil_create()), whose
# assign must succeed: it keeps waiting through the signal.
#
# No new transaction can start at the hard limit, so the log records must
# exist before it: the writes come first, then the limit is lowered at once
# through zfs_parity_max_record_bytes (a module tunable needs no txg), then
# the fsyncs run into zil_create() at the limit.
#
# STRATEGY:
# 1. Make 24 datasets, each with an empty file (no intent log yet), and a
#    file for the plain writer. Arm the pool; parity_onstall=wait.
# 2. With a long txg timeout, write 4 KiB to each file without a sync: each
#    dataset now has a log record and no log.
# 3. Lower zfs_parity_max_record_bytes to 1: the pool is at the hard limit.
#    Start an fsync of each file and a plain writer. The fsyncs wait in
#    zil_create(); the plain writer waits in its write.
# 4. Send SIGTERM to all (a background job of a script ignores SIGINT,
#    POSIX). The plain writer ends within 30 s (EINTR). The fsyncs stay:
#    zil_create() does not return EINTR (on the old kernel it did, and
#    zil_create() hit VERIFY0).
# 5. Restore the limit. Every fsync ends, the pool is ONLINE, and the
#    kernel reports no VERIFY failure.
#

verify_runnable "global"
parity_require
parity_require_tunable PARITY_MAX_RECORD_BYTES

typeset -i NDS=24
typeset PARITY_PLAIN_PID=""
typeset SYNC_PIDS=""
typeset orig_max=$(get_tunable PARITY_MAX_RECORD_BYTES)
typeset orig_txg=$(get_tunable TXG_TIMEOUT)

function cleanup
{
	# Restore the limit first: a waiter that ignores signals then ends,
	# and the pool can be destroyed.
	set_tunable64 PARITY_MAX_RECORD_BYTES $orig_max
	set_tunable64 TXG_TIMEOUT $orig_txg
	for p in $PARITY_PLAIN_PID $SYNC_PIDS; do
		kill -9 $p 2>/dev/null
		wait $p 2>/dev/null
	done
	parity_cleanup
}
log_onexit cleanup

function alive # pid...
{
	typeset -i n=0
	for p in "$@"; do
		kill -0 $p 2>/dev/null && ((n += 1))
	done
	echo $n
}

log_assert "a signal at the parity_onstall=wait hard limit does not panic"

parity_create_pool
for (( i = 0; i < NDS; i++ )); do
	log_must zfs create $TESTPOOL/fresh$i
	log_must touch /$TESTPOOL/fresh$i/data
done
log_must touch /$TESTPOOL/plain
parity_arm
log_must zpool set parity_onstall=wait $TESTPOOL

log_must set_tunable64 TXG_TIMEOUT 120
sync_pool $TESTPOOL
for (( i = 0; i < NDS; i++ )); do
	log_must dd if=/dev/urandom of=/$TESTPOOL/fresh$i/data bs=4096 \
	    count=1 conv=notrunc
done
log_must set_tunable64 PARITY_MAX_RECORD_BYTES 1

for (( i = 0; i < NDS; i++ )); do
	dd if=/dev/zero of=/$TESTPOOL/fresh$i/data bs=1 count=0 \
	    conv=notrunc,fsync 2>/dev/null &
	SYNC_PIDS="$SYNC_PIDS $!"
done
file_write -o create -f /$TESTPOOL/plain -b 1048576 -c 8 -d R &
PARITY_PLAIN_PID=$!
sleep 5
log_must kill -0 $PARITY_PLAIN_PID
typeset -i before=$(alive $SYNC_PIDS)
log_note "fsyncs waiting before the signal: $before of $NDS"
log_must test $before -gt 0

# SIGTERM: a background job of a non-interactive shell ignores SIGINT
log_must kill -TERM $PARITY_PLAIN_PID
kill -TERM $SYNC_PIDS 2>/dev/null
log_must parity_wait 30 '! kill -0 $PARITY_PLAIN_PID 2>/dev/null'
wait $PARITY_PLAIN_PID
PARITY_PLAIN_PID=""
sleep 3
typeset -i after=$(alive $SYNC_PIDS)
log_note "fsyncs still waiting after the signal (in zil_create()): $after"
log_must test $after -eq $before

log_must set_tunable64 PARITY_MAX_RECORD_BYTES $orig_max
log_must set_tunable64 TXG_TIMEOUT $orig_txg
log_must parity_wait 120 '[[ $(alive $SYNC_PIDS) -eq 0 ]]'
for p in $SYNC_PIDS; do
	wait $p
done
SYNC_PIDS=""
sync_pool $TESTPOOL
log_must eval "zpool status $TESTPOOL | grep -q 'state: ONLINE'"
log_mustnot eval "dmesg | tail -200 | grep -qE 'VERIFY|PANIC'"

log_pass "a signal at the parity_onstall=wait hard limit does not panic"
