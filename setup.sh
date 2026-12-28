#!/usr/bin/env bash
# Sets up (and tears down) temporary host-side routing for a direct
# ethernet link on $LINK_IFACE, so device(s) on it can reach the internet
# through the host's normal uplink (auto-detected default route).
#
# Usage:
#   sudo ./setup.sh start <iface>   # configure IP + NAT, start the DHCP container
#   sudo ./setup.sh stop            # undo everything, stop the DHCP container
#   sudo ./setup.sh restart         # stop, then start again on the same iface
#   ./setup.sh status               # show interface, uplink, watcher, container, leases
#   ./setup.sh --help               # show this help
#
# <iface> is required for `start`. The other commands never take an
# iface -- they use whatever interface the last `start` recorded in
# /run/dhcp-docker-server.state.

set -euo pipefail

# Network config for the DHCP link -- edit these together to move or resize
# the served range. Everything below (iptables rules, dnsmasq.conf) is
# generated from these values, so nothing else needs to change. Widen
# CLIENT_IP_START/CLIENT_IP_END to serve more than one device at a time; if
# they're set to the same address, only a single device can be served.
LINK_IP="10.0.0.1"         # host's IP on the link (DHCP "router" option)
CLIENT_IP_START="10.0.0.2" # first IP dnsmasq will hand out
CLIENT_IP_END="10.0.0.2"   # last IP dnsmasq will hand out
LINK_PREFIX=24             # CIDR prefix shared by all of the above; the
                           # dnsmasq netmask is derived from it

STATE_FILE="/run/dhcp-docker-server.state"
WATCH_LOG="/run/dhcp-link-watch.log"
COMPOSE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  # The comment block at the top of this file, up to the first code line.
  awk 'NR == 1 { next } !/^#/ { exit } { print }' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Must run as root: sudo $0 $*" >&2
    exit 1
  fi
}

require_cmds() {
  local cmd missing=()
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Missing required command(s): ${missing[*]}. See README Requirements." >&2
    exit 1
  fi
}

require_deps() {
  require_cmds ip iptables sed grep awk docker
  if ! docker compose version >/dev/null 2>&1; then
    echo "'docker compose' (v2 plugin) not found. See README Requirements." >&2
    exit 1
  fi
}

compose() { ( cd "$COMPOSE_DIR" && docker compose "$@" ); }

firewalld_running() {
  command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1
}

uplink_iface() {
  ip route show default | awk '/^default/ {for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1); exit}'
}

# True if any default route goes through the interface, not just the
# preferred one: a second uplink is still a real network.
has_default_route() {
  ip route show default | awk -v dev="$1" '
    { for (i = 1; i < NF; i++) if ($i == "dev" && $(i+1) == dev) found = 1 }
    END { exit !found }'
}

# Value recorded by the last `start` for a key; empty if there isn't one.
recorded() {
  [[ -f "$STATE_FILE" ]] || return 0
  sed -n "s/^$1=//p" "$STATE_FILE"
}

# Dotted netmask for dnsmasq from LINK_PREFIX, so the two can't disagree.
prefix_to_netmask() {
  local p=$1 m
  if ! [[ $p =~ ^[0-9]+$ ]] || (( p < 1 || p > 30 )); then
    echo "LINK_PREFIX must be 1..30, got '$p'" >&2
    exit 1
  fi
  m=$(( (0xffffffff << (32 - p)) & 0xffffffff ))
  echo "$(( m >> 24 & 255 )).$(( m >> 16 & 255 )).$(( m >> 8 & 255 )).$(( m & 255 ))"
}

# Add or delete the iptables rules: fw_rules add|del <iface> <uplink>.
# Each entry is "<table> <chain> <rule...>". An empty uplink (unknown at
# `stop`) leaves out the NAT/forward rules.
fw_rules() {
  local op=$1 iface=$2 uplink=$3
  # Host firewalls (ufw etc.) commonly default INPUT to DROP, which silently
  # swallows the device's DHCP broadcasts before dnsmasq's socket ever sees
  # them.
  local rules=("filter INPUT -i $iface -p udp --dport 67 -j ACCEPT")
  if [[ -n "$uplink" ]]; then
    # NAT the devices' traffic out through the uplink. iptables masks the
    # host bits, so LINK_IP/LINK_PREFIX matches the whole link network.
    rules+=(
      "nat POSTROUTING -s ${LINK_IP}/${LINK_PREFIX} -o $uplink -j MASQUERADE"
      "filter FORWARD -i $iface -o $uplink -j ACCEPT"
      "filter FORWARD -i $uplink -o $iface -m state --state RELATED,ESTABLISHED -j ACCEPT"
    )
  fi
  local table chain rule
  for rule in "${rules[@]}"; do
    read -r table chain rule <<< "$rule"
    # $rule is split into arguments on purpose.
    # shellcheck disable=SC2086
    if [[ $op == del ]]; then
      while iptables -t "$table" -D "$chain" $rule 2>/dev/null; do :; done
    elif iptables -t "$table" -C "$chain" $rule 2>/dev/null; then
      :
    elif [[ $chain == INPUT ]]; then
      # At the very top, so it wins over whatever else the firewall does.
      iptables -t "$table" -I "$chain" 1 $rule
    else
      iptables -t "$table" -A "$chain" $rule
    fi
  done
}

start() {
  LINK_IFACE="${1:-}"
  if [[ -z "$LINK_IFACE" ]]; then
    echo "Missing interface: sudo $0 start <iface>   (see 'ip -br link')" >&2
    exit 1
  fi
  require_root start "$LINK_IFACE"
  require_deps
  local netmask
  netmask="$(prefix_to_netmask "$LINK_PREFIX")"   # validate before touching the link

  if [[ -f "$STATE_FILE" ]]; then
    echo "Already running (state file $STATE_FILE exists). Run '$0 stop' first, or use 'restart'." >&2
    exit 1
  fi

  if ! ip link show "$LINK_IFACE" >/dev/null 2>&1; then
    echo "Interface '$LINK_IFACE' not found." >&2
    exit 1
  fi

  # Refuse any uplink: DHCP on a real network would hijack its clients.
  if has_default_route "$LINK_IFACE"; then
    echo "Interface '$LINK_IFACE' carries a default route; refusing to serve DHCP on it." >&2
    exit 1
  fi
  local uplink
  uplink="$(uplink_iface)"
  if [[ -z "$uplink" ]]; then
    echo "Could not determine an internet-facing uplink interface (no default route)." >&2
    exit 1
  fi
  echo "Using '$LINK_IFACE' as the device link and '$uplink' as the internet uplink."

  # Recorded before anything is changed, so `stop` can undo a `start` that
  # fails partway.
  local prev_forward
  prev_forward="$(cat /proc/sys/net/ipv4/ip_forward)"
  printf 'link_iface=%s\nuplink=%s\nprev_ip_forward=%s\n' \
    "$LINK_IFACE" "$uplink" "$prev_forward" > "$STATE_FILE"

  # Stop NetworkManager from touching this link (auto-connect/DHCP-client
  # races can silently rewrite or drop the static IP we're about to set).
  if command -v nmcli >/dev/null 2>&1; then
    nmcli device set "$LINK_IFACE" managed no 2>/dev/null || true
  fi

  echo "Assigning ${LINK_IP}/${LINK_PREFIX} to ${LINK_IFACE}..."
  ip addr replace "${LINK_IP}/${LINK_PREFIX}" dev "$LINK_IFACE"
  ip link set "$LINK_IFACE" up

  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  fw_rules add "$LINK_IFACE" "$uplink"

  # firewalld (Fedora etc.) keeps its own nftables table, and with nftables a
  # packet must be accepted by every table hooked on input -- so the iptables
  # ACCEPT above doesn't override firewalld rejecting udp/67. Move the link
  # into the trusted zone (runtime only) and remember where it was.
  if firewalld_running; then
    local prev_zone
    prev_zone="$(firewall-cmd --get-zone-of-interface="$LINK_IFACE" 2>/dev/null || true)"
    echo "prev_fw_zone=${prev_zone}" >> "$STATE_FILE"
    echo "Moving ${LINK_IFACE} to firewalld zone 'trusted' (was: '${prev_zone:-none}')..."
    firewall-cmd --zone=trusted --change-interface="$LINK_IFACE" >/dev/null
  fi

  echo "Writing dnsmasq.conf for interface '${LINK_IFACE}'..."
  sed -e "s/@LINK_IFACE@/${LINK_IFACE}/g" \
      -e "s/@ROUTER_IP@/${LINK_IP}/g" \
      -e "s/@CLIENT_IP_START@/${CLIENT_IP_START}/g" \
      -e "s/@CLIENT_IP_END@/${CLIENT_IP_END}/g" \
      -e "s/@NETMASK@/${netmask}/g" \
      "$COMPOSE_DIR/dnsmasq.conf.template" > "$COMPOSE_DIR/dnsmasq.conf"

  echo "Starting DHCP server container..."
  compose up -d --build

  echo "Starting link-state watcher for '${LINK_IFACE}'..."
  setsid "$COMPOSE_DIR/link-watch.sh" "$LINK_IFACE" "$COMPOSE_DIR" \
    >>"$WATCH_LOG" 2>&1 &
  echo "watcher_pid=$!" >> "$STATE_FILE"

  echo "Done. Clients should get an IP in ${CLIENT_IP_START}-${CLIENT_IP_END} via DHCP and reach the internet through ${uplink}."
}

stop() {
  require_root stop
  require_deps
  LINK_IFACE="$(recorded link_iface)"
  if [[ -z "$LINK_IFACE" ]]; then
    # Nothing to undo on the host side, but the container may still be around
    # (e.g. $STATE_FILE is lost on reboot).
    echo "No interface recorded by a previous 'start'; only stopping the DHCP container..."
    compose down || true
    rm -f "$STATE_FILE"
    return
  fi

  local watcher_pid
  watcher_pid="$(recorded watcher_pid)"
  if [[ -n "$watcher_pid" ]]; then
    echo "Stopping link-state watcher (pid ${watcher_pid})..."
    kill -TERM -"$watcher_pid" 2>/dev/null || true
  fi

  echo "Stopping DHCP server container..."
  compose down || true

  local uplink
  uplink="$(recorded uplink)"
  if [[ -z "$uplink" ]]; then
    uplink="$(uplink_iface)"
  fi
  echo "Removing firewall/NAT rules for '${LINK_IFACE}' (uplink: '${uplink:-unknown}')..."
  fw_rules del "$LINK_IFACE" "$uplink"

  if firewalld_running && [[ -f "$STATE_FILE" ]] && grep -q '^prev_fw_zone=' "$STATE_FILE"; then
    local prev_zone
    prev_zone="$(recorded prev_fw_zone)"
    if [[ -n "$prev_zone" ]]; then
      echo "Restoring ${LINK_IFACE} to firewalld zone '${prev_zone}'..."
      firewall-cmd --zone="$prev_zone" --change-interface="$LINK_IFACE" >/dev/null 2>&1 || true
    else
      echo "Removing ${LINK_IFACE} from firewalld zone 'trusted'..."
      firewall-cmd --zone=trusted --remove-interface="$LINK_IFACE" >/dev/null 2>&1 || true
    fi
  fi

  local prev_forward
  prev_forward="$(recorded prev_ip_forward)"
  sysctl -w net.ipv4.ip_forward="${prev_forward:-0}" >/dev/null

  echo "Removing ${LINK_IP}/${LINK_PREFIX} from ${LINK_IFACE}..."
  ip addr del "${LINK_IP}/${LINK_PREFIX}" dev "$LINK_IFACE" 2>/dev/null || true

  if command -v nmcli >/dev/null 2>&1; then
    nmcli device set "$LINK_IFACE" managed yes 2>/dev/null || true
  fi

  rm -f "$STATE_FILE"
  echo "Done."
}

status() {
  local iface uplink watcher_pid
  iface="$(recorded link_iface)"
  uplink="$(recorded uplink)"
  watcher_pid="$(recorded watcher_pid)"
  echo "== interface"
  if [[ -n "$iface" ]]; then
    ip -br addr show "$iface" 2>/dev/null || echo "$iface: not present"
    echo "uplink: ${uplink:-unknown}"
  else
    echo "(not started: no $STATE_FILE)"
  fi
  echo "== link watcher (log: $WATCH_LOG)"
  if [[ -n "$watcher_pid" && -d "/proc/$watcher_pid" ]]; then
    echo "running (pid $watcher_pid)"
  else
    echo "not running"
  fi
  echo "== container"
  compose ps -a || true
  echo "== DHCP leases (expiry mac ip host)"
  compose exec -T dhcp-server cat /var/lib/misc/dnsmasq.leases 2>/dev/null \
    | awk '{print $1, $2, $3, $4}' || echo "(none: container not running)"
}

restart() {
  require_root restart
  local iface
  iface="$(recorded link_iface)"
  if [[ -z "$iface" ]]; then
    echo "Nothing to restart: no interface recorded. Run '$0 start <iface>' instead." >&2
    exit 1
  fi
  stop
  start "$iface"
}

case "${1:-}" in
  -h|--help) usage ;;
  start) start "${2:-}" ;;
  stop) stop ;;
  restart) restart ;;
  status) status ;;
  *) usage >&2; exit 1 ;;
esac
