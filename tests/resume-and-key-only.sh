#!/usr/bin/env bash
# meta:id resume-and-key-only
# meta:description RESUME-PENDING-001, INVITE-KEY-ONLY-001: resume after a restart is honest, and a saved invite file works as it is
# meta:nodes 2
# meta:networks 1
#
# Part 1: restart and resume at once, several times. "already active" is only
# allowed when status shows the network at that moment.
# Part 2: node2 joins with a file written by `invite create --key-only`.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"

require_cmd jq ssh scp

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="resume-and-key-only-$$"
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

# The daemon answers before its networks are restored; do both in one shell so
# that ssh latency does not hide that moment.
restart_and_resume() {
	local script
	# base64: the text passes through several shells on its way into the VM.
	script="$(base64 -w0 <<'IN_VM'
systemctl restart tetron
for i in $(seq 200); do r="$(tetron resume 2>/dev/null)" && break; done
echo "$r"
tetron status --json
IN_VM
	)"
	on node1 "echo $script | base64 -d | sudo bash"
}

main() {
	if [[ ! -f "$TESTSUITE_TETRON_BINARY" ]]; then
		log_warn "resume-and-key-only: no tetron binary at $TESTSUITE_TETRON_BINARY -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi

	load_hosts_conf "$ROOT/hosts.conf"
	if [[ -z "$TESTSUITE_PHYSICAL_HOST" ]]; then
		TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	fi
	log_info "using physical host: $TESTSUITE_PHYSICAL_HOST"

	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 2 || fatal "resume-and-key-only: topology_up failed"
	BROUGHT_UP=1

	local node
	for node in node1 node2; do
		vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" "$node" "$TESTSUITE_TETRON_BINARY" "/tmp/tetron" || fatal "resume-and-key-only: vm_upload failed on $node"
		on "$node" "sudo install -m 0755 /tmp/tetron /usr/local/bin/tetron && sudo tetron install" || fatal "resume-and-key-only: install failed on $node"
	done

	local out reply nets i bad=0 seen="" key
	on node1 "sudo tetron create --network-name resumenet --hostname node1" >/dev/null || fatal "resume-and-key-only: create failed"
	for i in 1 2 3 4 5; do
		out="$(restart_and_resume)"
		reply="$(sed -n '/^{/q;p' <<<"$out" | tr -d '\r')"
		nets="$(json_get '.networks | length' "$(sed -n '/^{/,$p' <<<"$out")")"
		log_info "resume after restart $i: '$reply' (networks shown: $nets)"
		seen="$seen$reply;"
		[[ "$reply" == *"already active"* && "$nets" == 0 ]] && bad=1
	done
	[[ $bad -eq 0 ]] || { log_fail "resume-and-key-only: 'already active' with no network up"; exit 1; }
	log_pass "resume-and-key-only: resume never claimed 'already active' without a network"
	# No further resume: the network must become active without one.
	local up=0 start=$SECONDS
	while ((SECONDS - start < 90)); do
		[[ "$(json_get '.networks[0].active // false' "$(on node1 "tetron status --json")")" == true ]] && { up=1; break; }
		sleep 2
	done
	[[ $up -eq 1 ]] || { log_fail "resume-and-key-only: the network did not come up by itself"; exit 1; }
	log_info "the network was active $((SECONDS - start)) s after the last resume"
	log_pass "resume-and-key-only: the network came up by itself"

	on node1 "sudo tetron invite resumenet create --key-only > /tmp/invite.txt; wc -l < /tmp/invite.txt" | grep -q 1 || fatal "resume-and-key-only: no invite file"
	key="$(on node1 "cat /tmp/invite.txt" | tr -d '\r')"
	[[ "$key" =~ ^[1-9A-HJ-NP-Za-km-z]{40,}$ ]] || { log_fail "resume-and-key-only: the file holds more than the key"; exit 1; }
	on node2 "echo $key > /tmp/invite.txt; sudo tetron join --invite-file /tmp/invite.txt --hostname node2" || { log_fail "resume-and-key-only: could not join with the file"; exit 1; }
	log_pass "resume-and-key-only: the saved file works with join --invite-file"
}

main
