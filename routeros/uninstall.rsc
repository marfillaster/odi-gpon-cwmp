# Remove the odi-gpon-cwmp container and all RouterOS resources created by install.rsc.
# Persistent history under <storageRoot>/cwmp/ is left on disk in case you want to keep it.

/container stop [find name=odi-gpon-cwmp]
:delay 5s
/container remove [find name=odi-gpon-cwmp]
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
/routing rule remove [find table=tr069]
/ip dhcp-client remove [find name=tr069-client]
/routing table remove [find name=tr069]
/interface bridge port remove [find interface=tr069-vlan]
/interface bridge remove [find name=br-mgmt]
/interface vlan remove [find name=tr069-vlan]
