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
# A repair request that is made after a free is held is voided when the
# hold is released (#218). Without that, a late answer could write the old
# bytes, which pass the old checksum, over a block that reuses the space.
#
# A read that is in flight across the free makes such a request in real
# use. A test cannot hold one read across the free: a scrub waits for its
# reads in each txg, and a file read holds the range lock that the free
# needs. Inject bit 256 makes the same state: the free does not void the
# request, so the request stands in held space as if a late read made it.
#
# STRATEGY:
# 1. Write one uncompressed 4 KiB block and sync.
# 2. Inject a checksum error on it and scrub: a repair request is made
#    (no service answers it; it expires only after 10 minutes).
# 3. Set inject bit 256, truncate the file and sync: the free is held, and
#    the request still stands.
# 4. Apply the records (test auto-apply), so the hold is released.
# 5. repair_pending must be 0: the release voided the request.
#

verify_runnable "global"
parity_require

function cleanup
{
	zinject -c all >/dev/null 2>&1
	zpool scrub -s $TESTPOOL >/dev/null 2>&1
	set_tunable32 PARITY_TEST_INJECT 0
	set_tunable64 PARITY_TEST_AUTO_APPLY 0
	parity_cleanup
}
log_onexit cleanup

function repair_pending
{
	kstat_pool $TESTPOOL parity_set.repair_pending
}

log_assert "the release of a held free voids its repair requests"

parity_create_pool
parity_require_tunable PARITY_TEST_AUTO_APPLY
parity_require_tunable PARITY_TEST_INJECT
log_must zfs set compression=off recordsize=4k $TESTPOOL
parity_arm
log_must dd if=/dev/urandom of=/$TESTPOOL/data bs=4096 count=1
sync_pool $TESTPOOL
# Apply the write of the block, so that its free below is a held free: the
# free of a block whose write is not applied cancels the write record, and
# no release follows.
typeset -i w=$(parity_status_value last_txg)
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
log_must parity_wait 60 'parity_kick; test "$(parity_status_value applied_txg)" -ge $w'
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 0
sync_pool $TESTPOOL
log_must test "$(repair_pending)" -eq 0

log_must zinject -a -t data -e checksum -f 100 /$TESTPOOL/data
log_must zpool scrub -w $TESTPOOL
log_must zinject -c all
log_must parity_wait 30 'test "$(repair_pending)" -gt 0'
typeset before=$(repair_pending)
log_note "repair_pending after the scrub: $before"

# The free is held, and (bit 256) the request stays.
log_must set_tunable32 PARITY_TEST_INJECT 256
# truncate frees the block in the open txg; rm frees it later (unlinked set)
log_must truncate -s 0 /$TESTPOOL/data
log_must zpool sync $TESTPOOL
log_must test "$(parity_held)" -gt 0
log_must test "$(repair_pending)" -eq $before

# Release the held free: apply the records up to the txg of the free.
# (Held space itself never reaches 0 here: each sync frees metadata.)
typeset -i t=$(parity_status_value last_txg)
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
log_must parity_wait 60 'parity_kick; test "$(parity_status_value applied_txg)" -ge $t'
# the release voids the request in a sync after the apply
parity_wait 30 'parity_kick; test "$(repair_pending)" -eq 0'
log_note "repair_pending after the release: $(repair_pending)"
log_must test "$(repair_pending)" -eq 0

log_pass "the release of a held free voids its repair requests"
