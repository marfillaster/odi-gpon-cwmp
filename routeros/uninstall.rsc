# Remove the odi-gpon-cwmp container and all RouterOS resources created by install.rsc.
# Persistent history under <storageRoot>/cwmp/ is left on disk in case you want to keep it.
# Safe to run more than once: anything already gone is skipped.

:local c [/container find name=odi-gpon-cwmp]
:if ([:len $c] > 0) do={
  :if ([/container get $c running]) do={
    /container stop $c
    :local n 0
    :while ([/container get $c running] && $n < 30) do={ :delay 1s; :set n ($n + 1) }
  }
  /container remove $c
}
/system scheduler remove [find name=cwmp-state]
/system script remove [find name=cwmp-state]
/container envs remove [find list=cwmp-envs]
/container mounts remove [find list=cwmp-mounts]
/ip firewall filter remove [find comment="TR-069 VLAN: nothing in except forwarded connection requests"]
/ip firewall nat remove [find comment="cwmp container -> ACS via TR-069 VLAN"]
/ip firewall nat remove [find comment="TR-069 connection requests -> cwmp container"]
/ip dns static remove [find comment="TR-069 client and GPON dashboard (odi-gpon-cwmp)"]
/interface bridge port remove [find interface=veth-cwmp]
/interface veth remove [find name=veth-cwmp]
/routing rule remove [find comment="ISP ACS and management DNS via TR-069 VLAN"]
/ip dhcp-client remove [find name=tr069-client]
/routing table remove [find name=tr069]
/interface bridge port remove [find interface=tr069-vlan]
/interface bridge remove [find name=br-mgmt]
/interface vlan remove [find name=tr069-vlan]
