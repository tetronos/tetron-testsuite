#!/usr/bin/env bash
# meta:id selfcapture-route
# meta:description SELFCAPTURE-ROUTE-002: tetron's own socket can not reach overlay addresses, and nothing else is rerouted
# meta:nodes 2
# meta:networks 1
#
# Asks the kernel which route it selects for a packet from tetron's own port,
# instead of only checking that a rule exists.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"

require_cmd jq ssh scp

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="selfcapture-route-$$"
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

# route_of <node> <ip> [port]: the route the kernel picks, one line.
route_of() {
	on "$1" "sudo ip route get $2 ${3:+ipproto udp sport $3} 2>&1 | head -n1" | tr -d '\r'
}

failed=0
# expect <text> <grep pattern> <actual>
expect() {
	if grep -qE "$2" <<<"$3"; then
		log_pass "selfcapture-route: $1"
	else
		log_fail "selfcapture-route: $1 (got: $3)"
		failed=1
	fi
}

main() {
	if [[ ! -f "$TESTSUITE_TETRON_BINARY" ]]; then
		log_warn "selfcapture-route: no tetron binary at $TESTSUITE_TETRON_BINARY -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi

	load_hosts_conf "$ROOT/hosts.conf"
	if [[ -z "$TESTSUITE_PHYSICAL_HOST" ]]; then
		TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	fi
	log_info "using physical host: $TESTSUITE_PHYSICAL_HOST"

	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 2 || fatal "selfcapture-route: topology_up failed"
	BROUGHT_UP=1

	local node
	for node in node1 node2; do
		vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$TESTSUITE_TETRON_BINARY" "/tmp/tetron" || fatal "selfcapture-route: vm_upload failed on $node"
		on "$node" "sudo install -m 0755 /tmp/tetron /usr/local/bin/tetron && sudo tetron install" || fatal "selfcapture-route: install failed on $node"
	done

	local created invite port ip2 lan2 out
	# A rule as an older version left it; the daemon must replace it.
	on node1 "sudo ip rule add ipproto udp sport 43737 table 52369 priority 52369"
	on node1 "sudo systemctl restart tetron" || fatal "selfcapture-route: restart failed"
	sleep 3
	created="$(on node1 "sudo tetron create --network-name selfcap --hostname node1")" || fatal "selfcapture-route: create failed"
	invite="$(grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' <<<"$created" | tail -n1)"
	on node2 "sudo tetron join $invite --hostname node2" || fatal "selfcapture-route: join failed"
	sleep 15
	port="$(on node1 "ip rule list" | sed -n 's/.*sport \([0-9]*\) lookup 52369.*/\1/p' | head -n1)"
	ip2="$(json_get '.networks[0].peers[0].ip' "$(on node1 "tetron status --json")")"
	lan2="$(on node2 "ip -4 -o addr show scope global | grep -vE 'tun|tetron' | head -n1" | sed -E 's/.*inet ([0-9.]+).*/\1/')"
	[[ -n "$port" && -n "$ip2" && -n "$lan2" ]] || fatal "selfcapture-route: missing data (port=$port ip=$ip2 lan=$lan2)"

	expect "the old rule is gone and there is exactly one" '^1$' "$(on node1 "ip rule list | grep -c 'lookup 52369'" | tr -dc 0-9)"
	expect "an application reaches the overlay address through the tunnel" 'dev (tun|tetron)' "$(route_of node1 "$ip2")"
	expect "tetron's own port can not" 'unreachable|No route to host' "$(route_of node1 "$ip2" "$port")"
	out="$(route_of node1 "$lan2" "$port")"
	expect "a peer on the local network is still reached directly" "$lan2 dev" "$out"
	expect "the internet route is the same for both" "^$(route_of node1 192.0.2.1 | grep -oE 'via [0-9.]+ dev [a-z0-9]+')$" "$(route_of node1 192.0.2.1 "$port" | grep -oE 'via [0-9.]+ dev [a-z0-9]+')"
	expect "the peers are connected and pass traffic" ' 0% packet loss' "$(on node1 "ping -c 5 -W 3 $ip2")"
	expect "the connection is direct" '^direct$' "$(json_get '.networks[0].peers[0].connection | tostring | ascii_downcase | if test("direct") then "direct" else . end' "$(on node1 "tetron status --json")")"

	on node1 "sudo tetron standby"
	expect "standby removes the route" '^0$' "$(on node1 "ip route show table 52369 2>/dev/null | grep -c unreachable" | tr -dc 0-9)"
	on node1 "sudo tetron resume"
	expect "resume adds it again" '^1$' "$(on node1 "ip route show table 52369 | grep -c unreachable" | tr -dc 0-9)"
	on node1 "sudo tetron leave selfcap --force"
	expect "leaving removes the route" '^0$' "$(on node1 "ip route show table 52369 2>/dev/null | grep -c unreachable" | tr -dc 0-9)"
	exit $failed
}

main
