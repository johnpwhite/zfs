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
# The pool answers the root block checksum of an old txg also after the
# uberblock ring forgot it (an export and import, or more than 128 txgs).
# Each record keeps the uberblock synced before it; the first record after
# the txg gives its root (ZPS-216). Without that answer the parity service
# cannot tell a member restored from an older image from the real one.
#
# STRATEGY:
# 1. Turn the parity set on and write data in several txgs.
# 2. Read the root of the oldest record txg while the ring still has it.
# 3. Export and import the pool: the ring now holds only new txgs, and the
#    records stay (nothing is applied).
# 4. The pool must give the same root for that txg.
#

verify_runnable "global"
parity_require

function cleanup
{
	parity_cleanup
}
log_onexit cleanup

log_assert "an old txg's root is known from the records after an import"

parity_create_pool
parity_arm
parity_write /$TESTPOOL/data1 2
parity_write /$TESTPOOL/data2 2
parity_write /$TESTPOOL/data3 2
typeset -i t=$(parity_status_value first_txg)
log_must test $t -gt 0
typeset before=$(libzfs_input_check --parity-txg-root $TESTPOOL $t)
log_note "root of txg $t before the export: $before"
log_must test -n "$before"
log_must test "$before" != "unknown"

log_must zpool export $TESTPOOL
log_must zpool import -d $PARITY_DIR $TESTPOOL
log_must test "$(parity_status_value first_txg)" -eq $t
typeset after=$(libzfs_input_check --parity-txg-root $TESTPOOL $t)
log_note "root of txg $t after the import: $after"
log_must test "$after" == "$before"

log_pass "an old txg's root is known from the records after an import"
