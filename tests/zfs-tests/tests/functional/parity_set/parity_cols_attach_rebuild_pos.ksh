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

#
# DESCRIPTION:
# An attach on a parity set member is a sequential rebuild, so the new
# mirror side holds the bytes of a held free (#221). A healing resilver
# copies only live blocks; parity still holds the freed block until the
# records are applied, so a later detach of the old side would leave
# parity and the column different.
#
# STRATEGY:
# 1. Make a one-disk member, write one uncompressed 128 KiB block in a
#    child dataset and note its offset with zdb.
# 2. Remove the file and sync: the free is held (no service applies).
# 3. Attach a second disk and wait.
# 4. The dbgmsg names a sequential rebuild, and the block's bytes on the
#    new side equal those on the old side.
#

verify_runnable "global"
parity_require

typeset RAW0=$PARITY_COLS_DIR/raw0.$$
typeset RAW1=$PARITY_COLS_DIR/raw1.$$

function cleanup
{
	rm -f $RAW0 $RAW1
	parity_cols_cleanup
}
log_onexit cleanup

log_assert "an attach on a member copies held frees (sequential rebuild)"
parity_cols_prepare

log_must zpool create -f "$TESTPOOL" "$PARITY_COLS_VDEV0"
parity_arm
log_must zfs create -o compression=off -o recordsize=128k $TESTPOOL/fs
log_must dd if=/dev/urandom of=/$TESTPOOL/fs/data bs=131072 count=1
sync_pool $TESTPOOL
# vdev:offset:asize of the first L0 block, as the gang_blocks tests read it
typeset dva=$(get_first_block_dva $TESTPOOL/fs data)
log_note "first L0 block: $dva"
log_must eval "echo $dva | grep -qE '^0:[0-9a-f]+:[0-9a-f]+$'"
dva=${dva#0:}
typeset -i off=$((16#${dva%%:*}))
typeset -i asize=$((16#${dva#*:}))
log_note "block at offset $off, asize $asize"
log_must test $asize -eq 131072

log_must rm /$TESTPOOL/fs/data
sync_pool $TESTPOOL
log_must test "$(parity_held)" -gt 0
log_must zpool sync $TESTPOOL

log_must zpool attach -f "$TESTPOOL" "$PARITY_COLS_VDEV0" \
    "$PARITY_COLS_VDEV1"
log_must zpool wait -t resilver "$TESTPOOL"
log_must test "$(parity_held)" -gt 0

log_must dd if=$PARITY_COLS_VDEV0 of=$RAW0 bs=512 \
    skip=$(((off + 4194304) / 512)) count=$((asize / 512))
log_must dd if=$PARITY_COLS_VDEV1 of=$RAW1 bs=512 \
    skip=$(((off + 4194304) / 512)) count=$((asize / 512))
log_must cmp $RAW0 $RAW1
log_mustnot cmp -s -n $asize $RAW1 /dev/zero
# after the bytes, so that an old kernel fails on the bytes
log_must eval "grep -q 'parity: pool .$TESTPOOL.: attach of vdev .* is a \
sequential rebuild' /proc/spl/kstat/zfs/dbgmsg"

log_pass "an attach on a member copies held frees (sequential rebuild)"
