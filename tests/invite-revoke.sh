#!/usr/bin/env bash
# meta:id invite-revoke
# meta:description INVITE-CONVERGE-001: a revoked or used invite is dead on every coordinator, and an invite made on one is known to the other
# meta:nodes 3
# meta:networks 1
#
# node1 creates the network and an invite before node2 joins, so node2 holds a
# copy of that invite. node2 is then made a coordinator, node1 revokes the
# invite and stops. node3 presents it to node2, which must refuse.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"

require_cmd jq ssh scp

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="invite-revoke-$$"
BROUGHT_UP=0
NET=""

cleanup() {
	[[ $BROUGHT_UP -eq 1 ]] && topology_down "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID"
}
trap cleanup EXIT

on() {
	local node="$1"
	shift
	vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$*"
}

# invite_status <node> <id>: active, revoked, or absent
invite_status() {
	json_get "[.[] | select(.id == \"$2\")][0] | if . == null then \"absent\" elif .revoked then \"revoked\" else \"active\" end" \
		"$(on "$1" "sudo tetron --json invite $NET list")"
}

# wait_invite <node> <id> <status>: allow several poll intervals.
wait_invite() {
	local got _
	for _ in $(seq 1 10); do
		got="$(invite_status "$1" "$2")"
		[[ "$got" == "$3" ]] && return 0
		sleep 5
	done
	log_fail "invite-revoke: invite $2 on $1 is $got, expected $3"
	return 1
}

mint() { on "$1" "sudo tetron --json invite $NET create"; }

main() {
	if [[ ! -f "$TESTSUITE_TETRON_BINARY" ]]; then
		log_warn "invite-revoke: no tetron binary at $TESTSUITE_TETRON_BINARY -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi

	load_hosts_conf "$ROOT/hosts.conf"
	if [[ -z "$TESTSUITE_PHYSICAL_HOST" ]]; then
		TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	fi
	log_info "using physical host: $TESTSUITE_PHYSICAL_HOST"

	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 3 || fatal "invite-revoke: topology_up failed"
	BROUGHT_UP=1

	local node
	for node in node1 node2 node3; do
		vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$TESTSUITE_TETRON_BINARY" "/tmp/tetron" || fatal "invite-revoke: vm_upload failed on $node"
		on "$node" "sudo install -m 0755 /tmp/tetron /usr/local/bin/tetron && sudo tetron install" || fatal "invite-revoke: install failed on $node"
	done

	local revoked used from2 rkey ukey rid uid fid failed=0
	# A short poll interval keeps the test quick; the default is 60 s.
	on node1 "sudo tetron config set poller-interval 10"
	on node2 "sudo tetron config set poller-interval 10"
	on node1 "sudo tetron create --network-name invrevoke --hostname node1" || fatal "invite-revoke: create failed"
	NET="$(json_get '.networks[0].network_key' "$(on node1 "tetron status --json")")"
	[[ "$NET" =~ ^[0-9a-zA-Z]{40,}$ ]] || fatal "invite-revoke: no network key"
	revoked="$(mint node1)" used="$(mint node1)"
	rkey="$(json_get .invite_key "$revoked")" rid="$(json_get .invite_id "$revoked")"
	ukey="$(json_get .invite_key "$used")" uid="$(json_get .invite_id "$used")"
	[[ -n "$rkey" && -n "$ukey" ]] || fatal "invite-revoke: could not create invites"

	# node2 joins with the second invite and holds a copy of the first.
	sleep 5
	on node2 "sudo tetron join $ukey --hostname node2" || fatal "invite-revoke: node2 could not join"
	sleep 10
	on node1 "sudo tetron admin $NET add node2" || fatal "invite-revoke: could not make node2 a coordinator"
	sleep 5
	wait_invite node2 "$rid" active || fatal "invite-revoke: node2 does not hold the invite, so this test proves nothing"

	on node1 "sudo tetron invite $NET revoke $rid" || fatal "invite-revoke: revoke failed"
	from2="$(mint node2)" fid="$(json_get .invite_id "$from2")"

	wait_invite node2 "$rid" revoked && log_pass "invite-revoke: the revocation reached the second coordinator" || failed=1
	wait_invite node2 "$uid" absent && log_pass "invite-revoke: the used invite is gone on the second coordinator" || failed=1
	wait_invite node1 "$fid" active && log_pass "invite-revoke: an invite made on node2 is known to node1" || failed=1
	wait_invite node2 "$fid" active && log_pass "invite-revoke: node2 kept the invite it made" || failed=1
	wait_invite node1 "$rid" revoked && log_pass "invite-revoke: the invite is still revoked on node1" || failed=1

	on node1 "sudo systemctl stop tetron" || fatal "invite-revoke: could not stop node1"
	sleep 5
	if on node3 "sudo timeout 90 tetron join $rkey --hostname node3"; then
		log_fail "invite-revoke: a revoked invite admitted node3 through the second coordinator"
		failed=1
	else
		log_pass "invite-revoke: the second coordinator refused the revoked invite"
	fi
	# The refusal must be about that invite, not a broken join path.
	if on node3 "sudo timeout 90 tetron join $(json_get .invite_key "$from2") --hostname node3"; then
		log_pass "invite-revoke: the same node joins with a valid invite"
	else
		log_fail "invite-revoke: node3 could not join with a valid invite"
		failed=1
	fi
	exit $failed
}

main
