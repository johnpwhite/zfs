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
# A parity provider repairs a large (dynamic) gang header before the read
# returns, and the read gets the WHOLE verified header, not only its first
# 512 bytes (#213).
#
# STRATEGY:
# 1. Make an ashift=12 member pool, and force ganging so that a 1 MiB
#    block gets a dynamic gang header with more than three children.
# 2. Save the raw gang header and the file data.
# 3. Overwrite bytes 512 to the end of every copy of the gang header.
# 4. Read the file with a provider that supplies the saved header.
# 5. Check that the read returns the saved data and that the header on
#    disk was healed.
#

verify_runnable "global"
parity_require

typeset PARITY_PROVIDER_PID=""
typeset PARITY_SOURCE=$PARITY_DIR/gang-header.$$
typeset PARITY_DATA=$PARITY_DIR/gang-data.$$
typeset PARITY_PROVIDER_READY=$PARITY_DIR/provider-ready.$$
typeset PARITY_RESULT=$PARITY_DIR/provider-result.$$
typeset PARITY_READBACK=$PARITY_DIR/readback.$$
typeset PARITY_RAW=$PARITY_DIR/raw-header.$$

function cleanup
{
	if [[ -n $PARITY_PROVIDER_PID ]]; then
		kill -9 $PARITY_PROVIDER_PID 2>/dev/null
		wait $PARITY_PROVIDER_PID 2>/dev/null
	fi
	restore_tunable METASLAB_FORCE_GANGING
	restore_tunable METASLAB_FORCE_GANGING_PCT
	rm -f $PARITY_SOURCE $PARITY_DATA $PARITY_READBACK $PARITY_RAW
	parity_cleanup
}
log_onexit cleanup

log_assert "a repaired dynamic gang header reaches the read in full"

parity_create_pool -o ashift=12
parity_require_tunable PARITY_REPAIR_WAIT_MS
log_must set_tunable64 PARITY_REPAIR_WAIT_MS 30000
parity_require_tunable PARITY_TEST_AUTO_APPLY
log_must set_tunable64 PARITY_TEST_AUTO_APPLY 1
log_must zfs set compression=off primarycache=none $TESTPOOL
# zdb needs a named dataset: with a bare pool name it reads the MOS.
log_must zfs create -o recordsize=1M $TESTPOOL/gang
parity_arm

save_tunable METASLAB_FORCE_GANGING
save_tunable METASLAB_FORCE_GANGING_PCT
log_must set_tunable64 METASLAB_FORCE_GANGING 200000
log_must set_tunable32 METASLAB_FORCE_GANGING_PCT 100

# The first gang block activates the feature; the second one gets a large
# header (see gang_blocks_dyn_header_pos).
log_must dd if=/dev/urandom of=/$TESTPOOL/gang/first bs=1M count=1
sync_pool $TESTPOOL
typeset status=$(get_pool_prop feature@dynamic_gang_header $TESTPOOL)
[[ "$status" == "active" ]] || log_unsupported "no dynamic gang headers"
log_must dd if=/dev/urandom of=$PARITY_DATA bs=1M count=1
log_must cp $PARITY_DATA /$TESTPOOL/gang/data
sync_pool $TESTPOOL
log_must restore_tunable METASLAB_FORCE_GANGING
log_must restore_tunable METASLAB_FORCE_GANGING_PCT
parity_write /$TESTPOOL/mark 1

typeset first_block=$(get_first_block_dva $TESTPOOL/gang data)
check_is_gang_dva $first_block
typeset leaves=$(read_gang_header $TESTPOOL $first_block 1000 | \
    grep -v HOLE | grep -v "^Found")
typeset nleaves=$(echo "$leaves" | wc -l)
[[ $nleaves -gt 3 ]] || log_unsupported "no large gang header: $nleaves"

# Every gang DVA of the first L0 block: "vdev:offset:asizeG" (hex).
typeset dvas=$(get_first_block $TESTPOOL/gang data | tr ' ' '\n' | grep 'G$')
log_must test -n "$dvas"
typeset hdr_size=4096
typeset off0=$(echo "$dvas" | head -n 1 | awk -F: '{print $2}')
log_must dd if=$PARITY_VDEV of=$PARITY_SOURCE bs=512 \
    skip=$(( (0x$off0 + 4194304) / 512 )) count=$(( hdr_size / 512 ))

# Damage bytes 512 to the end of each copy: the first 512 bytes stay good,
# so a repair that copies only 512 bytes leaves the damage in the read.
typeset dva off
for dva in $dvas; do
	off=$(echo $dva | awk -F: '{print $2}')
	log_must dd if=/dev/urandom of=$PARITY_VDEV bs=512 conv=notrunc \
	    seek=$(( (0x$off + 4194304) / 512 + 1 )) \
	    count=$(( hdr_size / 512 - 1 ))
done

parity_repair_wait provider $TESTPOOL $PARITY_SOURCE \
	$PARITY_PROVIDER_READY $PARITY_RESULT &
PARITY_PROVIDER_PID=$!
log_must parity_wait 15 "test -f $PARITY_PROVIDER_READY"
log_must dd if=/$TESTPOOL/gang/data of=$PARITY_READBACK bs=1M count=1
wait $PARITY_PROVIDER_PID || log_fail "provider did not supply repair data"
PARITY_PROVIDER_PID=""
log_must cmp $PARITY_DATA $PARITY_READBACK

# The self-heal wrote the whole verified header back.
typeset offset asize
read offset asize < $PARITY_RESULT
log_must test -n "$offset" -a "$asize" = "$hdr_size"
log_must dd if=$PARITY_VDEV of=$PARITY_RAW bs=512 \
    skip=$(( (offset + 4194304) / 512 )) count=$(( hdr_size / 512 ))
log_must cmp $PARITY_SOURCE $PARITY_RAW

log_pass "a repaired dynamic gang header reaches the read in full"
