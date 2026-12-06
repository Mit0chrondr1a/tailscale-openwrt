#!/bin/sh
# Install a minimal, procd-managed Tailscale runtime for OpenWrt.
# The official Tailscale binaries live in /tmp; identity and ancillary state
# remain persistent. By default, no third-party mirror is used and the runtime
# resolves, SHA-256-verifies, and installs the latest official stable release
# from pkgs.tailscale.com on every boot and service restart (falling back to
# the last known-good release if a new release fails verification). To pin an
# exact version instead, use --update X.Y.Z (or set TAILSCALE_VERSION=X.Y.Z on
# initial install); pass --update latest to resume tracking latest. OpenWrt's
# opkg and apk package managers are both supported. UDP GRO forwarding is an
# explicit opt-in: --enable-udp-gro. A foreign legacy OpenWrt service can be
# replaced without logging the node out by explicitly passing --adopt-legacy.

set -eu

INSTALLER_VERSION="2026.12.05-2"
DEFAULT_TAILSCALE_VERSION="${TAILSCALE_VERSION:-latest}"
INIT_SCRIPT="/etc/init.d/tailscale"
FETCHER="/usr/libexec/tailscale-ram-fetch"
RUNNER="/usr/libexec/tailscale-ram-run"
GRO_HELPER="/usr/libexec/tailscale-ram-udp-gro"
GRO_HOTPLUG="/etc/hotplug.d/iface/99-tailscale-ram-udp-gro"
UCI_CONFIG="/etc/config/tailscale-ram"
MANAGED_MARKER="tailscale-ram-managed"
ADOPT_WORKER="/usr/libexec/tailscale-ram-adopt"
ADOPT_INIT="/etc/init.d/tailscale-ram-adopt"
ADOPT_CONFIG="/etc/config/tailscale-ram-adopt"
LEGACY_BACKUP_ROOT="/etc/tailscale-ram-legacy"
ACTION="install"
REQUESTED_VERSION=""
ENABLE_UDP_GRO=0
ADOPT_LEGACY=0
IS_ADOPTION=0
RUN_DEFAULT_UP=0

die() {
	echo "ERROR: $*" >&2
	exit 1
}

usage() {
	cat <<EOF
tailscale-ram installer $INSTALLER_VERSION

Usage:
  sh $0 [--enable-udp-gro]
      Install or repair the managed RAM runtime. New installations default to
      '$DEFAULT_TAILSCALE_VERSION' (set TAILSCALE_VERSION=X.Y.Z to pin on first
      install). When tracking 'latest', the latest official stable release is
      fetched from pkgs.tailscale.com and verified on every boot and service
      restart. Intentional pins created with --update X.Y.Z are preserved;
      unpinned exact versions from older installer revisions are migrated to
      'latest' with the prior version retained as a fallback.
      On first installation, Tailscale is brought up with SSH and exit-node
      advertisement enabled, Tailscale DNS disabled, and netfilter mode on.

  sh $0 --update <latest|X.Y.Z> [--enable-udp-gro]
      Fetch, verify, configure, and activate either the latest official stable
      release ('latest', updating automatically on reboot/restart) or an exact
      pinned version ('X.Y.Z').

  sh $0 --adopt-legacy [--enable-udp-gro]
      Safely replace a running legacy OpenWrt Tailscale service while retaining
      its authenticated node identity and preferences.

Options:
  --adopt-legacy
      Replace a running non-managed /etc/init.d/tailscale while preserving its
      existing node state, credentials, Tailscale IP, and saved preferences.
      The verified handover runs under procd so it survives loss of the current
      Tailscale SSH session and rolls back automatically if identity/health
      verification fails. This option cannot be combined with --update.

  --enable-udp-gro
      Install ethtool, enable Tailscale's recommended UDP GRO forwarding
      settings on the active IPv4/IPv6 egress device(s) and their underlying
      physical/VLAN device(s) (for example, both pppoe-wan and its backing
      Ethernet device), and reapply them after boot and OpenWrt interface
      events. Once enabled, this setting stays enabled in
      /etc/config/tailscale-ram.

  --version
      Print the installer revision and exit.
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--update)
			[ "$ACTION" != "update" ] || die "--update may be specified only once"
			[ "$#" -ge 2 ] || die "--update requires 'latest' or an exact X.Y.Z version"
			ACTION="update"
			REQUESTED_VERSION="$2"
			shift 2
			;;
		--enable-udp-gro)
			ENABLE_UDP_GRO=1
			shift
			;;
		--adopt-legacy)
			[ "$ADOPT_LEGACY" = "0" ] || die "--adopt-legacy may be specified only once"
			ADOPT_LEGACY=1
			shift
			;;
		--help | -h)
			usage
			exit 0
			;;
		--version)
			printf '%s\n' "$INSTALLER_VERSION"
			exit 0
			;;
		*)
			usage >&2
			die "invalid argument: $1"
			;;
	esac
done

[ "$ADOPT_LEGACY" != "1" ] || [ "$ACTION" = "install" ] ||
	die "--adopt-legacy cannot be combined with --update"

[ "$(id -u)" = "0" ] || die "run this installer as root"
[ -f /etc/openwrt_release ] || die "this installer is intended for OpenWrt"

for base_command in awk grep sed uci; do
	command -v "$base_command" >/dev/null 2>&1 ||
		die "required OpenWrt base command '$base_command' is missing"
done

if command -v apk >/dev/null 2>&1; then
	PACKAGE_MANAGER="apk"
elif command -v opkg >/dev/null 2>&1; then
	PACKAGE_MANAGER="opkg"
else
	die "neither OpenWrt package manager (apk or opkg) was found"
fi

append_package() {
	package_to_add="$1"
	case " $PACKAGES_TO_INSTALL " in
		*" $package_to_add "*) ;;
		*) PACKAGES_TO_INSTALL="${PACKAGES_TO_INSTALL:+$PACKAGES_TO_INSTALL }$package_to_add" ;;
	esac
}

install_packages() {
	[ -n "$PACKAGES_TO_INSTALL" ] || return 0

	echo "Installing required OpenWrt packages with $PACKAGE_MANAGER: $PACKAGES_TO_INSTALL"
	case "$PACKAGE_MANAGER" in
		apk)
			# OpenWrt 25.12 and later: -U refreshes indexes for this add only.
			apk -U add $PACKAGES_TO_INSTALL
			;;
		opkg)
			opkg update
			opkg install $PACKAGES_TO_INSTALL
			;;
	esac
}

is_valid_exact_version() {
	version_to_check="$1"
	case "$version_to_check" in
		"" | *[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	[ "$(printf '%s\n' "$version_to_check" | awk -F. 'NF == 3 { print "yes" }')" = "yes" ]
}

validate_version_spec() {
	version_to_check="$1"
	[ "$version_to_check" = "latest" ] && return 0
	is_valid_exact_version "$version_to_check" ||
		die "version must be 'latest' or the exact stable form X.Y.Z: $version_to_check"
}

read_installed_version() {
	installed_ver=""
	if [ -f /tmp/tailscale-ram/installed-version ]; then
		installed_ver="$(awk -F: 'NR == 1 { print $1 }' /tmp/tailscale-ram/installed-version 2>/dev/null || true)"
	elif [ -x /tmp/tailscale ]; then
		installed_ver="$(/tmp/tailscale version 2>/dev/null | sed -n '1p' || true)"
	fi
	if is_valid_exact_version "$installed_ver"; then
		printf '%s\n' "$installed_ver"
	fi
}

write_last_version() {
	last_ver_dir="$1"
	last_ver_value="$2"
	is_valid_exact_version "$last_ver_value" || return 0
	mkdir -p "$last_ver_dir"
	chmod 0700 "$last_ver_dir"
	last_ver_file="$last_ver_dir/last-version"
	if [ "$(cat "$last_ver_file" 2>/dev/null || true)" = "$last_ver_value" ]; then
		return 0
	fi
	last_ver_tmp="$last_ver_file.new.$$"
	if printf '%s\n' "$last_ver_value" > "$last_ver_tmp" 2>/dev/null; then
		chmod 0600 "$last_ver_tmp" 2>/dev/null || true
		mv "$last_ver_tmp" "$last_ver_file" 2>/dev/null || rm -f "$last_ver_tmp"
	fi
}

validate_version_spec "$DEFAULT_TAILSCALE_VERSION"
[ "$ACTION" != "update" ] || validate_version_spec "$REQUESTED_VERSION"

if [ -e "$INIT_SCRIPT" ] && ! grep -q "$MANAGED_MARKER" "$INIT_SCRIPT" 2>/dev/null; then
	if [ "$ADOPT_LEGACY" = "1" ]; then
		IS_ADOPTION=1
	else
		die "$INIT_SCRIPT belongs to another installation; rerun with --adopt-legacy to perform a state-preserving handover"
	fi
elif [ "$ADOPT_LEGACY" = "1" ]; then
	die "--adopt-legacy requires a foreign $INIT_SCRIPT; no adoptable legacy service was found"
fi

if [ "$IS_ADOPTION" = "1" ] && [ -f "$UCI_CONFIG" ]; then
	die "$UCI_CONFIG already exists beside a foreign init script; resolve this partial installation before adoption"
fi

CURRENT_VERSION=""
CURRENT_PINNED=""
MIGRATED_FROM_PIN=""
SEED_LAST_VERSION=""
VERSION_PINNED="0"

if [ "$ACTION" = "update" ]; then
	[ -f "$UCI_CONFIG" ] && [ -f "$INIT_SCRIPT" ] ||
		die "no managed RAM installation found; run this script without --update first"
	CURRENT_VERSION="$(uci -q get tailscale-ram.main.version || true)"
	CURRENT_PINNED="$(uci -q get tailscale-ram.main.pinned || true)"
	[ -n "$CURRENT_VERSION" ] || die "the existing Tailscale version setting is missing"
	validate_version_spec "$CURRENT_VERSION"
	TAILSCALE_VERSION="$REQUESTED_VERSION"
	if [ "$TAILSCALE_VERSION" = "latest" ]; then
		VERSION_PINNED="0"
		[ "$CURRENT_VERSION" = "latest" ] || SEED_LAST_VERSION="$CURRENT_VERSION"
	else
		VERSION_PINNED="1"
	fi
elif [ -f "$UCI_CONFIG" ]; then
	CURRENT_VERSION="$(uci -q get tailscale-ram.main.version || true)"
	CURRENT_PINNED="$(uci -q get tailscale-ram.main.pinned || true)"
	if [ -z "$CURRENT_VERSION" ]; then
		TAILSCALE_VERSION="latest"
		VERSION_PINNED="0"
	else
		validate_version_spec "$CURRENT_VERSION"
		if [ "$CURRENT_VERSION" = "latest" ]; then
			TAILSCALE_VERSION="latest"
			VERSION_PINNED="0"
		elif [ "$CURRENT_PINNED" = "1" ]; then
			TAILSCALE_VERSION="$CURRENT_VERSION"
			VERSION_PINNED="1"
		else
			# Migrate configs written by older installer revisions that
			# hardcoded an exact default version instead of tracking latest.
			MIGRATED_FROM_PIN="$CURRENT_VERSION"
			SEED_LAST_VERSION="$CURRENT_VERSION"
			TAILSCALE_VERSION="latest"
			VERSION_PINNED="0"
		fi
	fi
else
	TAILSCALE_VERSION="$DEFAULT_TAILSCALE_VERSION"
	if [ "$TAILSCALE_VERSION" = "latest" ]; then
		VERSION_PINNED="0"
	else
		VERSION_PINNED="1"
	fi
fi

WANT_UDP_GRO="$ENABLE_UDP_GRO"
if [ "$(uci -q get tailscale-ram.main.udp_gro || true)" = "1" ]; then
	WANT_UDP_GRO=1
fi

if [ "$ENABLE_UDP_GRO" = "1" ]; then
	KERNEL_MAJOR="$(uname -r | awk -F. '{ print $1 }')"
	KERNEL_MINOR="$(uname -r | awk -F. '{ print $2 }')"
	case "$KERNEL_MAJOR:$KERNEL_MINOR" in
		*[!0-9:]* | :* | *:)
			die "could not parse the running kernel version: $(uname -r)"
			;;
	esac
	if [ "$KERNEL_MAJOR" -lt 6 ] ||
	   { [ "$KERNEL_MAJOR" -eq 6 ] && [ "$KERNEL_MINOR" -lt 2 ]; }; then
		die "--enable-udp-gro requires Linux 6.2 or later; this router runs $(uname -r)"
	fi
fi

# Install only capabilities absent from the current image. Package names are
# shared by OpenWrt's opkg and apk repositories.
PACKAGES_TO_INSTALL=""
[ -s /etc/ssl/certs/ca-certificates.crt ] || append_package ca-bundle
[ -c /dev/net/tun ] || append_package kmod-tun
command -v wget >/dev/null 2>&1 || append_package uclient-fetch
command -v tar >/dev/null 2>&1 || append_package tar
command -v gzip >/dev/null 2>&1 || append_package gzip
command -v sha256sum >/dev/null 2>&1 || append_package coreutils-sha256sum
if [ "$WANT_UDP_GRO" = "1" ] && ! command -v ethtool >/dev/null 2>&1; then
	append_package ethtool
fi
install_packages

for command_name in wget tar gzip sha256sum awk sed uci; do
	command -v "$command_name" >/dev/null 2>&1 ||
		die "missing required command after package setup: $command_name"
done

[ -c /dev/net/tun ] || die "/dev/net/tun is absent after installing kmod-tun; load the module and retry"
[ "$WANT_UDP_GRO" != "1" ] || command -v ethtool >/dev/null 2>&1 ||
	die "UDP GRO was requested but ethtool is unavailable after package setup"

MANAGED_STATE_FILE="/etc/config/tailscaled.state"
MANAGED_STATE_DIR="/etc/tailscale"
MANAGED_PORT="41641"
INIT_OUTPUT="$INIT_SCRIPT"

if [ "$IS_ADOPTION" != "1" ] && [ -f "$UCI_CONFIG" ]; then
	configured_state_file="$(uci -q get tailscale-ram.main.state_file || true)"
	configured_state_dir="$(uci -q get tailscale-ram.main.state_dir || true)"
	configured_port="$(uci -q get tailscale-ram.main.port || true)"
	[ -z "$configured_state_file" ] || MANAGED_STATE_FILE="$configured_state_file"
	[ -z "$configured_state_dir" ] || MANAGED_STATE_DIR="$configured_state_dir"
	[ -z "$configured_port" ] || MANAGED_PORT="$configured_port"
fi

parse_cmdline_arg() {
	arg_name="$1"
	arg_file="${2:-$LEGACY_CMDLINE_FILE}"
	awk -v wanted="$arg_name" '
		previous == wanted { print; exit }
		index($0, wanted "=") == 1 {
			print substr($0, length(wanted) + 2)
			exit
		}
		{ previous = $0 }
	' "$arg_file"
}

validate_adoption_path() {
	path_name="$1"
	path_value="$2"
	case "$path_value" in
		/*) ;;
		*) die "legacy $path_name is not an absolute filesystem path: $path_value" ;;
	esac
	case "$path_value" in
		*[!A-Za-z0-9_./+-]*)
			die "legacy $path_name contains unsupported characters: $path_value"
			;;
	esac
}

process_owns_unix_socket() {
	owner_pid="$1"
	socket_path="$2"

	[ -r /proc/net/unix ] || return 1
	socket_inodes="$(awk -v wanted_path="$socket_path" '
		NF >= 8 && $NF == wanted_path { print $(NF - 1) }
	' /proc/net/unix)"
	[ -n "$socket_inodes" ] || return 1

	for fd_path in /proc/"$owner_pid"/fd/*; do
		[ -L "$fd_path" ] || continue
		fd_target="$(readlink "$fd_path" 2>/dev/null || true)"
		for socket_inode in $socket_inodes; do
			[ "$fd_target" = "socket:[$socket_inode]" ] && return 0
		done
	done
	return 1
}

append_probe_cli_candidate() {
	probe_candidate="$1"
	[ -x "$probe_candidate" ] || return 0
	case " $PROBE_CLI_CANDIDATES " in
		*" $probe_candidate "*) ;;
		*) PROBE_CLI_CANDIDATES="${PROBE_CLI_CANDIDATES:+$PROBE_CLI_CANDIDATES }$probe_candidate" ;;
	esac
}

probe_tailscale_socket() {
	probe_socket="$1"
	probe_daemon_exe="${2:-}"
	PROBE_CLI=""
	PROBE_IP4=""
	PROBE_IP6=""
	PROBE_CLI_CANDIDATES=""
	PROBE_MULTICALL_DIR=""

	# Legacy OpenWrt installers have placed the CLI in each of these locations.
	# Prefer PATH, but do not assume that /usr/sbin is present in a non-login
	# procd environment. Keep the candidate list unique.
	probe_path_cli="$(command -v tailscale 2>/dev/null || true)"
	[ -z "$probe_path_cli" ] || append_probe_cli_candidate "$probe_path_cli"
	for probe_cli_path in \
		/tmp/tailscale \
		/usr/bin/tailscale /usr/sbin/tailscale \
		/usr/local/bin/tailscale /usr/local/sbin/tailscale; do
		append_probe_cli_candidate "$probe_cli_path"
	done

	# Some small OpenWrt builds compile tailscaled with ts_include_cli and expose
	# both modes from one executable. Test that capability through argv[0]
	# without assuming that every tailscaled binary is a multicall build.
	if [ -n "$probe_daemon_exe" ] && [ -x "$probe_daemon_exe" ]; then
		PROBE_MULTICALL_DIR="/tmp/tailscale-ram-cli-probe.$$"
		if mkdir -p "$PROBE_MULTICALL_DIR" 2>/dev/null &&
		   ln -sf "$probe_daemon_exe" "$PROBE_MULTICALL_DIR/tailscale" 2>/dev/null; then
			append_probe_cli_candidate "$PROBE_MULTICALL_DIR/tailscale"
		fi
	fi

	for probe_cli in $PROBE_CLI_CANDIDATES; do
		probe_ip4="$($probe_cli --socket="$probe_socket" ip -4 2>/dev/null | sed -n '1p' || true)"
		[ -n "$probe_ip4" ] || continue
		if $probe_cli --socket="$probe_socket" status >/dev/null 2>&1; then
			PROBE_CLI="$probe_cli"
			PROBE_IP4="$probe_ip4"
			PROBE_IP6="$($probe_cli --socket="$probe_socket" ip -6 2>/dev/null | sed -n '1p' || true)"
			[ -z "$PROBE_MULTICALL_DIR" ] || rm -rf "$PROBE_MULTICALL_DIR"
			return 0
		fi
	done
	[ -z "$PROBE_MULTICALL_DIR" ] || rm -rf "$PROBE_MULTICALL_DIR"
	return 1
}

process_role_from_cmdline() {
	role_cmdline_file="$1"
	role_second="$(sed -n '2p' "$role_cmdline_file" 2>/dev/null || true)"
	role_third="$(sed -n '3p' "$role_cmdline_file" 2>/dev/null || true)"
	if [ "$role_second" = "be-child" ]; then
		printf 'be-child%s\n' "${role_third:+:$role_third}"
	else
		printf '%s\n' daemon
	fi
}

print_legacy_process_inventory() {
	echo "Detected active tailscaled processes:" >&2
	for inventory_pid in $ACTIVE_LEGACY_PIDS; do
		inventory_state="$(awk '/^State:/ { print $2; exit }' "/proc/$inventory_pid/status" 2>/dev/null || true)"
		inventory_exe="$(readlink "/proc/$inventory_pid/exe" 2>/dev/null || true)"
		inventory_cmdline="$(tr '\000' ' ' < "/proc/$inventory_pid/cmdline" 2>/dev/null || true)"
		inventory_file="/tmp/tailscale-ram-inventory.$$.${inventory_pid}"
		tr '\000' '\n' < "/proc/$inventory_pid/cmdline" > "$inventory_file" 2>/dev/null || :
		inventory_role="$(process_role_from_cmdline "$inventory_file")"
		inventory_socket="$(parse_cmdline_arg --socket "$inventory_file" 2>/dev/null || true)"
		rm -f "$inventory_file"
		inventory_socket="${inventory_socket:-/var/run/tailscale/tailscaled.sock}"
		inventory_owner="no"
		process_owns_unix_socket "$inventory_pid" "$inventory_socket" && inventory_owner="yes"
		printf '  PID=%s state=%s role=%s socket-owner=%s socket=%s exe=%s\n' \
			"$inventory_pid" "${inventory_state:-?}" "$inventory_role" "$inventory_owner" \
			"$inventory_socket" "${inventory_exe:-?}" >&2
		printf '    cmdline: %s\n' "${inventory_cmdline:-<empty>}" >&2
	done
}

if [ "$IS_ADOPTION" = "1" ]; then
	for adoption_command in pidof tr readlink cp date; do
		command -v "$adoption_command" >/dev/null 2>&1 ||
			die "--adopt-legacy requires '$adoption_command', which is missing"
	done

	LEGACY_PIDS="$(pidof tailscaled 2>/dev/null || true)"
	[ -n "$LEGACY_PIDS" ] ||
		die "the foreign init script exists, but no running tailscaled process was found"

	# pidof also reports Tailscale SSH/SFTP workers because tailscaled deliberately
	# re-executes itself as `tailscaled be-child ...` for those sessions. They are
	# not daemons and never own the LocalAPI listener. Ignore zombies, classify
	# be-child workers by their argv role, then identify the actual daemon by Unix
	# socket ownership. A second socket-owning daemon remains a hard stop: it could
	# represent another node/state store and must not be killed automatically.
	ACTIVE_LEGACY_PIDS=""
	for candidate_pid in $LEGACY_PIDS; do
		candidate_state="$(awk '/^State:/ { print $2; exit }' "/proc/$candidate_pid/status" 2>/dev/null || true)"
		case "$candidate_state" in
			"" | Z | X) continue ;;
		esac
		[ -r "/proc/$candidate_pid/cmdline" ] || continue
		ACTIVE_LEGACY_PIDS="${ACTIVE_LEGACY_PIDS:+$ACTIVE_LEGACY_PIDS }$candidate_pid"
	done
	[ -n "$ACTIVE_LEGACY_PIDS" ] ||
		die "tailscaled PIDs exist, but all are stale/zombie processes"

	DAEMON_LEGACY_PIDS=""
	SESSION_WORKER_PIDS=""
	for candidate_pid in $ACTIVE_LEGACY_PIDS; do
		candidate_cmdline_file="/tmp/tailscale-ram-role.$$.${candidate_pid}"
		tr '\000' '\n' < "/proc/$candidate_pid/cmdline" > "$candidate_cmdline_file"
		candidate_role="$(process_role_from_cmdline "$candidate_cmdline_file")"
		rm -f "$candidate_cmdline_file"
		case "$candidate_role" in
			be-child*)
				SESSION_WORKER_PIDS="${SESSION_WORKER_PIDS:+$SESSION_WORKER_PIDS }$candidate_pid"
				;;
			*)
				DAEMON_LEGACY_PIDS="${DAEMON_LEGACY_PIDS:+$DAEMON_LEGACY_PIDS }$candidate_pid"
				;;
		esac
	done
	[ -n "$DAEMON_LEGACY_PIDS" ] || {
		print_legacy_process_inventory
		die "only tailscaled be-child session workers were found; their parent daemon is absent"
	}

	SOCKET_OWNER_PIDS=""
	for candidate_pid in $DAEMON_LEGACY_PIDS; do
		candidate_cmdline_file="/tmp/tailscale-ram-candidate.$$.${candidate_pid}"
		tr '\000' '\n' < "/proc/$candidate_pid/cmdline" > "$candidate_cmdline_file"
		candidate_socket="$(parse_cmdline_arg --socket "$candidate_cmdline_file" 2>/dev/null || true)"
		rm -f "$candidate_cmdline_file"
		candidate_socket="${candidate_socket:-/var/run/tailscale/tailscaled.sock}"

		if process_owns_unix_socket "$candidate_pid" "$candidate_socket"; then
			SOCKET_OWNER_PIDS="${SOCKET_OWNER_PIDS:+$SOCKET_OWNER_PIDS }$candidate_pid"
		fi
	done

	OWNER_COUNT="$(printf '%s\n' "$SOCKET_OWNER_PIDS" | awk '{ print NF }')"
	ACTIVE_COUNT="$(printf '%s\n' "$ACTIVE_LEGACY_PIDS" | awk '{ print NF }')"

	if [ "$OWNER_COUNT" -ne 1 ]; then
		print_legacy_process_inventory
		if [ "$OWNER_COUNT" -gt 1 ]; then
			die "multiple tailscaled daemons own LocalAPI sockets; refusing to stop potentially independent nodes"
		fi
		die "no tailscaled daemon owns its declared LocalAPI socket"
	fi
	LEGACY_PID="$SOCKET_OWNER_PIDS"
	if [ "$ACTIVE_COUNT" -gt 1 ]; then
		echo "NOTICE: selected LocalAPI socket-owning tailscaled daemon PID $LEGACY_PID; be-child session workers and other non-owning processes are not independent daemons."
		print_legacy_process_inventory
	fi
	[ -r "/proc/$LEGACY_PID/cmdline" ] ||
		die "cannot inspect the running legacy tailscaled process"
	LEGACY_DAEMON_EXE="$(readlink "/proc/$LEGACY_PID/exe" 2>/dev/null || true)"
	case "$LEGACY_DAEMON_EXE" in
		*' (deleted)') LEGACY_DAEMON_EXE="${LEGACY_DAEMON_EXE% (deleted)}" ;;
	esac
	[ -n "$LEGACY_DAEMON_EXE" ] ||
		die "could not resolve the running legacy daemon executable"
	validate_adoption_path "daemon executable" "$LEGACY_DAEMON_EXE"

	LEGACY_CMDLINE_FILE="/tmp/tailscale-ram-legacy-cmdline.$$"
	tr '\000' '\n' < "/proc/$LEGACY_PID/cmdline" > "$LEGACY_CMDLINE_FILE"
	LEGACY_STATE_FILE="$(parse_cmdline_arg --state || true)"
	LEGACY_STATE_DIR="$(parse_cmdline_arg --statedir || true)"
	LEGACY_SOCKET="$(parse_cmdline_arg --socket || true)"
	LEGACY_PORT="$(parse_cmdline_arg --port || true)"
	rm -f "$LEGACY_CMDLINE_FILE"

	if [ -z "$LEGACY_STATE_FILE" ] && [ -s /etc/config/tailscaled.state ]; then
		LEGACY_STATE_FILE="/etc/config/tailscaled.state"
	fi
	[ -n "$LEGACY_STATE_FILE" ] ||
		die "could not determine the running daemon's state file; no identity was changed"
	case "$LEGACY_STATE_FILE" in
		mem:* | kube:* | arn:*)
			die "--adopt-legacy supports persistent filesystem state, not $LEGACY_STATE_FILE"
			;;
	esac
	validate_adoption_path "state file" "$LEGACY_STATE_FILE"
	[ -s "$LEGACY_STATE_FILE" ] ||
		die "legacy state file is missing or empty: $LEGACY_STATE_FILE"

	LEGACY_STATE_DIR="${LEGACY_STATE_DIR:-/etc/tailscale}"
	LEGACY_SOCKET="${LEGACY_SOCKET:-/var/run/tailscale/tailscaled.sock}"
	LEGACY_PORT="${LEGACY_PORT:-41641}"
	validate_adoption_path "state directory" "$LEGACY_STATE_DIR"
	validate_adoption_path "socket" "$LEGACY_SOCKET"
	case "$LEGACY_PORT" in
		"" | *[!0-9]*) die "legacy UDP port is invalid: $LEGACY_PORT" ;;
	esac
	[ "$LEGACY_PORT" -le 65535 ] || die "legacy UDP port is out of range: $LEGACY_PORT"

	if ! probe_tailscale_socket "$LEGACY_SOCKET" "$LEGACY_DAEMON_EXE"; then
		print_legacy_process_inventory
		die "the socket-owning legacy daemon could not be verified as logged in; checked CLI locations: ${PROBE_CLI_CANDIDATES:-<none>}"
	fi
	LEGACY_IP4="$PROBE_IP4"
	LEGACY_IP6="$PROBE_IP6"
	case "$LEGACY_IP4" in
		"" | *[!0-9.]*) die "legacy CLI returned an invalid IPv4 identity: $LEGACY_IP4" ;;
	esac
	case "$LEGACY_IP6" in
		*[!0-9A-Fa-f:]*) die "legacy CLI returned an invalid IPv6 identity: $LEGACY_IP6" ;;
	esac

	case "$LEGACY_STATE_FILE" in
		/etc/* | /overlay/* | /root/*)
			MANAGED_STATE_FILE="$LEGACY_STATE_FILE"
			;;
		*)
			# OpenWrt maps /var and /run into tmpfs. Normalize volatile or
			# otherwise unusual state into persistent configuration storage.
			MANAGED_STATE_FILE="/etc/config/tailscaled.state"
			;;
	esac
	case "$LEGACY_STATE_DIR" in
		/etc/* | /overlay/* | /root/*)
			MANAGED_STATE_DIR="$LEGACY_STATE_DIR"
			;;
		*) MANAGED_STATE_DIR="/etc/tailscale" ;;
	esac
	MANAGED_PORT="$LEGACY_PORT"

	ADOPTION_ID="$(date '+%Y%m%d-%H%M%S')-$$"
	ADOPTION_BACKUP="$LEGACY_BACKUP_ROOT/$ADOPTION_ID"
	ADOPTION_RUNTIME="/tmp/tailscale-ram/legacy-$ADOPTION_ID"
	ADOPTION_CANDIDATE="/tmp/tailscale-ram/candidate-$ADOPTION_ID"
	mkdir -p "$ADOPTION_BACKUP" "$ADOPTION_RUNTIME"
	chmod 0700 "$LEGACY_BACKUP_ROOT" "$ADOPTION_BACKUP" "$ADOPTION_RUNTIME"
	cp -p "$INIT_SCRIPT" "$ADOPTION_BACKUP/tailscale.init.legacy"
	cp -p "$LEGACY_STATE_FILE" "$ADOPTION_BACKUP/tailscaled.state.initial"
	chmod 0600 "$ADOPTION_BACKUP/tailscaled.state.initial"
	if [ -f /etc/sysupgrade.conf ]; then
		cp -p /etc/sysupgrade.conf "$ADOPTION_BACKUP/sysupgrade.conf.legacy"
	else
		: > "$ADOPTION_BACKUP/sysupgrade.conf.absent"
	fi
	if [ -f /etc/crontabs/root ]; then
		cp -p /etc/crontabs/root "$ADOPTION_BACKUP/crontab.root.legacy"
	else
		: > "$ADOPTION_BACKUP/crontab.root.absent"
	fi

	LEGACY_WAS_ENABLED=0
	for legacy_rc_link in /etc/rc.d/S*tailscale; do
		[ -L "$legacy_rc_link" ] || continue
		LEGACY_WAS_ENABLED=1
		break
	done

	INIT_OUTPUT="$ADOPTION_BACKUP/tailscale.init.new"
	RUN_DEFAULT_UP=0
	echo "Adopting logged-in legacy node at $LEGACY_IP4 using $LEGACY_STATE_FILE"
fi

for link_spec in "/usr/bin/tailscale:/tmp/tailscale" "/usr/bin/tailscaled:/tmp/tailscaled"; do
	link_path="${link_spec%%:*}"
	link_target="${link_spec#*:}"
	if [ -e "$link_path" ] || [ -L "$link_path" ]; then
		[ "$IS_ADOPTION" = "1" ] ||
			{ [ -L "$link_path" ] && [ "$(readlink "$link_path")" = "$link_target" ]; } ||
			die "$link_path is not the expected RAM-runtime symlink; move it aside first"
	fi
done

mkdir -p /usr/libexec /etc/tailscale /etc/hotplug.d/iface
chmod 0700 /etc/tailscale

if [ -f /etc/config/tailscaled.state ] && [ ! -f /etc/config/tailscaled.state.pre-ram ]; then
	cp -p /etc/config/tailscaled.state /etc/config/tailscaled.state.pre-ram
	chmod 0600 /etc/config/tailscaled.state.pre-ram
	echo "Backed up the existing node identity to /etc/config/tailscaled.state.pre-ram"
fi

if [ ! -f "$UCI_CONFIG" ]; then
	cat > "$UCI_CONFIG" <<EOF
config tailscale 'main'
	option version '$TAILSCALE_VERSION'
	option pinned '$VERSION_PINNED'
	option port '$MANAGED_PORT'
	option state_file '$MANAGED_STATE_FILE'
	option state_dir '$MANAGED_STATE_DIR'
	option passwall_compat '1'
	option udp_gro '0'
	option default_up_done '$IS_ADOPTION'
EOF
	chmod 0600 "$UCI_CONFIG"
fi

if [ "$ENABLE_UDP_GRO" = "1" ]; then
	uci -q set tailscale-ram.main.udp_gro='1'
	uci -q commit tailscale-ram
fi

if [ "$(uci -q get tailscale-ram.main.default_up_done || true)" = "0" ]; then
	RUN_DEFAULT_UP=1
fi

cat > "$FETCHER" <<'EOF'
#!/bin/sh
# tailscale-ram-managed
# Resolve (when 'latest'), verify, and atomically install an official stable
# Tailscale release from pkgs.tailscale.com into /tmp.

set -eu

log() {
	logger -t tailscale-ram "$*"
	echo "tailscale-ram: $*"
}

[ "$#" -ge 1 ] || {
	log "missing version argument"
	exit 1
}

REQUESTED_VERSION="$1"
DEST_DIR="${2:-/tmp}"
WORK_ROOT="/tmp/tailscale-ram"
TMP_WORK="$WORK_ROOT/work.$$"
MANIFEST_FILE="$TMP_WORK/stable-manifest"
ARCHIVE="$TMP_WORK/tailscale.tgz"
CHECKSUM_FILE="$TMP_WORK/tailscale.tgz.sha256"
STAGE="$TMP_WORK/stage"
STABLE_BASE_URL="https://pkgs.tailscale.com/stable"
if [ "$DEST_DIR" = "/tmp" ]; then
	VERSION_STAMP="$WORK_ROOT/installed-version"
else
	case "$DEST_DIR" in
		/tmp/tailscale-ram/candidate-*) ;;
		*) echo "tailscale-ram: refused unsafe fetch destination: $DEST_DIR" >&2; exit 1 ;;
	esac
	VERSION_STAMP="$DEST_DIR/installed-version"
fi
CLI_BIN="$DEST_DIR/tailscale"
DAEMON_BIN="$DEST_DIR/tailscaled"

is_valid_version() {
	v="$1"
	case "$v" in
		"" | *[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	[ "$(printf '%s\n' "$v" | awk -F. 'NF == 3 { print "yes" }')" = "yes" ]
}

if [ "$REQUESTED_VERSION" != "latest" ] && ! is_valid_version "$REQUESTED_VERSION"; then
	log "invalid requested version: $REQUESTED_VERSION"
	exit 1
fi

IS_GNU_WGET=0
if wget --version 2>/dev/null | sed -n '1p' | grep -q 'GNU Wget'; then
	IS_GNU_WGET=1
fi

download_file() {
	dl_timeout="$1"
	dl_url="$2"
	dl_dest="$3"
	if [ "$IS_GNU_WGET" = "1" ]; then
		wget -q --tries=1 -T "$dl_timeout" -O "$dl_dest" "$dl_url"
	else
		wget -q -T "$dl_timeout" -O "$dl_dest" "$dl_url"
	fi
}

extract_tarball_version() {
	awk -v arch="$2" '
		{
			pattern = "tailscale_[0-9]+\\.[0-9]+\\.[0-9]+_" arch "\\.tgz"
			if (match($0, pattern)) {
				s = substr($0, RSTART, RLENGTH)
				sub(/^tailscale_/, "", s)
				sub("_" arch "\\.tgz$", "", s)
				print s
				exit
			}
		}
	' "$1"
}

extract_json_field_version() {
	awk -v field="$2" '
		{
			pattern = "\"" field "\"[ \t\r\n]*:[ \t\r\n]*\"[0-9]+\\.[0-9]+\\.[0-9]+\""
			if (match($0, pattern)) {
				s = substr($0, RSTART, RLENGTH)
				sub(/^.*:[ \t\r\n]*"/, "", s)
				sub(/"$/, "", s)
				print s
				exit
			}
		}
	' "$1"
}

resolve_latest_version() {
	target_arch="$1"
	resolved=""
	got_response=0

	rm -f "$MANIFEST_FILE"
	if download_file 30 "${STABLE_BASE_URL}/?mode=json&os=linux" "$MANIFEST_FILE" &&
	   [ -s "$MANIFEST_FILE" ]; then
		got_response=1
		resolved="$(extract_tarball_version "$MANIFEST_FILE" "$target_arch" || true)"
		if ! is_valid_version "$resolved"; then
			resolved="$(extract_json_field_version "$MANIFEST_FILE" "TarballsVersion" || true)"
		fi
	fi

	if ! is_valid_version "$resolved"; then
		rm -f "$MANIFEST_FILE"
		if download_file 30 "${STABLE_BASE_URL}/" "$MANIFEST_FILE" &&
		   [ -s "$MANIFEST_FILE" ]; then
			got_response=1
			resolved="$(extract_tarball_version "$MANIFEST_FILE" "$target_arch" || true)"
		fi
	fi

	rm -f "$MANIFEST_FILE"
	if is_valid_version "$resolved"; then
		printf '%s\n' "$resolved"
		return 0
	fi
	[ "$got_response" = "1" ] && return 2
	return 1
}

detect_arch() {
	case "$(uname -m)" in
		x86_64) echo amd64 ;;
		i386 | i486 | i586 | i686) echo 386 ;;
		aarch64) echo arm64 ;;
		armv5* | armv6* | armv7* | armv8l) echo arm ;;
		geode) echo geode ;;
		riscv64) echo riscv64 ;;
		mipsel | mipsle) echo mipsle ;;
		mips64el | mips64le) echo mips64le ;;
		mips | mips64)
			elf_data="$(hexdump -s 5 -n 1 -e '1/1 "%u"' /bin/busybox 2>/dev/null || true)"
			case "$(uname -m):$elf_data" in
				mips:1) echo mipsle ;;
				mips:2) echo mips ;;
				mips64:1) echo mips64le ;;
				mips64:2) echo mips64 ;;
				*) return 1 ;;
			esac
			;;
		*) return 1 ;;
	esac
}

safe_clear_downloads() {
	rm -f "$VERSION_STAMP.new.$$"
	[ ! -d "$TMP_WORK" ] || rm -rf "$TMP_WORK"
}

ARCH="$(detect_arch)" || {
	log "unsupported or undetectable architecture: $(uname -m)"
	exit 1
}

trap safe_clear_downloads EXIT INT TERM

if [ "$REQUESTED_VERSION" = "latest" ]; then
	mkdir -p "$TMP_WORK"
	set +e
	VERSION="$(resolve_latest_version "$ARCH")"
	RESOLVE_RC=$?
	set -e
	if [ "$RESOLVE_RC" -ne 0 ]; then
		log "failed to resolve latest official stable version for ${ARCH} from pkgs.tailscale.com"
		exit "$RESOLVE_RC"
	fi
else
	VERSION="$REQUESTED_VERSION"
fi

if [ -x "$CLI_BIN" ] && [ -x "$DAEMON_BIN" ] &&
   [ "$(cat "$VERSION_STAMP" 2>/dev/null || true)" = "${VERSION}:${ARCH}" ]; then
	exit 0
fi

BASE_URL="${STABLE_BASE_URL}/tailscale_${VERSION}_${ARCH}.tgz"
PACKAGE_DIR="$STAGE/tailscale_${VERSION}_${ARCH}"

safe_clear_downloads
mkdir -p "$STAGE" "$DEST_DIR"

if [ "$REQUESTED_VERSION" = "latest" ]; then
	log "downloading latest official Tailscale ${VERSION} for ${ARCH}"
else
	log "downloading official Tailscale ${VERSION} for ${ARCH}"
fi
if ! download_file 60 "$BASE_URL" "$ARCHIVE" || [ ! -s "$ARCHIVE" ]; then
	log "failed to download ${BASE_URL}"
	[ "$REQUESTED_VERSION" = "latest" ] && exit 2
	exit 1
fi
if ! download_file 30 "${BASE_URL}.sha256" "$CHECKSUM_FILE" || [ ! -s "$CHECKSUM_FILE" ]; then
	log "failed to download ${BASE_URL}.sha256"
	[ "$REQUESTED_VERSION" = "latest" ] && exit 2
	exit 1
fi

EXPECTED="$(awk 'NR == 1 { sub(/\r$/, "", $1); print tolower($1) }' "$CHECKSUM_FILE")"
ACTUAL="$(sha256sum "$ARCHIVE" | awk '{ print tolower($1) }')"
[ -n "$EXPECTED" ] && [ "${#EXPECTED}" -eq 64 ] && [ "$ACTUAL" = "$EXPECTED" ] || {
	log "SHA-256 verification failed for Tailscale ${VERSION} (${ARCH})"
	exit 2
}

if ! tar -xzf "$ARCHIVE" -C "$STAGE"; then
	log "failed to extract official archive for Tailscale ${VERSION} (${ARCH})"
	exit 2
fi
[ -x "$PACKAGE_DIR/tailscale" ] && [ -x "$PACKAGE_DIR/tailscaled" ] || {
	log "official archive did not contain the expected binaries"
	exit 2
}

REPORTED_VERSION="$("$PACKAGE_DIR/tailscale" version 2>/dev/null | sed -n '1p')"
[ "$REPORTED_VERSION" = "$VERSION" ] || {
	log "binary reports version '$REPORTED_VERSION', expected '$VERSION'"
	exit 2
}

# All paths are on tmpfs, so each rename is atomic. A currently running old
# daemon keeps its old executable inode until the subsequent service restart.
chmod 0755 "$PACKAGE_DIR/tailscale" "$PACKAGE_DIR/tailscaled"
mv "$PACKAGE_DIR/tailscale" "$CLI_BIN"
mv "$PACKAGE_DIR/tailscaled" "$DAEMON_BIN"
printf '%s\n' "${VERSION}:${ARCH}" > "$VERSION_STAMP.new.$$"
mv "$VERSION_STAMP.new.$$" "$VERSION_STAMP"
safe_clear_downloads
trap - EXIT INT TERM
log "verified official Tailscale ${VERSION} installed in ${DEST_DIR}"
EOF

cat > "$GRO_HELPER" <<'EOF'
#!/bin/sh
# tailscale-ram-managed
# Apply Tailscale's Linux UDP forwarding offloads to the active IPv4/IPv6 egress
# device(s) and their underlying lower physical/VLAN device(s) (e.g. pppoe-wan
# and its backing Ethernet port).

set -u

SYSFS_NET="/sys/class/net"
TARGET_DEVS=""
PENDING_DEVS=""
CHANGED_DEVS=""
ALREADY_DEVS=""
UNSUPPORTED_DEVS=""
FAILED_DEVS=""
SAW_TAILSCALE_ROUTE=0
UBUS_IFACE_DUMP=""

log() {
	logger -t tailscale-ram "$*"
	echo "tailscale-ram: $*"
}

[ "$(uci -q get tailscale-ram.main.udp_gro 2>/dev/null || true)" = "1" ] || exit 0

command -v ethtool >/dev/null 2>&1 || {
	log "UDP GRO is enabled in configuration, but ethtool is not installed"
	exit 1
}

command -v ip >/dev/null 2>&1 || {
	log "UDP GRO is enabled in configuration, but ip is not installed"
	exit 1
}

is_safe_dev_name() {
	case "$1" in
		"" | *[!A-Za-z0-9_.:+-]* | .* | *..* | lo | tailscale | tailscale[0-9]*)
			return 1
			;;
	esac
	return 0
}

add_target_dev() {
	cand="${1%%@*}"
	is_safe_dev_name "$cand" || return 1
	[ -d "$SYSFS_NET/$cand" ] || return 1
	case " $TARGET_DEVS " in
		*" $cand "*) return 0 ;;
	esac
	TARGET_DEVS="${TARGET_DEVS:+$TARGET_DEVS }$cand"
	PENDING_DEVS="${PENDING_DEVS:+$PENDING_DEVS }$cand"
	return 0
}

add_lower_dev() {
	cand="${1%%@*}"
	parent_is_bridge="${2:-0}"
	is_safe_dev_name "$cand" || return 0
	[ -d "$SYSFS_NET/$cand" ] || return 0
	if [ "$parent_is_bridge" = "1" ]; then
		# When the default route traverses a bridge (e.g. bypass router on
		# br-lan), skip wireless AP links and virtual container veth peers.
		[ ! -d "$SYSFS_NET/$cand/wireless" ] && [ ! -d "$SYSFS_NET/$cand/phy80211" ] || return 0
		if grep -qx 'DEVTYPE=veth' "$SYSFS_NET/$cand/uevent" 2>/dev/null; then
			return 0
		fi
		case "$cand" in
			veth* | docker* | virbr*) return 0 ;;
		esac
	fi
	add_target_dev "$cand" || true
}

extract_route_devs() {
	awk '
		$1 == "unreachable" || $1 == "blackhole" || $1 == "prohibit" || $1 == "throw" || $1 == "local" { next }
		{
			for (i = 1; i <= NF; i++) {
				if ($i == "dev" && (i + 1) <= NF) {
					print $(i + 1)
				}
			}
		}
	'
}

find_egress_devices_family() {
	family="$1"
	probe_ip="$2"
	found_any=0

	route_out="$(ip "-$family" route get "$probe_ip" 2>/dev/null || true)"
	for raw_dev in $(printf '%s\n' "$route_out" | extract_route_devs); do
		cand="${raw_dev%%@*}"
		case "$cand" in
			tailscale | tailscale[0-9]*)
				SAW_TAILSCALE_ROUTE=1
				continue
				;;
		esac
		if add_target_dev "$cand"; then
			found_any=1
		fi
	done

	if [ "$found_any" = "0" ]; then
		route_out="$(ip "-$family" route show table main default 2>/dev/null || true)"
		if [ -z "$route_out" ]; then
			route_out="$(ip "-$family" route show default 2>/dev/null || true)"
		fi
		for raw_dev in $(printf '%s\n' "$route_out" | extract_route_devs); do
			cand="${raw_dev%%@*}"
			case "$cand" in
				tailscale | tailscale[0-9]*)
					SAW_TAILSCALE_ROUTE=1
					continue
					;;
			esac
			add_target_dev "$cand" || true
		done
	fi
}

find_ubus_backing_devs() {
	[ -n "$UBUS_IFACE_DUMP" ] || return 0
	printf '%s\n' "$UBUS_IFACE_DUMP" | awk -v target="$1" '
		BEGIN { depth = 0; in_str = 0; esc = 0; cur_l3 = ""; cur_dev = ""; cur_up = "" }
		{
			line = $0
			d_before = depth
			n = length(line)
			for (i = 1; i <= n; i++) {
				c = substr(line, i, 1)
				if (esc) { esc = 0; continue }
				if (c == "\\") { if (in_str) esc = 1; continue }
				if (c == "\"") { in_str = !in_str; continue }
				if (!in_str) {
					if (c == "{") {
						depth++
						if (depth == 2) { cur_l3 = ""; cur_dev = ""; cur_up = "" }
					} else if (c == "}") {
						if (depth == 2 && cur_l3 == target && cur_dev != "" && cur_dev != target && cur_up != "false") {
							print cur_dev
						}
						depth--
					}
				}
			}
			if (d_before == 2 && depth == 2) {
				if (match(line, /^[ \t]*"l3_device"[ \t]*:[ \t]*"[^"]+"/)) {
					s = substr(line, RSTART, RLENGTH)
					sub(/^.*:[ \t]*"/, "", s)
					sub(/"$/, "", s)
					cur_l3 = s
				} else if (match(line, /^[ \t]*"device"[ \t]*:[ \t]*"[^"]+"/)) {
					s = substr(line, RSTART, RLENGTH)
					sub(/^.*:[ \t]*"/, "", s)
					sub(/"$/, "", s)
					cur_dev = s
				} else if (match(line, /^[ \t]*"up"[ \t]*:[ \t]*(true|false)/)) {
					s = substr(line, RSTART, RLENGTH)
					sub(/^.*:[ \t]*/, "", s)
					cur_up = s
				}
			}
		}
	'
}

resolve_uci_iface_devs() {
	cur_iface="$1"
	hops=0
	while [ -n "$cur_iface" ] && [ "$hops" -lt 4 ]; do
		case "$cur_iface" in
			*[!A-Za-z0-9_]*) return 0 ;;
		esac
		hops=$((hops + 1))
		val="$(uci -q get "network.${cur_iface}.device" 2>/dev/null || true)"
		if [ -z "$val" ]; then
			val="$(uci -q get "network.${cur_iface}.ifname" 2>/dev/null || true)"
		fi
		[ -n "$val" ] || return 0
		next_iface=""
		for token in $val; do
			case "$token" in
				@*) next_iface="${token#@}" ;;
				*) printf '%s\n' "$token" ;;
			esac
		done
		cur_iface="$next_iface"
	done
}

find_uci_backing_devs() {
	dev_name="$1"
	case "$dev_name" in
		pppoe-*) resolve_uci_iface_devs "${dev_name#pppoe-}" ;;
		ppp-*)   resolve_uci_iface_devs "${dev_name#ppp-}" ;;
		pptp-*)  resolve_uci_iface_devs "${dev_name#pptp-}" ;;
		l2tp-*)  resolve_uci_iface_devs "${dev_name#l2tp-}" ;;
		3g-*)    resolve_uci_iface_devs "${dev_name#3g-}" ;;
	esac
	if [ -n "${INTERFACE:-}" ] && [ "${DEVICE:-}" = "$dev_name" ]; then
		resolve_uci_iface_devs "$INTERFACE"
	fi
}

expand_lower_devices() {
	if command -v ubus >/dev/null 2>&1; then
		UBUS_IFACE_DUMP="$(ubus call network.interface dump 2>/dev/null || true)"
	fi

	depth_guard=0
	while [ -n "$PENDING_DEVS" ] && [ "$depth_guard" -lt 32 ]; do
		depth_guard=$((depth_guard + 1))
		current_batch="$PENDING_DEVS"
		PENDING_DEVS=""
		for dev in $current_batch; do
			is_bridge=0
			[ -d "$SYSFS_NET/$dev/bridge" ] && is_bridge=1

			# 1. OpenWrt netifd backing device (PPPoE including custom pppname, L2TP, PPTP, etc.)
			for lower_dev in $(find_ubus_backing_devs "$dev"); do
				add_lower_dev "$lower_dev" "$is_bridge"
			done

			# 2. UCI fallback for PPP/tunnel interfaces and the current hotplug interface
			for lower_dev in $(find_uci_backing_devs "$dev"); do
				add_lower_dev "$lower_dev" "$is_bridge"
			done

			# 3. Kernel sysfs lower_* links (VLAN, QinQ, macvlan, DSA slave->conduit, bond, bridge)
			found_sysfs_lower=0
			for lower_link in "$SYSFS_NET/$dev"/lower_*; do
				[ -e "$lower_link" ] || [ -L "$lower_link" ] || continue
				found_sysfs_lower=1
				lower_target="$(readlink "$lower_link" 2>/dev/null || true)"
				if [ -n "$lower_target" ]; then
					lower_name="${lower_target##*/}"
				else
					lower_name="${lower_link##*/lower_}"
				fi
				add_lower_dev "$lower_name" "$is_bridge"
			done

			# 4. Kernel sysfs iflink fallback when lower_* is absent
			if [ "$found_sysfs_lower" = "0" ] &&
			   [ -r "$SYSFS_NET/$dev/ifindex" ] && [ -r "$SYSFS_NET/$dev/iflink" ] &&
			   ! grep -qx 'DEVTYPE=veth' "$SYSFS_NET/$dev/uevent" 2>/dev/null; then
				dev_idx="$(sed -n '1p' "$SYSFS_NET/$dev/ifindex" 2>/dev/null || true)"
				dev_link="$(sed -n '1p' "$SYSFS_NET/$dev/iflink" 2>/dev/null || true)"
				case "$dev_idx:$dev_link" in
					"" | *[!0-9:]* | :* | *:) ;;
					*)
						if [ "$dev_link" != "$dev_idx" ]; then
							for peer_dir in "$SYSFS_NET"/*; do
								[ -r "$peer_dir/ifindex" ] || continue
								peer_idx="$(sed -n '1p' "$peer_dir/ifindex" 2>/dev/null || true)"
								if [ "$peer_idx" = "$dev_link" ]; then
									add_lower_dev "${peer_dir##*/}" "$is_bridge"
									break
								fi
							done
						fi
						;;
				esac
			fi
		done
	done
}

feature_state() {
	printf '%s\n' "$1" | awk -v key="$2:" '$1 == key { print $2; exit }'
}

feature_is_fixed() {
	printf '%s\n' "$1" | awk -v key="$2:" '
		BEGIN { found = 0 }
		$1 == key {
			for (i = 3; i <= NF; i++) {
				if ($i == "[fixed]") { found = 1; break }
			}
			exit
		}
		END { exit !found }
	'
}

apply_gro_to_device() {
	netdev="$1"

	features="$(ethtool -k "$netdev" 2>/dev/null)" || {
		FAILED_DEVS="${FAILED_DEVS:+$FAILED_DEVS }$netdev"
		log "UDP GRO warning: could not read offload features on $netdev"
		return 1
	}

	fwd_state="$(feature_state "$features" rx-udp-gro-forwarding)"
	list_state="$(feature_state "$features" rx-gro-list)"

	if [ -z "$fwd_state" ]; then
		UNSUPPORTED_DEVS="${UNSUPPORTED_DEVS:+$UNSUPPORTED_DEVS }$netdev"
		return 2
	fi

	if [ "$fwd_state" = "on" ] && { [ "$list_state" = "off" ] || [ -z "$list_state" ]; }; then
		ALREADY_DEVS="${ALREADY_DEVS:+$ALREADY_DEVS }$netdev"
		return 3
	fi

	if [ "$fwd_state" != "on" ] && feature_is_fixed "$features" rx-udp-gro-forwarding; then
		UNSUPPORTED_DEVS="${UNSUPPORTED_DEVS:+$UNSUPPORTED_DEVS }$netdev"
		return 2
	fi

	if [ "$list_state" = "on" ] && feature_is_fixed "$features" rx-gro-list; then
		UNSUPPORTED_DEVS="${UNSUPPORTED_DEVS:+$UNSUPPORTED_DEVS }$netdev"
		return 2
	fi

	change_args=""
	[ "$fwd_state" = "on" ] || change_args="$change_args rx-udp-gro-forwarding on"
	[ "$list_state" != "on" ] || change_args="$change_args rx-gro-list off"

	# shellcheck disable=SC2086
	if ! ethtool_error="$(ethtool -K "$netdev" $change_args 2>&1)"; then
		ethtool_error="$(printf '%s\n' "$ethtool_error" | awk '{ printf "%s%s", (NR > 1 ? "; " : ""), $0 }')"
		UNSUPPORTED_DEVS="${UNSUPPORTED_DEVS:+$UNSUPPORTED_DEVS }$netdev"
		log "UDP GRO skipped on $netdev: $ethtool_error"
		return 2
	fi

	features="$(ethtool -k "$netdev" 2>/dev/null)" || features=""
	fwd_state="$(feature_state "$features" rx-udp-gro-forwarding)"
	list_state="$(feature_state "$features" rx-gro-list)"
	if [ "$fwd_state" != "on" ] || { [ -n "$list_state" ] && [ "$list_state" != "off" ]; }; then
		FAILED_DEVS="${FAILED_DEVS:+$FAILED_DEVS }$netdev"
		log "UDP GRO verification failed on $netdev (rx-udp-gro-forwarding=${fwd_state:-?}, rx-gro-list=${list_state:-?})"
		return 1
	fi

	CHANGED_DEVS="${CHANGED_DEVS:+$CHANGED_DEVS }$netdev"
	return 0
}

find_egress_devices_family 4 8.8.8.8
find_egress_devices_family 6 2001:4860:4860::8888

if [ -z "$TARGET_DEVS" ]; then
	if [ "$SAW_TAILSCALE_ROUTE" = "1" ]; then
		log "UDP GRO refused: active egress routes resolve only through Tailscale"
	else
		log "UDP GRO deferred: no IPv4 or IPv6 egress device is currently routable"
	fi
	exit 1
fi

expand_lower_devices

for target_dev in $TARGET_DEVS; do
	apply_gro_to_device "$target_dev" || true
done

if [ -n "$CHANGED_DEVS" ]; then
	summary="enabled UDP GRO forwarding (rx-udp-gro-forwarding=on, rx-gro-list=off) on: $CHANGED_DEVS"
	[ -z "$UNSUPPORTED_DEVS" ] || summary="$summary (unsupported/fixed: $UNSUPPORTED_DEVS)"
	[ -z "$FAILED_DEVS" ] || summary="$summary (failed: $FAILED_DEVS)"
	log "$summary"
	exit 0
fi

if [ -n "$ALREADY_DEVS" ]; then
	exit 0
fi

log "UDP GRO unsupported on all detected egress/lower devices: $TARGET_DEVS"
exit 1
EOF

cat > "$GRO_HOTPLUG" <<'EOF'
#!/bin/sh
# tailscale-ram-managed

[ "${INTERFACE:-}" = "loopback" ] && exit 0
[ "${DEVICE:-}" = "lo" ] && exit 0

case "${ACTION:-}" in
	ifup | ifupdate)
		/usr/libexec/tailscale-ram-udp-gro >/dev/null 2>&1 || true
		;;
esac
EOF

cat > "$RUNNER" <<'EOF'
#!/bin/sh
# tailscale-ram-managed

set -eu

VERSION="$1"
PORT="$2"
STATE_FILE="$3"
STATE_DIR="$4"
PASSWALL_COMPAT="$5"
UDP_GRO="$6"

WORK_ROOT="/tmp/tailscale-ram"
FETCHER="/usr/libexec/tailscale-ram-fetch"
GRO_HELPER="/usr/libexec/tailscale-ram-udp-gro"
CLI_BIN="/tmp/tailscale"
DAEMON_BIN="/tmp/tailscaled"
SOCKET="/var/run/tailscale/tailscaled.sock"
LAST_VERSION_FILE="$STATE_DIR/last-version"
DAEMON_PID=""
GUARD_PID=""
SLEEP_PID=""

log() {
	logger -t tailscale-ram "$*"
	echo "tailscale-ram: $*"
}

is_valid_version() {
	v="$1"
	case "$v" in
		"" | *[!0-9.]* | .* | *. | *..*) return 1 ;;
	esac
	[ "$(printf '%s\n' "$v" | awk -F. 'NF == 3 { print "yes" }')" = "yes" ]
}

record_last_version() {
	installed_ver="$1"
	is_valid_version "$installed_ver" || return 0
	current_recorded="$(sed -n '1p' "$LAST_VERSION_FILE" 2>/dev/null || true)"
	[ "$current_recorded" = "$installed_ver" ] && return 0
	tmp_ver_file="$LAST_VERSION_FILE.new.$$"
	if printf '%s\n' "$installed_ver" > "$tmp_ver_file" 2>/dev/null; then
		chmod 0600 "$tmp_ver_file" 2>/dev/null || true
		mv "$tmp_ver_file" "$LAST_VERSION_FILE" 2>/dev/null || rm -f "$tmp_ver_file"
	fi
}

sleep_interruptible() {
	sleep "$1" &
	SLEEP_PID=$!
	wait "$SLEEP_PID" 2>/dev/null || true
	SLEEP_PID=""
}

terminate() {
	trap - INT TERM
	if [ -n "$SLEEP_PID" ]; then
		kill -TERM "$SLEEP_PID" 2>/dev/null || true
		wait "$SLEEP_PID" 2>/dev/null || true
	fi
	if [ -n "$GUARD_PID" ]; then
		kill -TERM "$GUARD_PID" 2>/dev/null || true
		wait "$GUARD_PID" 2>/dev/null || true
	fi
	if [ -n "$DAEMON_PID" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
		kill -TERM "$DAEMON_PID" 2>/dev/null || true
		wait "$DAEMON_PID" 2>/dev/null || true
	fi
	[ ! -x "$DAEMON_BIN" ] || "$DAEMON_BIN" --cleanup >/dev/null 2>&1 || true
	exit 0
}

trap terminate INT TERM

mkdir -p "$WORK_ROOT" "$STATE_DIR" "$(dirname "$STATE_FILE")" /var/run/tailscale
chmod 0700 "$STATE_DIR" /var/run/tailscale
[ ! -f "$STATE_FILE" ] || chmod 0600 "$STATE_FILE"

if [ "$VERSION" = "latest" ]; then
	if [ -x "$CLI_BIN" ] && [ -x "$DAEMON_BIN" ]; then
		if ! "$FETCHER" latest; then
			log "could not refresh latest Tailscale release; continuing with existing /tmp binaries"
		fi
	else
		FALLBACK_VERSION="$(sed -n '1p' "$LAST_VERSION_FILE" 2>/dev/null || true)"
		is_valid_version "$FALLBACK_VERSION" || FALLBACK_VERSION=""
		ATTEMPT=1
		DELAY=5
		while :; do
			set +e
			"$FETCHER" latest
			FETCH_RC=$?
			set -e
			[ "$FETCH_RC" -eq 0 ] && break
			if [ "$ATTEMPT" -ge 4 ] && [ -n "$FALLBACK_VERSION" ]; then
				log "latest release fetch failed on attempt ${ATTEMPT}; trying last known-good version ${FALLBACK_VERSION}"
				if "$FETCHER" "$FALLBACK_VERSION"; then
					if [ "$FETCH_RC" -eq 1 ] && "$FETCHER" latest; then
						log "latest release became reachable; switched from fallback ${FALLBACK_VERSION} to latest"
					else
						log "started with fallback version ${FALLBACK_VERSION}; version remains 'latest' for next restart/reboot"
					fi
					break
				fi
			fi
			log "download or verification failed (attempt ${ATTEMPT}); retrying in ${DELAY}s"
			sleep_interruptible "$DELAY"
			ATTEMPT=$((ATTEMPT + 1))
			[ "$DELAY" -ge 60 ] || DELAY=$((DELAY * 2))
			[ "$DELAY" -le 60 ] || DELAY=60
		done
	fi
elif [ ! -x "$CLI_BIN" ] || [ ! -x "$DAEMON_BIN" ] ||
     ! "$CLI_BIN" version 2>/dev/null | sed -n '1p' | grep -qxF "$VERSION"; then
	DELAY=5
	while ! "$FETCHER" "$VERSION"; do
		log "download or verification failed; retrying in ${DELAY}s"
		sleep_interruptible "$DELAY"
		[ "$DELAY" -ge 60 ] || DELAY=$((DELAY * 2))
		[ "$DELAY" -le 60 ] || DELAY=60
	done
fi

ACTIVE_VERSION="$("$CLI_BIN" version 2>/dev/null | sed -n '1p' || true)"
record_last_version "$ACTIVE_VERSION"

if [ "$UDP_GRO" = "1" ]; then
	"$GRO_HELPER" ||
		log "UDP GRO could not be applied at service start; an interface hotplug event will retry"
fi

"$DAEMON_BIN" --cleanup >/dev/null 2>&1 || true
rm -f "$SOCKET"

"$DAEMON_BIN" \
	--statedir="$STATE_DIR" \
	--state="$STATE_FILE" \
	--socket="$SOCKET" \
	--port="$PORT" &
DAEMON_PID=$!

# Tailscale 1.98.x and later currently set this global knob to 1 during daemon
# startup. Passwall2 TPROXY needs it at 0. Keep Tailscale netfilter mode enabled;
# this correction does not remove Tailscale's own firewall or exit-node rules.
compat_guard() {
	trap - INT TERM
	while kill -0 "$DAEMON_PID" 2>/dev/null; do
		if [ "$PASSWALL_COMPAT" = "1" ] &&
		   [ -e /proc/sys/net/ipv4/conf/all/src_valid_mark ]; then
			read -r CURRENT_MARK < /proc/sys/net/ipv4/conf/all/src_valid_mark || CURRENT_MARK=""
			if [ "$CURRENT_MARK" != "0" ]; then
				echo 0 > /proc/sys/net/ipv4/conf/all/src_valid_mark
				log "restored net.ipv4.conf.all.src_valid_mark=0 for Passwall2"
			fi
		fi
		sleep 5
	done
}

compat_guard &
GUARD_PID=$!

set +e
wait "$DAEMON_PID"
EXIT_STATUS=$?
set -e
DAEMON_PID=""
kill -TERM "$GUARD_PID" 2>/dev/null || true
wait "$GUARD_PID" 2>/dev/null || true
GUARD_PID=""
"$DAEMON_BIN" --cleanup >/dev/null 2>&1 || true
exit "$EXIT_STATUS"
EOF

cat > "$INIT_OUTPUT" <<'EOF'
#!/bin/sh /etc/rc.common
# tailscale-ram-managed

USE_PROCD=1
START=95
STOP=10

start_service() {
	local version port state_file state_dir passwall_compat udp_gro

	config_load tailscale-ram
	config_get version main version latest
	config_get port main port 41641
	config_get state_file main state_file /etc/config/tailscaled.state
	config_get state_dir main state_dir /etc/tailscale
	config_get passwall_compat main passwall_compat 1
	config_get udp_gro main udp_gro 0

	[ -n "$version" ] || version="latest"

	procd_open_instance
	procd_set_param command /usr/libexec/tailscale-ram-run \
		"$version" "$port" "$state_file" "$state_dir" "$passwall_compat" "$udp_gro"
	procd_set_param respawn 3600 5 5
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_set_param term_timeout 20
	procd_set_param file /etc/config/tailscale-ram
	procd_close_instance
}

service_triggers() {
	procd_add_reload_trigger tailscale-ram
}
EOF

chmod 0755 "$FETCHER" "$RUNNER" "$GRO_HELPER" "$GRO_HOTPLUG" "$INIT_OUTPUT"

if [ "$IS_ADOPTION" != "1" ]; then
	ln -sf /tmp/tailscale /usr/bin/tailscale
	ln -sf /tmp/tailscaled /usr/bin/tailscaled
fi

touch /etc/sysupgrade.conf
for keep_path in \
	/etc/config/tailscale-ram \
	"$MANAGED_STATE_FILE" \
	"$MANAGED_STATE_DIR/" \
	/etc/init.d/tailscale \
	/usr/libexec/tailscale-ram-fetch \
	/usr/libexec/tailscale-ram-run \
	/usr/libexec/tailscale-ram-udp-gro \
	/etc/hotplug.d/iface/99-tailscale-ram-udp-gro \
	/usr/bin/tailscale \
	/usr/bin/tailscaled; do
	grep -qxF "$keep_path" /etc/sysupgrade.conf 2>/dev/null ||
		echo "$keep_path" >> /etc/sysupgrade.conf
done

if [ "$IS_ADOPTION" = "1" ]; then
	grep -qxF "$LEGACY_BACKUP_ROOT/" /etc/sysupgrade.conf 2>/dev/null ||
		echo "$LEGACY_BACKUP_ROOT/" >> /etc/sysupgrade.conf
fi

if [ "$IS_ADOPTION" = "1" ]; then
	abort_adoption_before_handover() {
		abort_reason="$1"
		if [ -f "$ADOPTION_BACKUP/sysupgrade.conf.legacy" ]; then
			cp -p "$ADOPTION_BACKUP/sysupgrade.conf.legacy" /etc/sysupgrade.conf
		elif [ -f "$ADOPTION_BACKUP/sysupgrade.conf.absent" ]; then
			rm -f /etc/sysupgrade.conf
		fi
		rm -f "$UCI_CONFIG" "$FETCHER" "$RUNNER" "$GRO_HELPER" \
			"$GRO_HOTPLUG" "$ADOPT_CONFIG" "$ADOPT_WORKER" "$ADOPT_INIT"
		die "$abort_reason; the legacy service remains active"
	}

	RUNTIME_ARCHIVE="$ADOPTION_RUNTIME/legacy-runtime.tgz"
	RUNTIME_PATHS=""

	for runtime_path in \
		/tmp/tailscale /tmp/tailscaled \
		/usr/bin/tailscale /usr/bin/tailscaled \
		/usr/local/bin/tailscale /usr/local/bin/tailscaled \
		"$LEGACY_DAEMON_EXE"; do
		if [ -e "$runtime_path" ] || [ -L "$runtime_path" ]; then
			case " $RUNTIME_PATHS " in
				*" $runtime_path "*) ;;
				*) RUNTIME_PATHS="$RUNTIME_PATHS $runtime_path" ;;
			esac
		fi
	done
	[ -n "$RUNTIME_PATHS" ] ||
		abort_adoption_before_handover "no legacy runtime files were available to back up"
	# These paths are validated or fixed and contain no shell metacharacters.
	# shellcheck disable=SC2086
	if ! tar -czf "$RUNTIME_ARCHIVE" $RUNTIME_PATHS; then
		abort_adoption_before_handover "could not create the temporary rollback archive"
	fi
	chmod 0600 "$RUNTIME_ARCHIVE"

	# Fetch into a separate candidate directory. The incumbent /tmp binaries
	# and daemon remain untouched until the procd-owned handover begins.
	if ! "$FETCHER" "$TAILSCALE_VERSION" "$ADOPTION_CANDIDATE"; then
		abort_adoption_before_handover "official candidate verification failed"
	fi

	cat > "$ADOPT_CONFIG" <<EOF
config adoption 'main'
	option backup_dir '$ADOPTION_BACKUP'
	option runtime_archive '$RUNTIME_ARCHIVE'
	option candidate_dir '$ADOPTION_CANDIDATE'
	option new_init '$INIT_OUTPUT'
	option old_init '$ADOPTION_BACKUP/tailscale.init.legacy'
	option old_state_file '$LEGACY_STATE_FILE'
	option new_state_file '$MANAGED_STATE_FILE'
	option old_state_dir '$LEGACY_STATE_DIR'
	option new_state_dir '$MANAGED_STATE_DIR'
	option old_socket '$LEGACY_SOCKET'
	option old_ip4 '$LEGACY_IP4'
	option old_ip6 '$LEGACY_IP6'
	option old_enabled '$LEGACY_WAS_ENABLED'
EOF
	chmod 0600 "$ADOPT_CONFIG"

	cat > "$ADOPT_WORKER" <<'EOF'
#!/bin/sh
# tailscale-ram-managed
# One-shot, procd-owned state-preserving handover from a foreign installation.

set -u

CONFIG="/etc/config/tailscale-ram-adopt"
STATUS_TAG="tailscale-ram-adopt"

get_config() {
	uci -q get "tailscale-ram-adopt.main.$1" 2>/dev/null || true
}

BACKUP_DIR="$(get_config backup_dir)"
RUNTIME_ARCHIVE="$(get_config runtime_archive)"
CANDIDATE_DIR="$(get_config candidate_dir)"
NEW_INIT="$(get_config new_init)"
OLD_INIT="$(get_config old_init)"
OLD_STATE_FILE="$(get_config old_state_file)"
NEW_STATE_FILE="$(get_config new_state_file)"
OLD_STATE_DIR="$(get_config old_state_dir)"
NEW_STATE_DIR="$(get_config new_state_dir)"
OLD_SOCKET="$(get_config old_socket)"
OLD_IP4="$(get_config old_ip4)"
OLD_IP6="$(get_config old_ip6)"
OLD_ENABLED="$(get_config old_enabled)"
NEW_SOCKET="/var/run/tailscale/tailscaled.sock"
FINAL_STATE="$BACKUP_DIR/tailscaled.state.before-handover"
STATUS_FILE="$BACKUP_DIR/status"

log() {
	logger -t "$STATUS_TAG" "$*"
	echo "$STATUS_TAG: $*"
}

set_status() {
	status_value="$1"
	shift
	{
		printf 'status=%s\n' "$status_value"
		printf 'time=%s\n' "$(date -Iseconds 2>/dev/null || date)"
		[ "$#" -eq 0 ] || printf 'detail=%s\n' "$*"
	} > "$STATUS_FILE"
	chmod 0600 "$STATUS_FILE"
}

restore_legacy() {
	reason="$1"
	log "handover failed: $reason; restoring the legacy runtime"
	set_status rolling-back "$reason"

	if [ -f /etc/init.d/tailscale ] &&
	   grep -q tailscale-ram-managed /etc/init.d/tailscale 2>/dev/null; then
		/etc/init.d/tailscale stop >/dev/null 2>&1 || true
	fi
	[ ! -x /tmp/tailscaled ] || /tmp/tailscaled --cleanup >/dev/null 2>&1 || true

	if [ -s "$FINAL_STATE" ]; then
		mkdir -p "$(dirname "$OLD_STATE_FILE")"
		cp -p "$FINAL_STATE" "$OLD_STATE_FILE" || true
		chmod 0600 "$OLD_STATE_FILE" 2>/dev/null || true
	fi
	if [ "$NEW_STATE_FILE" != "$OLD_STATE_FILE" ]; then
		rm -f "$NEW_STATE_FILE"
	fi

	if [ -s "$RUNTIME_ARCHIVE" ]; then
		tar -xzf "$RUNTIME_ARCHIVE" -C / >/dev/null 2>&1 ||
			log "WARNING: could not completely restore the legacy runtime archive"
	fi
	cp -p "$OLD_INIT" /etc/init.d/tailscale
	chmod 0755 /etc/init.d/tailscale
	if [ "$OLD_ENABLED" = "1" ]; then
		/etc/init.d/tailscale enable >/dev/null 2>&1 || true
	else
		/etc/init.d/tailscale disable >/dev/null 2>&1 || true
	fi

	if [ -f "$BACKUP_DIR/sysupgrade.conf.legacy" ]; then
		cp -p "$BACKUP_DIR/sysupgrade.conf.legacy" /etc/sysupgrade.conf
	elif [ -f "$BACKUP_DIR/sysupgrade.conf.absent" ]; then
		rm -f /etc/sysupgrade.conf
	fi
	if [ -f "$BACKUP_DIR/crontab.root.legacy" ]; then
		cp -p "$BACKUP_DIR/crontab.root.legacy" /etc/crontabs/root
	elif [ -f "$BACKUP_DIR/crontab.root.absent" ]; then
		rm -f /etc/crontabs/root
	fi
	/etc/init.d/cron restart >/dev/null 2>&1 || true

	rm -f /etc/config/tailscale-ram \
		/usr/libexec/tailscale-ram-fetch \
		/usr/libexec/tailscale-ram-run \
		/usr/libexec/tailscale-ram-udp-gro \
		/etc/hotplug.d/iface/99-tailscale-ram-udp-gro

	/etc/init.d/tailscale start >/dev/null 2>&1 || true
	sleep 5
	[ ! -e /proc/sys/net/ipv4/conf/all/src_valid_mark ] ||
		echo 0 > /proc/sys/net/ipv4/conf/all/src_valid_mark
	set_status rolled-back "$reason"
	log "legacy service restoration completed; inspect $STATUS_FILE"
	rm -f "$CONFIG" /etc/init.d/tailscale-ram-adopt /usr/libexec/tailscale-ram-adopt
	exit 1
}

for required_value in "$BACKUP_DIR" "$RUNTIME_ARCHIVE" "$CANDIDATE_DIR" \
	"$NEW_INIT" "$OLD_INIT" "$OLD_STATE_FILE" "$NEW_STATE_FILE" \
	"$OLD_STATE_DIR" "$NEW_STATE_DIR" "$OLD_SOCKET" "$OLD_IP4"; do
	[ -n "$required_value" ] || restore_legacy "adoption manifest is incomplete"
done

set_status scheduled "handover begins after a five-second grace period"
log "verified handover scheduled; current Tailscale SSH may disconnect briefly"
sleep 5
set_status stopping-legacy

/etc/init.d/tailscale stop >/dev/null 2>&1 || true
WAITED=0
while [ -n "$(pidof tailscaled 2>/dev/null || true)" ] && [ "$WAITED" -lt 20 ]; do
	sleep 1
	WAITED=$((WAITED + 1))
done
if [ -n "$(pidof tailscaled 2>/dev/null || true)" ]; then
	for remaining_pid in $(pidof tailscaled 2>/dev/null || true); do
		kill -TERM "$remaining_pid" 2>/dev/null || true
	done
	sleep 3
fi
[ -z "$(pidof tailscaled 2>/dev/null || true)" ] ||
	restore_legacy "the legacy daemon would not stop"

cp -p "$OLD_STATE_FILE" "$FINAL_STATE" ||
	restore_legacy "could not take the stopped-daemon state checkpoint"
chmod 0600 "$FINAL_STATE"

# Quiesce the known third-party updater jobs before placing the verified
# candidate at /tmp. Rollback restores the original crontab byte-for-byte.
if [ -f /etc/crontabs/root ]; then
	sed -i \
		-e '\|/etc/tailscale/autoupdate\.sh|d' \
		-e '\|/etc/tailscale/test_mirrors\.sh|d' \
		/etc/crontabs/root
	/etc/init.d/cron restart >/dev/null 2>&1 || true
fi

if [ "$NEW_STATE_FILE" != "$OLD_STATE_FILE" ]; then
	mkdir -p "$(dirname "$NEW_STATE_FILE")" ||
		restore_legacy "could not create the managed state directory"
	cp -p "$FINAL_STATE" "$NEW_STATE_FILE" ||
		restore_legacy "could not migrate the identity state file"
fi
chmod 0600 "$NEW_STATE_FILE"

if [ "$NEW_STATE_DIR" != "$OLD_STATE_DIR" ]; then
	mkdir -p "$NEW_STATE_DIR" ||
		restore_legacy "could not create the managed ancillary state directory"
	if [ -d "$OLD_STATE_DIR" ]; then
		cp -a "$OLD_STATE_DIR/." "$NEW_STATE_DIR/" ||
			restore_legacy "could not preserve ancillary Tailscale state"
	fi
fi
chmod 0700 "$NEW_STATE_DIR"

/etc/init.d/tailscale disable >/dev/null 2>&1 || true
cp -p "$NEW_INIT" /etc/init.d/tailscale ||
	restore_legacy "could not install the managed init script"
chmod 0755 /etc/init.d/tailscale

for candidate_name in tailscale tailscaled; do
	[ -x "$CANDIDATE_DIR/$candidate_name" ] ||
		restore_legacy "verified candidate $candidate_name disappeared"
	mv "$CANDIDATE_DIR/$candidate_name" "/tmp/$candidate_name" ||
		restore_legacy "could not activate candidate $candidate_name"
	chmod 0755 "/tmp/$candidate_name"
done
if [ -f "$CANDIDATE_DIR/installed-version" ]; then
	mv "$CANDIDATE_DIR/installed-version" /tmp/tailscale-ram/installed-version
fi
ln -sf /tmp/tailscale /usr/bin/tailscale
ln -sf /tmp/tailscaled /usr/bin/tailscaled

/etc/init.d/tailscale enable >/dev/null 2>&1 ||
	restore_legacy "could not enable the managed service"
/etc/init.d/tailscale start >/dev/null 2>&1 ||
	restore_legacy "could not start the managed service"

set_status verifying
WAITED=0
VERIFIED=0
while [ "$WAITED" -lt 120 ]; do
	if [ -S "$NEW_SOCKET" ] &&
	   /tmp/tailscale --socket="$NEW_SOCKET" status --json 2>/dev/null |
		grep -q '"BackendState"[[:space:]]*:[[:space:]]*"Running"'; then
		NEW_IP4="$(/tmp/tailscale --socket="$NEW_SOCKET" ip -4 2>/dev/null | sed -n '1p' || true)"
		NEW_IP6="$(/tmp/tailscale --socket="$NEW_SOCKET" ip -6 2>/dev/null | sed -n '1p' || true)"
		if [ "$NEW_IP4" = "$OLD_IP4" ] &&
		   { [ -z "$OLD_IP6" ] || [ "$NEW_IP6" = "$OLD_IP6" ]; }; then
			VERIFIED=1
			break
		fi
	fi
	sleep 2
	WAITED=$((WAITED + 2))
done
[ "$VERIFIED" = "1" ] ||
	restore_legacy "new daemon did not become Running with the incumbent Tailscale identity"

# Retire only known updater/launcher entry points from the two CH3NGYZ
# installers. Tailscale's own state, SSH keys, certificates, and Taildrop data
# remain in place. Helper configuration is archived, not destroyed.
mkdir -p "$BACKUP_DIR/retired-helper-files"
for helper_path in \
	/usr/bin/tailscale_downloader /usr/bin/tailscale-helper \
	/etc/tailscale/autoupdate.sh /etc/tailscale/fetch_and_install.sh \
	/etc/tailscale/github_direct_ctl.sh /etc/tailscale/helper.sh \
	/etc/tailscale/notify_ctl.sh /etc/tailscale/setup.sh \
	/etc/tailscale/setup_cron.sh /etc/tailscale/setup_service.sh \
	/etc/tailscale/tailscale_up_generator.sh /etc/tailscale/test_mirrors.sh \
	/etc/tailscale/tools.sh /etc/tailscale/uninstall.sh \
	/etc/tailscale/update_ctl.sh /etc/tailscale/current_version \
	/etc/tailscale/notify.conf /etc/tailscale/install.conf \
	/etc/tailscale/proxies.txt /etc/tailscale/valid_proxies.txt \
	/etc/tailscale/remote_ts_scripts_version; do
	[ ! -e "$helper_path" ] && [ ! -L "$helper_path" ] ||
		mv "$helper_path" "$BACKUP_DIR/retired-helper-files/" 2>/dev/null || true
done

# Local-mode third-party binaries are no longer referenced after successful
# verification. Removing them recovers flash while the tmpfs rollback archive
# remains available until reboot.
rm -f /usr/local/bin/tailscale /usr/local/bin/tailscaled

ADOPTED_VERSION="$(/tmp/tailscale version 2>/dev/null | sed -n '1p' || true)"
case "$ADOPTED_VERSION" in
	"" | *[!0-9.]* | .* | *. | *..*) ;;
	*)
		if [ "$(printf '%s\n' "$ADOPTED_VERSION" | awk -F. 'NF == 3 { print "yes" }')" = "yes" ]; then
			printf '%s\n' "$ADOPTED_VERSION" > "$NEW_STATE_DIR/last-version.new" 2>/dev/null &&
				chmod 0600 "$NEW_STATE_DIR/last-version.new" 2>/dev/null &&
				mv "$NEW_STATE_DIR/last-version.new" "$NEW_STATE_DIR/last-version" 2>/dev/null ||
				rm -f "$NEW_STATE_DIR/last-version.new"
		fi
		;;
esac

uci -q set tailscale-ram.main.default_up_done='1'
uci -q set tailscale-ram.main.legacy_adopted='1'
uci -q commit tailscale-ram
set_status succeeded "identity $OLD_IP4 preserved; legacy service and updater retired"
log "handover succeeded with identity $OLD_IP4; backup: $BACKUP_DIR"
rm -f "$CONFIG" /etc/init.d/tailscale-ram-adopt /usr/libexec/tailscale-ram-adopt
EOF

	cat > "$ADOPT_INIT" <<'EOF'
#!/bin/sh /etc/rc.common
# tailscale-ram-managed

USE_PROCD=1
START=96

start_service() {
	procd_open_instance
	procd_set_param command /usr/libexec/tailscale-ram-adopt
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_set_param term_timeout 30
	procd_close_instance
}
EOF
	chmod 0755 "$ADOPT_WORKER" "$ADOPT_INIT"

	if ! "$ADOPT_INIT" start; then
		abort_adoption_before_handover "could not launch the procd-owned handover"
	fi

	echo
	echo "State-preserving legacy adoption has been scheduled under procd."
	echo "Incumbent identity: $LEGACY_IP4"
	echo "Persistent backup: $ADOPTION_BACKUP"
	echo "Status after reconnect: cat $ADOPTION_BACKUP/status"
	echo "Logs after reconnect: logread -e tailscale-ram-adopt -e tailscale-ram"
	echo "This Tailscale SSH session may disconnect in about five seconds; reconnect to the same node."
	exit 0
fi

"$INIT_SCRIPT" enable

PREVIOUS_INSTALLED_VERSION="$(read_installed_version)"

if [ -n "$SEED_LAST_VERSION" ] && [ ! -s "$MANAGED_STATE_DIR/last-version" ]; then
	write_last_version "$MANAGED_STATE_DIR" "$SEED_LAST_VERSION"
fi

restore_previous_update_state() {
	uci -q set "tailscale-ram.main.version=$CURRENT_VERSION" || true
	if [ -n "$CURRENT_PINNED" ]; then
		uci -q set "tailscale-ram.main.pinned=$CURRENT_PINNED" || true
	else
		uci -q delete tailscale-ram.main.pinned || true
	fi
	uci -q commit tailscale-ram || true
	if [ -n "$PREVIOUS_INSTALLED_VERSION" ]; then
		"$FETCHER" "$PREVIOUS_INSTALLED_VERSION" >/dev/null 2>&1 || true
	else
		"$FETCHER" "$CURRENT_VERSION" >/dev/null 2>&1 || true
	fi
}

if [ "$ACTION" = "update" ]; then
	# Verify the complete candidate while the current daemon remains online.
	# Only a successful fetch is allowed to change the persistent version setting.
	if ! "$FETCHER" "$TAILSCALE_VERSION"; then
		die "candidate $TAILSCALE_VERSION failed verification; $CURRENT_VERSION remains active"
	fi

	if ! uci -q set "tailscale-ram.main.version=$TAILSCALE_VERSION" ||
	   ! uci -q set "tailscale-ram.main.pinned=$VERSION_PINNED" ||
	   ! uci -q commit tailscale-ram; then
		restore_previous_update_state
		die "could not commit the new version setting; restored the old RAM binaries"
	fi
else
	CONFIGURED_VERSION="$(uci -q get tailscale-ram.main.version || true)"
	CONFIGURED_PINNED="$(uci -q get tailscale-ram.main.pinned || true)"
	if [ "$CONFIGURED_VERSION" != "$TAILSCALE_VERSION" ] ||
	   [ "$CONFIGURED_PINNED" != "$VERSION_PINNED" ]; then
		uci -q set "tailscale-ram.main.version=$TAILSCALE_VERSION"
		uci -q set "tailscale-ram.main.pinned=$VERSION_PINNED"
		uci -q commit tailscale-ram
	fi
	if [ -n "$MIGRATED_FROM_PIN" ]; then
		echo "Migrated version setting from legacy pin $MIGRATED_FROM_PIN to 'latest' (updates on reboot; run --update X.Y.Z to pin)."
	fi
	if ! "$FETCHER" "$TAILSCALE_VERSION"; then
		echo "WARNING: could not fetch Tailscale $TAILSCALE_VERSION immediately; the procd service will retry in the background." >&2
	fi
fi

if "$INIT_SCRIPT" running >/dev/null 2>&1; then
	if ! "$INIT_SCRIPT" restart; then
		if [ "$ACTION" = "update" ]; then
			restore_previous_update_state
			"$INIT_SCRIPT" restart >/dev/null 2>&1 || true
			die "service restart failed; attempted rollback to $CURRENT_VERSION"
		fi
		die "service restart failed"
	fi
else
	if ! "$INIT_SCRIPT" start; then
		if [ "$ACTION" = "update" ]; then
			restore_previous_update_state
			die "service start failed; restored the old setting and RAM binaries"
		fi
		die "service start failed"
	fi
fi

INSTALLED_VERSION="$(read_installed_version)"
[ -z "$INSTALLED_VERSION" ] || write_last_version "$MANAGED_STATE_DIR" "$INSTALLED_VERSION"

if [ "$RUN_DEFAULT_UP" = "1" ]; then
	echo "Waiting for the RAM-resident Tailscale daemon to become ready..."
	WAITED=0
	while [ ! -S /var/run/tailscale/tailscaled.sock ] && [ "$WAITED" -lt 300 ]; do
		sleep 2
		WAITED=$((WAITED + 2))
	done
	[ -S /var/run/tailscale/tailscaled.sock ] ||
		die "tailscaled did not expose its local API socket within 300 seconds; inspect logread"

	echo "Applying first-install Tailscale preferences; complete browser login if prompted."
	if ! /tmp/tailscale up \
		--ssh \
		--advertise-exit-node \
		--accept-dns=false \
		--netfilter-mode=on; then
		die "tailscale up did not complete; rerun this installer to retry the default initialization"
	fi

	uci -q set tailscale-ram.main.default_up_done='1'
	uci -q commit tailscale-ram
	INSTALLED_VERSION="$(read_installed_version)"
	[ -z "$INSTALLED_VERSION" ] || write_last_version "$MANAGED_STATE_DIR" "$INSTALLED_VERSION"
fi

GRO_STATUS="disabled"
if [ "$WANT_UDP_GRO" = "1" ]; then
	if "$GRO_HELPER"; then
		GRO_STATUS="enabled and persistent across interface restarts"
	else
		GRO_STATUS="enabled in configuration, but not supported or not currently applicable"
	fi
fi

for shadow_bin in /usr/sbin/tailscale /usr/sbin/tailscaled; do
	if [ -e "$shadow_bin" ] || [ -L "$shadow_bin" ]; then
		shadow_target="$(readlink "$shadow_bin" 2>/dev/null || true)"
		case "$shadow_target" in
			/tmp/tailscale | /tmp/tailscaled) ;;
			*)
				echo "WARNING: $shadow_bin exists and precedes /usr/bin in OpenWrt's default PATH; remove or rename it so 'tailscale' uses /tmp/tailscale." >&2
				;;
		esac
	fi
done

echo
echo "Installer revision: $INSTALLER_VERSION"
if [ "$ACTION" = "update" ]; then
	echo "Updated the procd-managed Tailscale RAM runtime."
	if [ "$CURRENT_VERSION" = "latest" ] && [ "$TAILSCALE_VERSION" = "latest" ]; then
		if [ -n "$PREVIOUS_INSTALLED_VERSION" ] && [ -n "$INSTALLED_VERSION" ] &&
		   [ "$PREVIOUS_INSTALLED_VERSION" != "$INSTALLED_VERSION" ]; then
			echo "Active release: $PREVIOUS_INSTALLED_VERSION -> $INSTALLED_VERSION (tracking latest)"
		else
			echo "Already tracking latest (${INSTALLED_VERSION:-pending}); the service was refreshed."
		fi
	elif [ "$CURRENT_VERSION" = "$TAILSCALE_VERSION" ]; then
		echo "Version $TAILSCALE_VERSION was already pinned; the service was refreshed."
	else
		echo "Version setting: $CURRENT_VERSION -> $TAILSCALE_VERSION"
	fi
else
	echo "Installed or repaired the procd-managed Tailscale RAM runtime."
fi
if [ "$TAILSCALE_VERSION" = "latest" ]; then
	echo "Official stable version: ${INSTALLED_VERSION:-pending download} (tracking: latest; updates on reboot/restart)"
else
	echo "Pinned official stable version: $TAILSCALE_VERSION"
fi
echo "Package manager: $PACKAGE_MANAGER"
echo "UDP GRO forwarding: $GRO_STATUS"
echo "Follow startup with: logread -f -e tailscale-ram -e tailscaled"
echo "Default first-install preferences: --ssh --advertise-exit-node --accept-dns=false --netfilter-mode=on"
