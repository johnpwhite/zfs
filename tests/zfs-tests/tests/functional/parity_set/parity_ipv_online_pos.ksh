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
. $STF_SUITE/tests/functional/gang_blocks/gang_blocks.kshlib
. $STF_SUITE/include/ipv.shlib

#
# DESCRIPTION:
# I-PV (#237, ruling DR-10): after a DTL gap on a member's leaf, the held
# ranges of the gap are not on that leaf (a healing resilver copies only
# live blocks), but parity still holds their bytes. The leaf must keep its
# DTL for those txgs until the records are released; after the release the
# DTL may go. This is part 1 of the joint I-PV test (EXP-2), with the shared
# helper ipv.shlib of the async mirror (home/zfs-asyncmirror#127).
#
# STRATEGY:
# 1. A member that is a two-way mirror; arm it (records, no release).
# 2. Take one side offline. Write one uncompressed 128 KiB block in a child
#    dataset, note its DVA and birth txg, remove it and sync: the free is
#    held, and the block's bytes are only on the online side.
# 3. Bring the side online and wait for the resilver.
# 4. ipv_compare: every leaf that serves the range has the same bytes; the
#    returning side's DTL still covers the birth txg (it holds other bytes).
# 5. Release the records (test auto-apply) and scrub: now the DTL may go.
#

verify_runnable "global"
parity_require

typeset RANGES=$PARITY_COLS_DIR/ranges.$$

function cleanup
{
	set_tunable64 PARITY_TEST_AUTO_APPLY 0
	rm -f $RANGES
	parity_cols_cleanup
}
log_onexit cleanup

log_assert "a returning mirror side keeps its DTL over held ranges (I-PV)"
parity_require_tunable PARITY_TEST_AUTO_APPLY
parity_cols_prepare

log_must zpool create -f $TESTPOOL mirror "$PARITY_COLS_VDEV0" \
    "$PARITY_COLS_VDEV1"
parity_arm
log_must zfs create -o compression=off -o recordsize=128k $TESTPOOL/fs
sync_pool $TESTPOOL

log_must zpool offline $TESTPOOL "$PARITY_COLS_VDEV1"
log_must dd if=/dev/urandom of=/$TESTPOOL/fs/data bs=131072 count=1
sync_pool $TESTPOOL
typeset blk=$(get_first_block $TESTPOOL/fs data)
typeset dva=$(echo "$blk" | sed 's/.*L0 \([^ ]*\).*/\1/')
typeset birth=$(echo "$blk" | sed -n 's/.* B=\([0-9]*\).*/\1/p')
log_note "block: $dva, birth $birth"
log_must eval "echo $dva | grep -qE '^0:[0-9a-f]+:[0-9a-f]+$'"
log_must test -n "$birth"
dva=${dva#0:}
echo "$((16#${dva%%:*})) $((16#${dva#*:})) $birth" > $RANGES
log_must rm /$TESTPOOL/fs/data
# rm frees the blocks later (the unlinked set): wait until the block is held
log_must parity_wait 60 'sync_pool $TESTPOOL; test "$(get_prop used $TESTPOOL/fs)" -lt 131072'
log_must test "$(parity_held)" -gt 0

typeset -i scans0=$(grep -c 'scan setup func=2' /proc/spl/kstat/zfs/dbgmsg)
log_must zpool online $TESTPOOL "$PARITY_COLS_VDEV1"
log_must zpool wait -t resilver $TESTPOOL
sleep 30
typeset -i scans=$(( $(grep -c 'scan setup func=2' \
    /proc/spl/kstat/zfs/dbgmsg) - scans0 ))
log_note "resilvers started after the online: $scans"
# a kept DTL must not make the pool resilver again and again
log_must test $scans -le 2
log_mustnot is_pool_resilvering $TESTPOOL

ipv_compare $TESTPOOL 0 $RANGES
log_note "stale leaves: $IPV_STALE"
# the offline side really missed the block: the test made a stale leaf
log_must test -n "$IPV_STALE"
log_must ipv_dtl_covers $TESTPOOL "$PARITY_COLS_VDEV1" $birth

# Release the records: the parity code then asks for one more resilver,
# which excises the DTL (no scrub needed).
typeset -i t=$(parity_status_value last_txg)
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
log_must parity_wait 60 'parity_kick; test "$(parity_status_value applied_txg)" -ge $t'
log_must parity_wait 90 'parity_kick; ! ipv_dtl_covers $TESTPOOL "$PARITY_COLS_VDEV1" $birth'
log_must zpool wait -t resilver $TESTPOOL
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors"
# No ipv_compare here: after the release the range is free space, not a held
# range, so its bytes may differ between the leaves.

log_pass "a returning mirror side keeps its DTL over held ranges (I-PV)"
