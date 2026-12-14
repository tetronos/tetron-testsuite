#!/usr/bin/env bash
# meta:id roster-access
# meta:description The member list is served to members only; join, removal and mixed versions still work
# meta:nodes 4
# meta:networks 1
#
# ROSTER-ACCESS-001..003 (tetron repo). TESTSUITE_TETRON_OLD_BINARY, a release
# without the rule, adds the two mixed-version checks.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"

require_cmd jq ssh scp

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="roster-access-$$"
BROUGHT_UP=0

cleanup() {
	[[ $BROUGHT_UP -eq 1 ]] && topology_down "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID"
}
trap cleanup EXIT

main() {
	load_hosts_conf "$ROOT/hosts.conf"
	[[ -n "$TESTSUITE_PHYSICAL_HOST" ]] || TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 4 || fatal "roster-access: topology_up failed"
	BROUGHT_UP=1
	on() { vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$1" "$2" 2>&1 | tr -d '\r' | grep -v '^\[fog\]'; return "${PIPESTATUS[0]}"; }
	pass() { log_pass "roster-access: $*"; }
	fail() { log_fail "roster-access: $*"; exit 1; }
	use() { on $1 "sudo systemctl stop tetron 2>/dev/null; sudo install -m755 /tmp/$2 /usr/local/bin/tetron && sudo tetron install" >/dev/null || fatal "install of $2 failed on $1"; }
	invite() { on node1 "sudo tetron invite $1 create --json" | grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' | tail -n1; }
	create() { on node1 "sudo tetron create --network-name $1 --hostname node1 --subnet $2" >/dev/null || fatal "create $1 failed"; }
	join() { on $1 "sudo tetron join $2 --hostname $1"; }
	field() { json_get "$2" "$(on $1 'tetron status --json')"; }
	members() { field node1 ".networks[] | select(.network==\"$1\") | .member_count // 0"; }
	has_net() { [[ -n "$(field $1 ".networks[] | select(.network==\"$2\") | .network")" ]]; }
	wait_for() { local i; for i in $(seq 1 24); do eval "$1" && return 0; sleep 5; done; return 1; }

	local n
	for n in node1 node2 node3 node4; do
		vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" $n "$TESTSUITE_TETRON_BINARY" /tmp/new || fatal "upload failed on $n"
		[[ -n "${TESTSUITE_TETRON_OLD_BINARY:-}" ]] && { vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" $n "$TESTSUITE_TETRON_OLD_BINARY" /tmp/old || fatal "upload failed on $n"; }
		use $n new
	done

	create closed 10.91.0.0/24
	local used
	used="$(invite closed)"
	join node2 "$used" >/dev/null || fail "join with an invite failed"
	wait_for '[[ $(members closed) == 1 ]]' || fail "node2 never appeared"
	pass "a new machine joins with an invite"
	local key out
	key="$(field node1 '.networks[0].network_key')"

	# a spent invite names the network but is no longer accepted by it
	out="$(join node3 "$used")" && fail "joined with a spent invite"
	grep -q 'invite rejected' <<<"$out" || fail "spent invite was not refused the member list: $out"
	pass "a spent invite does not give the member list"

	on node2 "sudo systemctl restart tetron" >/dev/null
	wait_for 'on node2 "ping -c1 -W2 $(field node2 ".networks[0].peers[0].ip")" >/dev/null' || fail "member did not come back after a restart"
	pass "a member restarts and reconnects"

	join node3 "$(invite closed)" >/dev/null || fail "node3 join failed"
	wait_for '[[ $(members closed) == 2 ]]' || fail "node3 never appeared"
	local id3 id2
	id3="$(field node3 '.endpoint')"
	id2="$(field node2 '.endpoint')"
	on node1 "sudo tetron kick $key $id3" >/dev/null || fail "kick of node3 failed"
	wait_for '! has_net node3 closed' || fail "a removed online member never left"
	pass "a removed member that is online leaves"

	on node2 "sudo systemctl stop tetron" >/dev/null
	on node1 "sudo tetron kick $key $id2" >/dev/null || fail "kick of node2 failed"
	sleep 10
	on node2 "sudo systemctl start tetron" >/dev/null
	wait_for '! has_net node2 closed' || fail "a member removed while offline never left"
	pass "a member removed while offline leaves when it returns"

	if [[ -z "${TESTSUITE_TETRON_OLD_BINARY:-}" ]]; then
		log_warn "roster-access: no TESTSUITE_TETRON_OLD_BINARY, mixed versions not checked"
		return 0
	fi
	create mixed 10.92.0.0/24
	use node4 old
	out="$(join node4 "$(invite mixed)")" && fail "an old joiner got in through a new coordinator"
	pass "an old version can not join through a new coordinator"

	join node3 "$(invite mixed)" >/dev/null || fail "new joiner setup failed"
	wait_for '[[ $(members mixed) == 1 ]]' || fail "node3 never appeared in mixed"
	use node3 old
	wait_for 'on node3 "ping -c1 -W2 $(field node3 ".networks[] | select(.network==\"mixed\") | .peers[0].ip")" >/dev/null' || fail "an old member lost a new coordinator"
	pass "an old member keeps working with a new coordinator"

	use node4 old
	use node3 old
	on node3 "sudo tetron create --network-name oldnet --hostname node3 --subnet 10.93.0.0/24" >/dev/null || fatal "create oldnet failed"
	out="$(on node3 "sudo tetron invite oldnet create --json" | grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' | tail -n1)"
	use node4 new
	join node4 "$out" >/dev/null || fail "a new joiner could not join an old coordinator"
	pass "a new version joins through an old coordinator"
}

main
