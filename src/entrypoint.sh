#!/bin/sh
# RouterOS container entrypoint:
#   - uhttpd on :80: LAN dashboard (TR-069 status/config/RPC log + GPON history);
#   - every 5 min, gpontelemetry samples the stick JSON into /data/gpon
#     (24 h raw + week/month/year rollups);
#   - connection-request listener in the background, CWMP client in front
#     (restarted if it exits).
mkdir -p /tmp/cwmp /data/gpon
export GPON_JSON_URL="${GPON_JSON_URL:-${CWMP_STICK_URL:-http://192.168.1.1:8080/}}"
# uhttpd runs CGI with a clean environment: hand the stick URL to cgi-bin/stick via a file
echo "${CWMP_STICK_URL:-http://192.168.1.1:8080/}" > /tmp/stick-url
export GPON_LOG_ROOT=/data/gpon
( sleep 5; while true; do /usr/bin/gpontelemetry poll >/dev/null 2>&1; sleep 300; done ) &
uhttpd -f -p 0.0.0.0:80 -h /www -x /cgi-bin -t 15 &
ucode /usr/sbin/cwmpd-connreq &
# cwmpd exits on unusable configuration (missing env); keep the container and
# dashboard up so tr069/status.json shows the error, and retry every 5 min.
while true; do
	ucode /usr/sbin/cwmpd
	echo "cwmpd exited ($?), restarting in 300 s" >&2
	sleep 300
done
