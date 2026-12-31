#!/usr/bin/env bash
# meta:id tun-name
# meta:description TUN-NAME-001/002: a network's Linux interface has the same name on every member and after a restart, and a taken name does not leave the network without an interface
# meta:nodes 2
# meta:networks 2
#
# node1 coordinates two networks, node2 is a member of the first.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"

require_cmd jq ssh scp python3

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="tun-name-$$"
BROUGHT_UP=0

cleanup() {
	[[ $BROUGHT_UP -eq 1 ]] && topology_down "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID"
}
trap cleanup EXIT

on() {
	local node="$1"
	shift
	vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$*"
}

# net <node> <network name> <field>: one field of that network's status.
# node2 has one network, whatever its local name is.
net() {
	local pick="select(.network == \"$2\")"
	[[ $1 == node2 ]] && pick="."
	json_get ".networks[] | $pick | .$3 // empty" "$(on "$1" "tetron status --json")"
}

# wait_iface <node> <network> <regex>: print the interface name once it matches.
wait_iface() {
	local name _
	for _ in $(seq 1 30); do
		name="$(net "$1" "$2" tun_name)"
		if [[ "$name" =~ $3 ]]; then
			echo "$name"
			return 0
		fi
		sleep 2
	done
	log_error "tun-name: $1 interface of $2 is '$name', expected $3"
	return 1
}

# wait_ping <node> <ip>
wait_ping() {
	local _
	for _ in $(seq 1 30); do
		on "$1" "ping -c1 -W2 $2" >/dev/null 2>&1 && return 0
		sleep 1
	done
	return 1
}

failed=0
# check <text> <command...>
check() {
	local text="$1"
	shift
	if "$@"; then
		log_pass "tun-name: $text"
	else
		log_fail "tun-name: $text"
		failed=1
	fi
}

readonly NAMED='^tetron-[0-9a-f]{8}$'
readonly AUTOMATIC='^tetron[0-9]+$'

main() {
	if [[ ! -f "$TESTSUITE_TETRON_BINARY" ]]; then
		log_warn "tun-name: no tetron binary at $TESTSUITE_TETRON_BINARY -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi

	load_hosts_conf "$ROOT/hosts.conf"
	if [[ -z "$TESTSUITE_PHYSICAL_HOST" ]]; then
		TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	fi
	log_info "using physical host: $TESTSUITE_PHYSICAL_HOST"

	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 2 || fatal "tun-name: topology_up failed"
	BROUGHT_UP=1

	local node
	for node in node1 node2; do
		vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$TESTSUITE_TETRON_BINARY" "/tmp/tetron" || fatal "tun-name: vm_upload failed on $node"
		on "$node" "sudo install -m 0755 /tmp/tetron /usr/local/bin/tetron && sudo tetron install" || fatal "tun-name: install failed on $node"
	done

	local out invite
	out="$(on node1 "sudo tetron create --network-name first --hostname node1")" || fatal "tun-name: create first failed"
	invite="$(grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' <<<"$out" | tail -n1)"
	on node1 "sudo tetron create --network-name second --hostname node1" >/dev/null || fatal "tun-name: create second failed"
	on node2 "sudo tetron join $invite --hostname node2" || fatal "tun-name: join failed"

	# TUN-NAME-001
	local first second member v6 want ip1
	first="$(wait_iface node1 first "$NAMED")" || exit 1
	second="$(wait_iface node1 second "$NAMED")" || exit 1
	member="$(wait_iface node2 first "$NAMED")" || exit 1
	ip1="$(net node1 first my_ip)"
	v6="$(net node1 first my_ipv6)"
	want="tetron-$(python3 -c 'import ipaddress,sys; print(ipaddress.IPv6Address(sys.argv[1]).packed[1:5].hex())' "$v6")"
	log_info "first=$first second=$second node2=$member"
	check "the name comes from the network's IPv6 prefix ($want)" test "$first" = "$want"
	check "both members use the same name" test "$member" = "$first"
	check "two networks have different names" test "$first" != "$second"
	check "the interface exists and holds the overlay address" on node1 "ip -o addr show dev $first | grep -qF 'inet $ip1 '"
	check "node2 reaches node1" wait_ping node2 "$ip1"

	on node1 "sudo systemctl restart tetron" || fatal "tun-name: restart failed"
	sleep 3
	check "first keeps its name after a restart" test "$(wait_iface node1 first "$NAMED")" = "$first"
	check "second keeps its name after a restart" test "$(wait_iface node1 second "$NAMED")" = "$second"

	# TUN-NAME-002: something else holds the name when the daemon starts.
	on node2 "sudo systemctl stop tetron && sudo ip link add $first type dummy && sudo systemctl start tetron" || fatal "tun-name: could not take the name on node2"
	member="$(wait_iface node2 first "$AUTOMATIC")" || exit 1
	check "a taken name leads to an automatic one ($member) that works" wait_ping node2 "$ip1"
	check "the fallback is logged" on node2 "sudo journalctl -u tetron --no-pager | grep -q 'using an automatic interface name'"
	check "the other interface is left alone" on node2 "ip -d link show $first | grep -q dummy"

	on node2 "sudo systemctl stop tetron && sudo ip link delete $first && sudo systemctl start tetron" || fatal "tun-name: could not free the name on node2"
	check "the stable name returns once it is free" test "$(wait_iface node2 first "$NAMED")" = "$first"
	check "node2 reaches node1 again" wait_ping node2 "$ip1"

	# Leave, then join again at once.
	out="$(on node1 "sudo tetron invite first create --key-only" | tr -d '\r')"
	invite="$(grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' <<<"$out" | tail -n1)"
	on node2 "sudo tetron leave $(net node2 first network) --force && sudo tetron join $invite --hostname node2" || fatal "tun-name: leave and rejoin failed"
	member="$(wait_iface node2 first '^tetron(-[0-9a-f]{8}|[0-9]+)$')" || exit 1
	check "a rejoin right after a leave has a working interface ($member)" wait_ping node2 "$ip1"

	exit "$failed"
}

main
