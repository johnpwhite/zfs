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
# MAP refuses a pool that drains when the pool has synced past its stop
# txg (#215). A block born after the stop txg has no ALLOC record, so MAP
# would count it as allocated although parity holds zero there, and a
# rebuild of a peer would use the wrong bytes.
#
# STRATEGY:
# 1. Arm the parity set, write a file and sync. MAP works.
# 2. Set parityset=off: the state is "draining" (no daemon applies).
# 3. Sync past the stop txg, write a new file and sync.
# 4. MAP must now fail.
#

verify_runnable "global"
parity_require

function cleanup
{
	parity_cleanup
}
log_onexit cleanup

log_assert "MAP refuses a draining pool after its stop txg"

parity_create_pool
parity_arm
parity_write /$TESTPOOL/before 4
sync_pool $TESTPOOL
log_must libzfs_input_check --parity-map $TESTPOOL

log_must zpool set parityset=off $TESTPOOL
log_must test "$(parity_state)" == "draining"
for i in 1 2 3 4; do
	log_must zpool sync $TESTPOOL
done
parity_write /$TESTPOOL/after 4
sync_pool $TESTPOOL
log_must test "$(parity_state)" == "draining"
log_mustnot libzfs_input_check --parity-map $TESTPOOL

log_pass "MAP refuses a draining pool after its stop txg"
