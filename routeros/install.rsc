# RouterOS 7 setup for odi-gpon-cwmp (TR-069 client + GPON history dashboard).
#
# Edit the placeholders below before importing. Passwords are intentionally NOT
# in this file: add CWMP_ACS_PASSWORD and CWMP_CONNREQ_PASSWORD to cwmp-envs
# over SSH after importing, then start the container.
#
# Idempotent: every object is looked up by name or comment and created only if
# missing; existing ones are updated to the values below. Re-import after
# changing a value to apply it. An existing container is left as it is (see
# "Upgrading" in the README), and container env changes apply on the next
# container restart.
#
# Assumes:
#   - Your GPON SFP stick is in $sfpIface (e.g. sfp-sfpplus1) and its telemetry
#     JSON endpoint (marfillaster/odi-gpon-fw-mod) is reachable at $stickUrl.
#   - Your LAN bridge is $lanBridge (e.g. bridge) and the container's static IP
#     ($containerCidr) is outside the LAN DHCP pool.
#   - External/USB storage is mounted at $storageRoot (e.g. usb1-part2) and the
#     container's root dir and data live there.
#   - The image comes from Docker Hub ($remoteImage): the router must resolve
#     and reach registry-1.docker.io. Or set $remoteImage to "" and upload a tar
#     you built to "$storageRoot/$tarFile".

# ---- User configuration (edit these) -----------------------------------------
:local storageRoot    "usb1-part2"
:local remoteImage    "docker.io/marfillaster/odi-gpon-cwmp:v1"
:local tarFile        "odi-gpon-cwmp-v1.tar"
:local lanBridge      "bridge"
:local containerCidr  "192.168.88.5/24"
:local containerIp    "192.168.88.5"
:local gatewayIp      "192.168.88.1"
:local dnsServer      "192.168.88.1"
:local lanDnsName     "cwmp.lan"

# SFP & WAN interfaces on RouterOS
:local sfpIface       "sfp-sfpplus1"
:local wanVlanIface   "wan-vlan"
:local wanDhcpClient  "client1"
:local stickUrl       "http://192.168.1.1:8080/"

# ISP TR-069 management VLAN (from your stock ONT config).
# acsSubnet: the subnet the ACS hostname and the management DNS servers sit in,
# as resolved through the TR-069 VLAN's DHCP-provided DNS (192.0.2.0/24 is a
# documentation placeholder).
:local tr069VlanId    100
:local tr069Mac       "02:00:00:00:00:01"
:local acsSubnet      "192.0.2.0/24"

# Non-secret CWMP identity & settings (from your stock ONT romfile / reservearea).
# Identity values below are the Skyworth GN630V example; replace every one
# with your own ONT's values.
:local acsUrl         "http://acs.example.invalid/"
:local acsUser        "REPLACE_WITH_ACS_USERNAME"
:local connreqUser    "REPLACE_WITH_ONT_SERIAL"
:local connreqPort    "7547"
:local connreqPath    "/tr69"
:local periodicSec    "3600"
:local manufacturer   "SKYWORTH"
:local oui            "001A9A"
:local productClass   "GN630V"
:local serialNumber   "REPLACE_WITH_ONT_SERIAL"
:local hwVersion      "V1.0"
:local swVersion      "V1.0.0.1"
:local wansSpec       "1.1:TR069:R:100:1,2.1:INTERNET:R:10:2"
# ------------------------------------------------------------------------------

:if ([:typeof [:find ($acsUser . $connreqUser . $serialNumber) "REPLACE_WITH"]] = "num") do={
  :error "install.rsc: replace the REPLACE_WITH_* placeholders before importing"
}

# 1. TR-069 VLAN terminated by RouterOS in its own routing table (tr069)
:if ([:len [/interface vlan find name=tr069-vlan]] = 0) do={
  /interface vlan add name=tr069-vlan interface=$sfpIface vlan-id=$tr069VlanId comment="ISP TR-069 VLAN"
} else={
  /interface vlan set [find name=tr069-vlan] interface=$sfpIface vlan-id=$tr069VlanId
}
:if ([:len [/interface bridge find name=br-mgmt]] = 0) do={
  /interface bridge add name=br-mgmt auto-mac=no admin-mac=$tr069Mac comment="TR-069 VLAN bridge (stock CPE MAC)"
} else={
  /interface bridge set [find name=br-mgmt] auto-mac=no admin-mac=$tr069Mac
}
:if ([:len [/interface bridge port find interface=tr069-vlan]] = 0) do={
  /interface bridge port add bridge=br-mgmt interface=tr069-vlan
} else={
  /interface bridge port set [find interface=tr069-vlan] bridge=br-mgmt
}
:if ([:len [/routing table find name=tr069]] = 0) do={
  /routing table add name=tr069 fib comment="TR-069 VLAN default route"
}
:if ([:len [/ip dhcp-client find name=tr069-client]] = 0) do={
  /ip dhcp-client add name=tr069-client interface=br-mgmt use-peer-dns=no use-peer-ntp=no add-default-route=yes default-route-tables=tr069 comment="TR-069 VLAN lease (default only in table tr069)"
} else={
  /ip dhcp-client set [find name=tr069-client] interface=br-mgmt use-peer-dns=no use-peer-ntp=no add-default-route=yes default-route-tables=tr069
}
:if ([:len [/routing rule find comment="ISP ACS and management DNS via TR-069 VLAN"]] = 0) do={
  /routing rule add dst-address=$acsSubnet action=lookup-only-in-table table=tr069 comment="ISP ACS and management DNS via TR-069 VLAN"
} else={
  /routing rule set [find comment="ISP ACS and management DNS via TR-069 VLAN"] dst-address=$acsSubnet action=lookup-only-in-table table=tr069
}

# 2. Container veth on the LAN bridge (static IP) + optional .lan DNS name
:if ([:len [/interface veth find name=veth-cwmp]] = 0) do={
  /interface veth add name=veth-cwmp address=$containerCidr gateway=$gatewayIp comment="TR-069 client and GPON dashboard container"
} else={
  /interface veth set [find name=veth-cwmp] address=$containerCidr gateway=$gatewayIp
}
:if ([:len [/interface bridge port find interface=veth-cwmp]] = 0) do={
  /interface bridge port add bridge=$lanBridge interface=veth-cwmp
} else={
  /interface bridge port set [find interface=veth-cwmp] bridge=$lanBridge
}
:local dnsComment "TR-069 client and GPON dashboard (odi-gpon-cwmp)"
:if ([:len $lanDnsName] = 0) do={
  /ip dns static remove [find comment=$dnsComment]
} else={
  :if ([:len [/ip dns static find comment=$dnsComment]] = 0) do={
    /ip dns static add name=$lanDnsName type=A address=$containerIp comment=$dnsComment
  } else={
    /ip dns static set [find comment=$dnsComment] name=$lanDnsName address=$containerIp
  }
}

# 3. NAT & firewall for TR-069 VLAN
#    - Outbound container traffic to the ACS subnet masquerades as the VLAN lease
#    - Inbound ACS connection requests on tcp/$connreqPort forward to the container
#    - All other new inbound traffic from br-mgmt is dropped
:if ([:len [/ip firewall nat find comment="cwmp container -> ACS via TR-069 VLAN"]] = 0) do={
  /ip firewall nat add chain=srcnat src-address=$containerIp out-interface=br-mgmt action=masquerade comment="cwmp container -> ACS via TR-069 VLAN"
} else={
  /ip firewall nat set [find comment="cwmp container -> ACS via TR-069 VLAN"] src-address=$containerIp out-interface=br-mgmt
}
:if ([:len [/ip firewall nat find comment="TR-069 connection requests -> cwmp container"]] = 0) do={
  /ip firewall nat add chain=dstnat in-interface=br-mgmt protocol=tcp dst-port=$connreqPort action=dst-nat to-addresses=$containerIp to-ports=$connreqPort comment="TR-069 connection requests -> cwmp container"
} else={
  /ip firewall nat set [find comment="TR-069 connection requests -> cwmp container"] in-interface=br-mgmt dst-port=$connreqPort to-addresses=$containerIp to-ports=$connreqPort
}
# Placed before the defconf "drop all from WAN not DSTNATed" rule when that
# rule exists; otherwise appended (move it above your own WAN drop rules).
:if ([:len [/ip firewall filter find comment="TR-069 VLAN: nothing in except forwarded connection requests"]] = 0) do={
  :local anchor [/ip firewall filter find comment="defconf: drop all from WAN not DSTNATed"]
  :if ([:len $anchor] > 0) do={
    /ip firewall filter add chain=forward in-interface=br-mgmt connection-state=new connection-nat-state=!dstnat action=drop comment="TR-069 VLAN: nothing in except forwarded connection requests" place-before=[:pick $anchor 0]
  } else={
    /ip firewall filter add chain=forward in-interface=br-mgmt connection-state=new connection-nat-state=!dstnat action=drop comment="TR-069 VLAN: nothing in except forwarded connection requests"
    :put "odi-gpon-cwmp: defconf WAN drop rule not found; the TR-069 VLAN drop rule was appended to the filter table: move it above your WAN accept rules"
  }
}

# 4. Persistent data directory & mount (/data -> state.txt + gpon/ history)
:if ([:len [/file find name="$storageRoot/cwmp"]] = 0) do={ /file add name="$storageRoot/cwmp" type=directory }
:if ([:len [/file find name="$storageRoot/cwmp/gpon"]] = 0) do={ /file add name="$storageRoot/cwmp/gpon" type=directory }
:if ([:len [/file find name="$storageRoot/cwmp/state.txt"]] = 0) do={ /file add name="$storageRoot/cwmp/state.txt" contents="" }
:if ([:len [/container mounts find list=cwmp-mounts dst="/data"]] = 0) do={
  /container mounts add list=cwmp-mounts src="/$storageRoot/cwmp" dst=/data
} else={
  /container mounts set [find list=cwmp-mounts dst="/data"] src="/$storageRoot/cwmp"
}

# 5. Minute-by-minute runtime state writer for cwmpd
:local stateSrc ( \
  ":local o \"\"\n" . \
  ":local c [/ip dhcp-client find where name=\"tr069-client\"]\n" . \
  ":if ([:len \$c] > 0 && [/ip dhcp-client get \$c status] = \"bound\") do={\n" . \
  "  :local a [/ip dhcp-client get \$c address]\n" . \
  "  :set o (\$o . \"mgmt_ip=\" . [:pick \$a 0 [:find \$a \"/\"]] . \"\\n\")\n" . \
  "  :set o (\$o . \"dns=\" . [/ip dhcp-client get \$c primary-dns] . \",\" . [/ip dhcp-client get \$c secondary-dns] . \"\\n\")\n" . \
  "}\n" . \
  ":local w [/ip dhcp-client find where name=\"$wanDhcpClient\"]\n" . \
  ":if ([:len \$w] > 0 && [/ip dhcp-client get \$w status] = \"bound\") do={\n" . \
  "  :local a [/ip dhcp-client get \$w address]\n" . \
  "  :set o (\$o . \"wan_ip=\" . [:pick \$a 0 [:find \$a \"/\"]] . \"\\n\")\n" . \
  "}\n" . \
  ":local i [/interface find where name=\"$wanVlanIface\"]\n" . \
  ":if ([:len \$i] > 0) do={\n" . \
  "  :set o (\$o . \"wan_rx=\" . [/interface get \$i rx-byte] . \"\\nwan_tx=\" . [/interface get \$i tx-byte] . \"\\n\")\n" . \
  "}\n" . \
  ":foreach l in=[/ip dhcp-server lease find where status=\"bound\"] do={\n" . \
  "  :set o (\$o . \"host=\" . [/ip dhcp-server lease get \$l mac-address] . \" \" . [/ip dhcp-server lease get \$l address] . \" \" . [/ip dhcp-server lease get \$l host-name] . \"\\n\")\n" . \
  "}\n" . \
  "/file set [find where name=\"$storageRoot/cwmp/state.txt\"] contents=\$o\n" \
)
:if ([:len [/system script find name=cwmp-state]] = 0) do={
  /system script add name=cwmp-state policy=read,write,test source=$stateSrc
} else={
  /system script set [find name=cwmp-state] policy=read,write,test source=$stateSrc
}
:if ([:len [/system scheduler find name=cwmp-state]] = 0) do={
  /system scheduler add name=cwmp-state interval=1m start-time=startup on-event=cwmp-state policy=read,write,test comment="state file for the cwmp container"
}

# 6. Container environment list (non-secret values; passwords are added by hand)
:local envs { \
  "CWMP_ACS_URL"=$acsUrl; "CWMP_ACS_USERNAME"=$acsUser; \
  "CWMP_CONNREQ_USERNAME"=$connreqUser; "CWMP_CONNREQ_PORT"=$connreqPort; "CWMP_CONNREQ_PATH"=$connreqPath; \
  "CWMP_PERIODIC_INTERVAL"=$periodicSec; \
  "CWMP_MANUFACTURER"=$manufacturer; "CWMP_OUI"=$oui; "CWMP_PRODUCT_CLASS"=$productClass; \
  "CWMP_SERIAL"=$serialNumber; "CWMP_HARDWARE_VERSION"=$hwVersion; "CWMP_SOFTWARE_VERSION"=$swVersion; \
  "CWMP_WANS"=$wansSpec; "CWMP_STICK_URL"=$stickUrl; "CWMP_STATE_FILE"="/data/state.txt" \
}
:foreach k,v in=$envs do={
  :local e [/container envs find where list=cwmp-envs key=$k]
  :if ([:len $e] = 0) do={
    /container envs add list=cwmp-envs key=$k value=$v
  } else={
    /container envs set $e value=$v
  }
}

# 7. Create the container if it does not exist (start it only after adding the
#    two password envs)
:if ([:len [/container find name=odi-gpon-cwmp]] = 0) do={
  :if ([:len $remoteImage] > 0) do={
    /container add remote-image=$remoteImage interface=veth-cwmp envlists=cwmp-envs mountlists=cwmp-mounts root-dir="/$storageRoot/odi-gpon-cwmp" hostname=cwmp dns=$dnsServer logging=yes start-on-boot=yes name=odi-gpon-cwmp comment="TR-069 client and GPON dashboard"
    :put "odi-gpon-cwmp: container added from $remoteImage; it downloads and extracts in the background"
  } else={
    /container add file="$storageRoot/$tarFile" interface=veth-cwmp envlists=cwmp-envs mountlists=cwmp-mounts root-dir="/$storageRoot/odi-gpon-cwmp" hostname=cwmp dns=$dnsServer logging=yes start-on-boot=yes name=odi-gpon-cwmp comment="TR-069 client and GPON dashboard"
    :put "odi-gpon-cwmp: container added from $storageRoot/$tarFile; it extracts in the background"
  }
} else={
  :put "odi-gpon-cwmp: container already exists, left unchanged (restart it to apply env changes)"
}
:foreach k in={"CWMP_ACS_PASSWORD"; "CWMP_CONNREQ_PASSWORD"} do={
  :if ([:len [/container envs find where list=cwmp-envs key=$k]] = 0) do={
    :put "odi-gpon-cwmp: add $k to cwmp-envs before starting the container"
  }
}
