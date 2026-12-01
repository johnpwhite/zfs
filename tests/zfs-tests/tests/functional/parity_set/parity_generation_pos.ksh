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
# The record generation never repeats (#212). After a drop to off, an
# export and an import, a new history gets a generation above the old one,
# so a parity service cannot take the changed pool for the old one.
#
# STRATEGY:
# 1. Turn the parity set on and note the generation.
# 2. Write, then turn it off and drop the records; wait for state off.
# 3. Export and import the pool, write, then turn the parity set on again.
# 4. Check that the new generation is greater than the old one.
# 5. Drop again without an export; the generation rises again.
#

verify_runnable "global"
parity_require

function cleanup
{
	parity_cleanup
}
log_onexit cleanup

log_assert "the parity record generation never repeats"

parity_create_pool
parity_arm
typeset -i gen1=$(parity_status_value generation)
log_must test $gen1 -gt 0

parity_write /$TESTPOOL/data 4
log_must zpool set parityset=off $TESTPOOL
log_must zpool parity drop -f $TESTPOOL
log_must parity_wait 60 'test "$(parity_state)" == "off"'

log_must zpool export $TESTPOOL
log_must zpool import -d $PARITY_DIR $TESTPOOL
parity_write /$TESTPOOL/data2 4
parity_arm
typeset -i gen2=$(parity_status_value generation)
log_note "generation before $gen1, after the rejoin $gen2"
[[ $gen2 -gt $gen1 ]] || \
    log_fail "the generation repeated or fell: $gen1 then $gen2"

log_must zpool parity drop -f $TESTPOOL
log_must parity_wait 60 'test "$(parity_state)" == "on"'
typeset -i gen3=$(parity_status_value generation)
[[ $gen3 -gt $gen2 ]] || \
    log_fail "a drop did not raise the generation: $gen2 then $gen3"

log_pass "the parity record generation never repeats"
