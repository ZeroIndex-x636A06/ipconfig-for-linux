#!/bin/bash
# Runs ipconfig in a private network namespace with real kernel interfaces and
# stub sudo/nmcli/dhclient/resolvectl, so nothing on the host changes.
# Usage: tests/test_ipconfig.sh [path to ipconfig]
script=$(realpath "${1:-$(dirname "$0")/../ipconfig}")
if [ -z "$IPCONFIG_TEST_NS" ]; then
    IPCONFIG_TEST_NS=1 exec unshare --map-root-user --net --mount "$0" "$script"
fi
mount -t sysfs sysfs /sys || exit 1
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/dhclient"; cd "$tmp" || exit 1; touch aa
export LOG="$tmp/log"
stub() { printf '#!/bin/bash\n%s\n' "$2" > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
stub sudo 'echo "sudo $*" >> "$LOG"; "$@"'
stub nmcli 'case "$*" in
  *GENERAL.NM-MANAGED*) echo "$NM_MANAGED";; *GENERAL.STATE*) echo "$NM_STATE";;
  *GENERAL.CON-UUID*) echo "$NM_UUID";; "-g ipv4.dhcp-vendor-class-identifier"*) echo "$NM_CLASS";;
  "device modify"*|"device reapply"*|"device connect"*|"connection modify"*) exit "${NM_RC:-0}";; esac'
stub resolvectl 'case "$1" in flush-caches) exit "${FLUSH_RC:-0}";; dns) echo "Link 2 ($2): ${DNS:-9.9.9.9}";; esac'
stub dhclient 'exit "${DHCLIENT_RC:-0}"'
export PATH="$tmp/bin:$PATH" NM_MANAGED=yes NM_STATE="100 (connected)" NM_UUID=uuid-1

ip link set lo up
for i in eth5 eth6 eth7 v6only cni0; do
    [ "$i" = cni0 ] && ip link add cni0 type bridge || ip link add "$i" type dummy
    ip link set "$i" up
done
ip addr add 10.1.0.5/24 dev eth5; ip addr add 10.1.9.6/16 dev eth5
ip addr add 10.8.0.6 peer 10.8.0.5/32 dev eth6
ip addr add 10.3.0.2/24 dev eth7 valid_lft 3600 preferred_lft 3600
ip route add default via 10.1.0.1 dev eth5 metric 10; ip route add default via 10.1.0.2 dev eth5 metric 20
ip route add default dev eth6 metric 30
ip -6 addr add 2001:db8::20/64 dev v6only nodad

fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; printf '%s\n' "$out" | sed 's/^/     | /' | head -20; [ -s "$LOG" ] && sed 's/^/     log: /' "$LOG"; fails=$((fails + 1)); }
run() { : > "$LOG"; out=$(bash "$script" "$@" 2>&1); rc=$?; }
section() { awk -v h="$1:" '/^[^ ]/ { on = ($NF == h) } on' <<< "$out"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

run
check "no shell errors" '! grep -qE "line [0-9]+:|expression expected" <<< "$out"'
check "both IPv4 addresses with their own masks (#1)" '[ "$(section eth5 | grep -cE "10.1.0.5\(Static\)|10.1.9.6\(Static\)|255.255.255.0$|255.255.0.0$")" = 4 ]'
check "one gateway, the preferred one (#2)" 'section eth5 | grep -q "Gateway.*: 10.1.0.1$" && ! grep -q "10.1.0.2" <<< "$out"'
check "point-to-point address and mask (#14)" 'section eth6 | grep -q "10.8.0.6(Static)" && section eth6 | grep -q "Mask.*: 255.255.255.255$"'
check "default route without via has no gateway (#16)" 'section eth6 | grep -qE "Gateway[ .]*: *$"'
check "IPv6-only adapter is listed (#15)" 'section v6only | grep -q "2001:db8::20"'
check "adapter without IPv4 shows no IPv4 address" '! section v6only | grep -qE "IPv4|Subnet"'
check "leased address is tagged DHCP" 'section eth7 | grep -q "10.3.0.2(DHCP)"'
run /all
check "IPv6-only adapter lists DNS servers (#15)" 'section v6only | grep -q "DNS Servers.*: 9.9.9.9"'
check "/all shows the lease" 'section eth7 | grep -q "Lease Expires"'

echo; [ "$fails" -eq 0 ] && echo "All passed" || { echo "$fails failed"; exit 1; }
