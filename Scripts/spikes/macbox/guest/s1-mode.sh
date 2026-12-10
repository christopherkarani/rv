#!/bin/sh
# guest/s1-mode.sh MODE PORT — put the guest's network settings in one state (spike S1).
#   plain     nothing set: only the proxy variables the session carries
#   sysproxy  macOS's system-wide proxy points at 127.0.0.1:PORT
#   fakeif    a pretend network interface with a default route (goes nowhere)
#   both      fakeif + sysproxy
# Nothing here survives a reboot. Each step is best effort and reported.
. "$RVSPIKE/guest/lib.sh"
MODE="$1"; PORT="${2:-18080}"; LABEL="$MODE"

clear_all() {
  printf 'remove State:/Network/Global/Proxies\nremove State:/Network/Global/IPv4\nremove State:/Network/Global/DNS\nremove State:/Network/Service/RVSPIKE/IPv4\nremove State:/Network/Service/RVSPIKE/DNS\n' | asroot scutil >/dev/null 2>&1
  asroot route -n delete default >/dev/null 2>&1
  asroot ifconfig feth0 destroy >/dev/null 2>&1
  asroot ifconfig feth1 destroy >/dev/null 2>&1
}

sysproxy() {
  asroot scutil <<CFG
d.init
d.add HTTPEnable # 1
d.add HTTPProxy 127.0.0.1
d.add HTTPPort # $PORT
d.add HTTPSEnable # 1
d.add HTTPSProxy 127.0.0.1
d.add HTTPSPort # $PORT
d.add ExceptionsList * 127.0.0.1 localhost *.local
set State:/Network/Global/Proxies
CFG
  row S1 set-sysproxy "$([ $? = 0 ] && echo PASS || echo FAIL)" "$(scutil --proxy | tr '\n' ' ')"
}

fakeif() {
  asroot ifconfig feth0 create && asroot ifconfig feth1 create && asroot ifconfig feth0 peer feth1 \
    && asroot ifconfig feth0 inet 10.211.55.2 netmask 255.255.255.0 up && asroot ifconfig feth1 up
  row S1 fakeif-create "$([ $? = 0 ] && echo PASS || echo FAIL)" "$(ifconfig feth0 2>&1 | tr '\n' ' ')"
  asroot arp -s 10.211.55.1 02:00:5e:00:53:01 >/dev/null 2>&1
  asroot route -n add default 10.211.55.1 >/dev/null 2>&1
  row S1 fakeif-route "$([ $? = 0 ] && echo PASS || echo FAIL)" "$(route -n get default 2>&1 | tr '\n' ' ')"
  # What configd publishes for a real primary interface.
  asroot scutil <<CFG
d.init
d.add Addresses * 10.211.55.2
d.add SubnetMasks * 255.255.255.0
d.add Router 10.211.55.1
d.add InterfaceName feth0
set State:/Network/Service/RVSPIKE/IPv4
d.init
d.add Router 10.211.55.1
d.add PrimaryInterface feth0
d.add PrimaryService RVSPIKE
set State:/Network/Global/IPv4
d.init
d.add ServerAddresses * 127.0.0.1
set State:/Network/Service/RVSPIKE/DNS
set State:/Network/Global/DNS
CFG
  row S1 fakeif-configd "$([ $? = 0 ] && echo PASS || echo FAIL)" "$(scutil --nwi 2>&1 | tr '\n' ' ')"
}

clear_all
case "$MODE" in
  plain) ;;
  sysproxy) sysproxy ;;
  fakeif) fakeif ;;
  both) fakeif; sysproxy ;;
  *) echo "unknown mode $MODE"; exit 2 ;;
esac
row S1 state INFO "interfaces=$(ifconfig -l) default_route=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
