#!/usr/bin/env bash
# meta:id windows-interop
# meta:description Linux coordinator + Windows member: join, ping both ways, no default route via Wintun, standby/resume, service crash restart, leave and uninstall clean up
# meta:nodes 1
# meta:networks 1
#
# One Linux VM (vagrant-libvirt, like every other test) creates a network; a
# Windows node declared through lib/windows.sh (TESTSUITE_WIN_SSH,
# TESTSUITE_WIN_PACKAGE, optional TESTSUITE_WIN_RESET) installs the Windows
# package and joins it. Skips when no Windows node is declared.
#
# The Windows node keeps its identity across runs (%ProgramData%\tetron is
# kept by uninstall), so the test leaves every network already saved on it
# before joining, and uninstalls tetron at the end.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/lib/common.sh"
# shellcheck source=../lib/topology.sh
source "$ROOT/lib/topology.sh"
# shellcheck source=../lib/windows.sh
source "$ROOT/lib/windows.sh"

require_cmd jq ssh scp iconv base64

: "${TESTSUITE_TETRON_BINARY:=$ROOT/../tetron/target/release/tetron}"
: "${TESTSUITE_PHYSICAL_HOST:=}"

RUN_ID="windows-interop-$$"
BROUGHT_UP=0
WIN_INSTALLED=0
FAILURES=0

check() {
	local what="$1"
	shift
	if "$@"; then
		log_pass "windows-interop: $what"
	else
		log_fail "windows-interop: $what"
		FAILURES=$((FAILURES + 1))
	fi
}

cleanup() {
	if [[ $WIN_INSTALLED -eq 1 ]]; then
		win_forget_networks
		win_uninstall >/dev/null 2>&1 || true
	fi
	[[ $BROUGHT_UP -eq 1 ]] && topology_down "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID"
}
trap cleanup EXIT

linux_ping() { vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" node1 "ping -c 3 -W 2 $1" >/dev/null 2>&1; }
linux_ping_fails() { ! vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" node1 "ping -c 2 -W 2 $1" >/dev/null 2>&1; }

# Poll until the Windows node answers pings from Linux (connection setup,
# service restart), up to $2 seconds.
wait_linux_reaches() {
	local ip="$1" limit="$2" waited=0
	while ((waited < limit)); do
		linux_ping "$ip" && return 0
		sleep 5
		waited=$((waited + 5))
	done
	return 1
}

no_default_route_via_tetron() {
	[[ "$(win_count "Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { (\$_.DestinationPrefix -eq '0.0.0.0/0' -or \$_.DestinationPrefix -eq '::/0') -and \$_.InterfaceAlias -like 'tetron-*' }")" == "0" ]]
}
no_tetron_adapters() {
	[[ "$(win_count "Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object Name -like 'tetron-*'")" == "0" ]]
}
no_tetron_rules() {
	[[ "$(win_count "Get-NetFirewallRule -DisplayName 'tetron tetron-* echo' -ErrorAction SilentlyContinue")" == "0" ]]
}
no_tetron_service() {
	[[ "$(win_count "Get-Service tetron -ErrorAction SilentlyContinue")" == "0" ]]
}

main() {
	if ! win_configured; then
		log_warn "windows-interop: no Windows node declared (set TESTSUITE_WIN_SSH and TESTSUITE_WIN_PACKAGE, see lib/windows.sh) -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi
	if [[ ! -f "$TESTSUITE_TETRON_BINARY" ]]; then
		log_warn "windows-interop: no Linux tetron binary at $TESTSUITE_TETRON_BINARY -- skipping"
		exit "$TESTSUITE_SKIP_CODE"
	fi

	load_hosts_conf "$ROOT/hosts.conf"
	if [[ -z "$TESTSUITE_PHYSICAL_HOST" ]]; then
		TESTSUITE_PHYSICAL_HOST="$(printf '%s\n' "${!TESTSUITE_HOSTS[@]}" | sort | head -n1)"
	fi
	log_info "using physical host: $TESTSUITE_PHYSICAL_HOST, Windows node: $TESTSUITE_WIN_SSH"

	win_reset || fatal "windows-interop: Windows node not reachable"
	win_uninstall >/dev/null 2>&1 || true
	win_install || fatal "windows-interop: installing the Windows package failed"
	WIN_INSTALLED=1
	win_forget_networks

	topology_up "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" 1 || fatal "windows-interop: topology_up failed"
	BROUGHT_UP=1
	vm_upload "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" node1 "$TESTSUITE_TETRON_BINARY" /tmp/tetron || fatal "windows-interop: vm_upload failed"
	vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" node1 "sudo install -m 0755 /tmp/tetron /usr/local/bin/tetron && sudo tetron install" >/dev/null || fatal "windows-interop: Linux install failed"

	local create_out invite
	create_out="$(vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" node1 "sudo tetron create --network-name wininterop --hostname lnode")" || fatal "windows-interop: create failed"
	invite="$(echo "$create_out" | grep -oE '[1-9A-HJ-NP-Za-km-z]{40,}' | tail -n1)"
	[[ -n "$invite" ]] || fatal "windows-interop: no invite in create output"

	win_tetron join "$invite" --hostname wnode >/dev/null || fatal "windows-interop: Windows join failed"
	win_tetron resume >/dev/null 2>&1 || true

	local wjson wip lip
	wjson="$(win_tetron status --json)"
	wip="$(json_get '.networks[] | select(.network=="wininterop") | .my_ip' "$wjson")"
	lip="$(json_get '.networks[] | select(.network=="wininterop") | .my_ip' "$(vm_run "$TESTSUITE_PHYSICAL_HOST" "$RUN_ID" node1 "tetron status --json")")"
	log_info "overlay: Linux $lip, Windows $wip"

	check "Linux reaches the Windows node over the mesh" wait_linux_reaches "$wip" 90
	check "Windows reaches the Linux node over the mesh" win_ping "$lip"
	check "no default route through a tetron adapter" no_default_route_via_tetron

	win_tetron standby >/dev/null
	check "standby blocks traffic to the Windows node" linux_ping_fails "$wip"
	win_tetron resume >/dev/null
	check "resume restores traffic" wait_linux_reaches "$wip" 30

	# The service manager restarts a crashed service (failure actions up to
	# 30 s after repeated failures), and the network comes back on its own.
	win_ps "Stop-Process -Name tetron -Force" >/dev/null 2>&1
	check "a killed service comes back and the network is restored" wait_linux_reaches "$wip" 150

	win_tetron leave wininterop --force >/dev/null
	check "leave removes the adapter" no_tetron_adapters
	check "leave removes the echo firewall rules" no_tetron_rules

	win_uninstall >/dev/null
	WIN_INSTALLED=0
	check "uninstall removes the service" no_tetron_service
	check "uninstall leaves no tetron adapter" no_tetron_adapters

	if ((FAILURES > 0)); then
		log_fail "windows-interop: $FAILURES check(s) failed"
		exit 1
	fi
	log_pass "windows-interop"
}

main "$@"
