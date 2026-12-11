#!/bin/sh
# Print the routeros/install.rsc values from a Skyworth GN630V running its stock
# firmware with SSH added (https://github.com/marfillaster/gn630v-stock-mod).
# It runs on the ONT and reads the live configuration with the stock tcapi tool:
#
#   ssh admin@<ONT LAN address> sh -s < scripts/gn630v-tr069-values-stock.sh
#
# The output includes the ACS and connection-request passwords and the ONT's
# GPON serial: keep it private, and paste the two passwords over SSH only.
# Written for the stock BusyBox 1.00 sh (no $((...)), no printf, no tr).

T=/userfs/bin/tcapi
g() { $T get "$1" "$2" 2>/dev/null; }
set_value() { case "$1" in ""|"no node information"|*"no attribute"*) return 1 ;; esac; return 0; }

wans=""
vid=""
mac=""
for p in 0 1 2 3 4 5 6 7; do
	for e in 0 1 2 3 4 5 6 7; do
		n="Wan_PVC${p}_Entry${e}"
		s=`g $n ServiceList`
		set_value "$s" || continue
		[ "`g $n Active`" = Yes ] || continue
		mode=`g $n WanMode`
		m=`expr "$mode" : '\(.\)'`
		spec="`g $n tr69_wanidx`.`g $n tr69_entryidx`:$s:$m:`g $n VLANID`:`g $n IFIdx`"
		if [ -n "$wans" ]; then wans="$wans,$spec"; else wans="$spec"; fi
		if [ "$s" = TR069 ] && [ -z "$vid" ]; then
			vid=`g $n VLANID`
			mac=`ifconfig nas${p}_${e} 2>/dev/null | sed -n 's/.*HWaddr \([0-9A-Fa-f:]*\).*/\1/p'`
		fi
	done
done

D=DeviceInfo_devParaDynamic
S=DeviceInfo_devParaStatic
C=Cwmp_Entry
echo "# install.rsc values from `g $S ModelName` `g $S CustomerSWVersion` (keep private)"
echo ":local tr069VlanId    ${vid:-REPLACE_NO_TR069_WAN}"
echo ":local tr069Mac       \"${mac:-REPLACE_WITH_TR069_WAN_MAC}\""
echo ":local acsUrl         \"`g $C acsUrl`\""
echo ":local acsUser        \"`g $C acsUserName`\""
echo ":local connreqUser    \"`g $C conReqUserName`\""
echo ":local connreqPort    \"`g $C conReqPort`\""
echo ":local connreqPath    \"`g $C conReqPath`\""
echo ":local periodicSec    \"`g $C periodInterval`\""
echo ":local manufacturer   \"`g $S Manufacturer`\""
echo ":local oui            \"`g $D ManufacturerOUI`\""
echo ":local productClass   \"`g $D ProductClass`\""
echo ":local serialNumber   \"`g $D SerialNum`\""
echo ":local hwVersion      \"`g $S CustomerHWVersion`\""
echo ":local swVersion      \"`g $S CustomerSWVersion`\""
echo ":local wansSpec       \"$wans\""
[ "`g $C periodActive`" = Yes ] || echo "# note: periodic inform is off on the ONT (periodActive=`g $C periodActive`)"
[ "`g $C CwmpTR181`" = No ] || echo "# note: the ONT uses the TR-181 data model; odi-gpon-cwmp speaks TR-098 only"
echo "# acsSubnet: see the README (the DNS servers of the TR-069 VLAN lease)"
echo "# Passwords, for /container envs over SSH:"
echo "/container envs add list=cwmp-envs key=CWMP_ACS_PASSWORD value=\"`g $C acsPassword`\""
echo "/container envs add list=cwmp-envs key=CWMP_CONNREQ_PASSWORD value=\"`g $C conReqPassword`\""
