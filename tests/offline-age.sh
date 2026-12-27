#!/usr/bin/env bash
# meta:id offline-age
# meta:description LASTSEEN-DISPLAY-ONLY-001, LASTSEEN-LOCAL-001: a peer's offline age survives a coordinator restart and counts from the last real contact
# meta:nodes 2
# meta:networks 1
#
# node1 is the coordinator, node2 a member.
#
# Part 1: node2 goes offline and node1 records when. node1 then restarts, so
# its startup dial to node2 fails. That failed dial must not move last_seen.
#
# Part 2: node2 comes back, then node1 stops while node2 is still connected,
# so no coordinator observes a disconnect. After node1 starts again (node2 now
# off), last_seen must be the time node1 stopped, not the older value from
# part 1 and not the time of the restart.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"

require_cmd jq ssh scp

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="offline-age-$$"
BROUGHT_UP=0
# Longer than the daemon's 10 s startup dial timeout, with margin.
readonly SETTLE_SECS=25

cleanup() {
	[[ $BROUGHT_UP -eq 1 ]] && topology_down "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID"
}
trap cleanup EXIT

on() {
	local node="$1"
	shift
	vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$*"
}

# node1's view of node2: "<online|offline> <last_seen>"
node2_state() {
	json_get '.networks[0].peers[0] | "\(if .connection then "online" else "offline" end) \(.last_seen // 0)"' \
		"$(on node1 "tetron status --json")"
}

# wait_node2 <online|offline>: poll node1 until it reports that state.
wait_node2() {
	local want="$1" state _
	for _ in $(seq 1 30); do
		state="$(node2_state)"
		[[ "$state" == "$want "* ]] && return 0
		sleep 2
	done
	fatal "offline-age: node1 never saw node2 $want (last: $state)"
}

main() {
	if [[ ! -f "$TESTSUITE_TETRON_BINARY" ]]; then
		log_warn "offline-age: no tetron binary at $TESTSUITE_TETRON_BINARY -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi

	load_hosts_conf "$ROOT/hosts.conf"
	if [[ -z "$TESTSUITE_PHYSICAL_HOST" ]]; then
		TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	fi
	log_info "using physical host: $TESTSUITE_PHYSICAL_HOST"

	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 2 || fatal "offline-age: topology_up failed"
	BROUGHT_UP=1

	local node
	for node in node1 node2; do
		vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$TESTSUITE_TETRON_BINARY" "/tmp/tetron" || fatal "offline-age: vm_upload failed on $node"
		on "$node" "sudo install -m 0755 /tmp/tetron /usr/local/bin/tetron && sudo tetron install" || fatal "offline-age: install failed on $node"
	done

	local create_out invite
	create_out="$(on node1 "sudo tetron create --network-name offlineage --hostname node1")" || fatal "offline-age: 'tetron create' failed"
	invite="$(echo "$create_out" | grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' | tail -n1)"
	[[ -n "$invite" ]] || fatal "offline-age: could not find an invite code"
	on node2 "sudo tetron join $invite --hostname node2" || fatal "offline-age: 'tetron join' failed"
	wait_node2 online

	# Part 1: a failed startup dial must not move last_seen.
	on node2 "sudo systemctl stop tetron" || fatal "offline-age: could not stop node2"
	wait_node2 offline
	local before after
	before="$(node2_state)"
	log_info "node2 went offline: $before"
	sleep "$SETTLE_SECS"
	on node1 "sudo systemctl restart tetron" || fatal "offline-age: could not restart node1"
	sleep "$SETTLE_SECS"
	after="$(node2_state)"
	if [[ "$after" != "$before" || "$before" == *" 0" ]]; then
		log_fail "offline-age: a coordinator restart moved node2's last_seen (before: $before, after: $after)"
		exit 1
	fi
	log_pass "offline-age: a coordinator restart left node2's last_seen alone ($after)"

	# Part 2: the coordinator stops first, so nothing observes a disconnect.
	on node2 "sudo systemctl start tetron" || fatal "offline-age: could not start node2"
	wait_node2 online
	# Clocks are read on node1 only, so VM clock skew does not matter.
	local stop_from stop_to seen
	stop_from="$(on node1 "date +%s" | tr -dc 0-9)"
	on node1 "sudo systemctl stop tetron" || fatal "offline-age: could not stop node1"
	stop_to="$(on node1 "date +%s" | tr -dc 0-9)"
	on node2 "sudo systemctl stop tetron" || fatal "offline-age: could not stop node2"
	sleep "$SETTLE_SECS"
	on node1 "sudo systemctl start tetron" || fatal "offline-age: could not start node1"
	sleep "$SETTLE_SECS"
	after="$(node2_state)"
	seen="${after##* }"
	if [[ "$after" != "offline "* ]] || ((seen < stop_from || seen > stop_to)); then
		log_fail "offline-age: expected last_seen between $stop_from and $stop_to (node1 stopping), got: $after"
		exit 1
	fi
	log_pass "offline-age: last_seen is the time node1 last had the connection ($seen)"
}

main
