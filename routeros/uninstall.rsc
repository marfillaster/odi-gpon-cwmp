# Remove the odi-gpon-cwmp container and all RouterOS resources created by install.rsc.
# Persistent history under <storageRoot>/cwmp/ is left on disk in case you want to keep it.
# Safe to run more than once: anything already gone is skipped.

:local c [/container find name=odi-gpon-cwmp]
:if ([:len $c] > 0) do={
  :do { /container stop $c } on-error={}
  # "running" turns false while the container is still stopping, and remove
  # fails until it has stopped: retry the remove for up to 30 s.
  :local removed false
  :local n 0
  :while (!$removed && $n < 30) do={
    :do { /container remove $c; :set removed true } on-error={ :delay 1s; :set n ($n + 1) }
  }
  :if (!$removed) do={ :error "odi-gpon-cwmp did not stop within 30 s; remove it by hand and run this again" }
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
