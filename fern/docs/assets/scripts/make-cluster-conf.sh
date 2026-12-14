#!/usr/bin/env bash
#
# Mirrored from the jambonz packer repo (packaging/make-cluster-conf.sh) for
# download from docs.jambonz.org. Edit it there first, then copy it here.
#
# make-cluster-conf.sh — generate a single jambonz cluster install.conf.
#
# Run this on your laptop. It prompts for the handful of per-cluster values,
# auto-generates all the shared secrets, and writes ONE install.conf containing
# everything every host needs. Copy that file to /etc/jambonz/install.conf on
# every host in the cluster, then install each host's role package — the
# package's post-install reads the file and configures the host for its role.
#
# Why one file works for every host:
#   - Each host auto-detects its OWN IP (via jambonz-ip), so no per-host IP is
#     stored here — only the shared subnet CIDR.
#   - jambonz-configure applies only the keys relevant to the host's --role, so
#     keys for other roles sitting in the file are simply ignored.
#
# Usage:  ./make-cluster-conf.sh [output-file]      (default: ./install.conf)
#
set -euo pipefail

OUT="${1:-install.conf}"

command -v openssl >/dev/null || { echo "ERROR: openssl is required" >&2; exit 1; }
gen() { openssl rand -hex 24; }

ask() {   # ask <VAR> <prompt> [default]
  local __var="$1" __prompt="$2" __def="${3:-}" __val=""
  if [ -n "$__def" ]; then
    read -rp "  ${__prompt} [${__def}]: " __val || true
    __val="${__val:-$__def}"
  else
    read -rp "  ${__prompt}: " __val || true
  fi
  printf -v "$__var" '%s' "$__val"
}
asksecret() {   # asksecret <VAR> <prompt>
  local __var="$1" __prompt="$2" __val=""
  read -rsp "  ${__prompt}: " __val || true; echo
  printf -v "$__var" '%s' "$__val"
}

echo "=== jambonz cluster install.conf generator ==="
echo

ask TOPO "Topology (medium or large)" "large"
case "$TOPO" in medium|large) ;; *) echo "ERROR: topology must be 'medium' or 'large'" >&2; exit 1;; esac

echo
echo "-- public IP addressing (how SIP/RTP hosts reach carriers) --"
echo "   dual   = separate private + public NICs"
echo "   public = one interface, holds the public IP"
echo "   nat    = one private NIC, public IP mapped externally (detected via ipify)"
echo "   auto   = detect per host"
ask IPMODE "IP mode (auto / dual / public / nat)" "auto"
case "$IPMODE" in auto|dual|public|nat) ;; *) echo "ERROR: ip mode must be auto, dual, public or nat" >&2; exit 1;; esac

echo
echo "-- hosts (private IPs) --"
ask DB_IP  "DB host IP (MySQL + Redis)"
ask WEB_IP "web host IP (portal / REST API)"
if [ "$TOPO" = large ]; then
  ask MON_IP "monitoring host IP (Grafana / InfluxDB / HOMER)"
  ask RTP_IP "sbc-rtp host IP (rtpengine)"
else
  MON_IP="$WEB_IP"   # medium: web + monitoring are the same host
  RTP_IP=""          # medium: combined SBC uses its own local rtpengine
fi
ask CIDR "Private subnet CIDR (all hosts)" "10.0.0.0/24"
ask REC_IP "dedicated recording host IP (blank = run the uploader on the web host)" ""

echo
echo "-- external database --"
asksecret DB_PW "DB password for user 'admin' on database 'jambones'"

echo
echo "-- portal domain (optional; leave blank to serve on the host IP) --"
ask PORTAL   "Portal domain (e.g. example.com)" ""

# ---- auto-generate the shared secrets ------------------------------------
ENC=$(gen); JWT=$(gen); AUTH=$(gen); RECWS=$(gen)
HOMER_PW=$(gen); HOMER_JWT=$(gen); HEPLIFY_PW=$(gen)

umask 177   # the file holds secrets
{
  echo "# jambonz cluster install.conf — generated $(date -u +%FT%TZ) (${TOPO} topology)"
  echo "# Copy to /etc/jambonz/install.conf on EVERY host, then install the role package."
  echo "# Each host auto-detects its own IP; the package's --role selects what applies."
  echo
  echo "# --- shared: datastores + API (every host) ---"
  echo "JAMBONES_MYSQL_HOST=${DB_IP}"
  echo "JAMBONES_MYSQL_PORT=3306"
  echo "JAMBONES_MYSQL_USER=admin"
  echo "JAMBONES_MYSQL_DATABASE=jambones"
  echo "JAMBONES_MYSQL_PASSWORD=${DB_PW}"
  echo "JAMBONES_REDIS_HOST=${DB_IP}"
  echo "JAMBONES_REDIS_PORT=6379"
  echo "JAMBONES_API_BASE_URL=http://${WEB_IP}/api/v1"
  echo "JAMBONES_NETWORK_CIDR=${CIDR}"
  echo "JAMBONES_TIME_SERIES_HOST=${MON_IP}"
  echo "JAMBONES_IP_MODE=${IPMODE}"
  echo
  echo "# --- shared secrets (identical on every host) ---"
  echo "ENCRYPTION_SECRET=${ENC}"
  echo "JWT_SECRET=${JWT}"
  echo "AUTHENTICATION_KEY=${AUTH}"
  echo "JAMBONZ_RECORD_WS_PASSWORD=${RECWS}"
  echo
  echo "# --- web / portal (applied on the web role) ---"
  echo "# TLS is set up separately with certbot (see the runbook); no LE email here."
  echo "JAMBONES_PORTAL_DOMAIN=${PORTAL}"
  echo "HOMER_BASE_URL=http://${MON_IP}:9080"
  echo "JAMBONES_GRAFANA_HOST=${MON_IP}"
  echo
  echo "# --- HOMER / SIP-capture secrets (web + monitoring roles) ---"
  echo "HOMER_API_PASSWORD=${HOMER_PW}"
  echo "HOMER_API_JWT_SECRET=${HOMER_JWT}"
  echo "HEPLIFY_DB_PASSWORD=${HEPLIFY_PW}"
  echo
  echo
  echo "# --- recording tier: feature-server streams call recordings here ---"
  echo "# The web host always runs upload-recordings; set this to a dedicated"
  echo "# recording host to offload uploads there instead (defaults to the web host)."
  echo "JAMBONZ_RECORD_WS_BASE_URL=ws://${REC_IP:-$WEB_IP}:3017"
  echo
  echo "# --- SBC signalling (applied on the sbc-sip role) ---"
  echo "JAMBONES_HEP_SERVER=${MON_IP}:9060"
  if [ -n "$RTP_IP" ]; then
    echo "JAMBONES_RTPENGINES=${RTP_IP}:22222"
  else
    echo "# JAMBONES_RTPENGINES unset — a combined SBC uses its local rtpengine"
  fi
} > "$OUT"
chmod 600 "$OUT"

echo
echo "✓ wrote ${OUT} (mode 600) for a ${TOPO} cluster."
echo
echo "Next: copy it to every host, e.g."
REC_HOST=""; [ -n "$REC_IP" ] && REC_HOST=" ${REC_IP}"   # only a dedicated recording host
if [ "$TOPO" = large ]; then
  echo "  for h in ${WEB_IP} ${MON_IP} ${RTP_IP} <fs-ip> <sip-ip>${REC_HOST}; do"
else
  echo "  for h in ${WEB_IP} <fs-ip> <sbc-ip>${REC_HOST}; do"
fi
echo "    scp ${OUT} root@\$h:/etc/jambonz/install.conf"
echo "  done"
echo "(each host needs jambonz-common installed first, so /etc/jambonz exists)."
