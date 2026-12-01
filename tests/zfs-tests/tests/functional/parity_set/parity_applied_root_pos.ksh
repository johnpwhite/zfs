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
# APPLIED is bound to the pool's history (#238, NF-4). An ack whose root
# checksum differs from the root that the pool has for that txg comes from
# another history (an image restore, a clone, records on an old base). It
# must be refused with ESTALE and release nothing. The ack with the right
# root succeeds.
#
# STRATEGY:
# 1. Turn the parity set on, write data and sync.
# 2. APPLIED of the newest record txg with a wrong root: ESTALE, and the
#    applied txg does not move.
# 3. APPLIED of the same txg with the root from INFO: success.
# 4. The records up to that txg are released (held space falls below 1 MiB).
#

verify_runnable "global"
parity_require

function cleanup
{
	parity_cleanup
}
log_onexit cleanup

log_assert "APPLIED with another root for a known txg is refused"

parity_create_pool
parity_arm
parity_write /$TESTPOOL/data 8
log_must rm /$TESTPOOL/data
sync_pool $TESTPOOL
log_must test "$(parity_held)" -gt 0
log_must libzfs_input_check --parity-apply-root $TESTPOOL
# the released records hold the 8 MiB; newer txgs (not acked) may hold a
# little metadata
log_must parity_wait 60 'sync_pool $TESTPOOL; test "$(parity_held)" -lt 1048576'

log_pass "APPLIED with another root for a known txg is refused"
