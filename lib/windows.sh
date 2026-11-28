#!/usr/bin/env bash
# Windows node helpers for tetron-testsuite. Sourced by tests that put a
# Windows machine into a topology -- never executed directly.
#
# The Windows node is any reachable Windows 10/11 (x86_64) machine, declared
# by environment variables rather than created by this suite (there is no
# Vagrant box for client Windows):
#
#   TESTSUITE_WIN_SSH      ssh target of an Administrator account on the node,
#                          key auth already working (e.g. admin@192.0.2.10)
#   TESTSUITE_WIN_PACKAGE  path on this controller to tetron-x86_64-windows.zip
#                          (a release asset, or built with tetron's
#                          contrib/package-windows.ps1)
#   TESTSUITE_WIN_RESET    optional: a command run on this controller before a
#                          test to put the node back into a clean state (for
#                          a VM, typically restoring a snapshot). Unset means
#                          the test cleans up with `tetron uninstall` only.
#
# Commands run on the node as PowerShell, sent with -EncodedCommand (base64
# UTF-16LE), so nothing in them needs quoting for ssh, cmd or PowerShell, and
# the node's default ssh shell does not matter.

# Directory the package is installed from on the node.
readonly WIN_STAGE='C:\tetron-testsuite'
# Where `tetron install` puts the program (WIN-056).
readonly WIN_TETRON='C:\Program Files\tetron\tetron.exe'

# win_configured: true when a Windows node and a package are declared.
win_configured() {
	[[ -n "${TESTSUITE_WIN_SSH:-}" && -f "${TESTSUITE_WIN_PACKAGE:-}" ]]
}

# win_ps <powershell script...>: run on the node, stream output, return its
# exit code. The script's last native command's exit code is propagated.
win_ps() {
	local script="$*"
	local wrapped="\$ErrorActionPreference='Stop'; \$ProgressPreference='SilentlyContinue'; ${script}; exit \$LASTEXITCODE"
	local encoded
	encoded="$(printf '%s' "$wrapped" | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
	ssh -o BatchMode=yes -o ConnectTimeout=15 "$TESTSUITE_WIN_SSH" \
		powershell -NoProfile -NonInteractive -EncodedCommand "$encoded" | tr -d '\r'
	return "${PIPESTATUS[0]}"
}

# win_tetron <args...>: run the installed tetron.exe with <args>.
win_tetron() {
	win_ps "& '$WIN_TETRON' $*"
}

# win_reset: run TESTSUITE_WIN_RESET if declared, then wait for ssh.
win_reset() {
	if [[ -n "${TESTSUITE_WIN_RESET:-}" ]]; then
		log_info "resetting Windows node: $TESTSUITE_WIN_RESET"
		bash -c "$TESTSUITE_WIN_RESET" || return 1
	fi
	local tries=0
	while ((tries < 60)); do
		ssh -o BatchMode=yes -o ConnectTimeout=5 "$TESTSUITE_WIN_SSH" exit 0 2>/dev/null && return 0
		sleep 5
		tries=$((tries + 1))
	done
	log_error "Windows node $TESTSUITE_WIN_SSH unreachable over ssh"
	return 1
}

# win_install: copy the package to the node, extract it to a fresh staging
# folder and run `tetron.exe install` from there (which copies itself into
# %ProgramFiles%\tetron and starts the service).
win_install() {
	win_ps "Remove-Item -Recurse -Force '$WIN_STAGE' -ErrorAction SilentlyContinue; New-Item -ItemType Directory '$WIN_STAGE' | Out-Null" >/dev/null || return 1
	scp -q -o BatchMode=yes "$TESTSUITE_WIN_PACKAGE" "$TESTSUITE_WIN_SSH:C:/tetron-testsuite/tetron.zip" || return 1
	win_ps "Expand-Archive -Path '$WIN_STAGE\\tetron.zip' -DestinationPath '$WIN_STAGE\\pkg'; & '$WIN_STAGE\\pkg\\tetron.exe' install"
}

# win_uninstall: remove the service and program files (keeps %ProgramData%).
win_uninstall() {
	win_ps "if (Test-Path '$WIN_TETRON') { & '$WIN_TETRON' uninstall } elseif (Test-Path '$WIN_STAGE\\pkg\\tetron.exe') { & '$WIN_STAGE\\pkg\\tetron.exe' uninstall }"
}

# win_forget_networks: leave every network the node has saved, so a test
# starts from no networks without deleting the node's identity.
win_forget_networks() {
	local names
	names="$(win_tetron status --json 2>/dev/null | jq -r '.networks[]?.network' 2>/dev/null)" || true
	local n
	for n in $names; do
		win_tetron leave "$n" --force >/dev/null 2>&1 || true
	done
}

# win_ping <ip> [count]: ping from the node; succeeds when every echo is
# answered.
win_ping() {
	local ip="$1" count="${2:-3}"
	win_ps "\$r = Test-Connection -ComputerName '$ip' -Count $count -ErrorAction SilentlyContinue; if (@(\$r).Count -eq $count) { exit 0 } else { exit 1 }" >/dev/null
}

# win_count <powershell expression yielding a collection>: print its count.
win_count() {
	win_ps "@($*).Count"
}
