#!/usr/bin/env bash
# =============================================================================
# 44SACF Project 1 - Live Check Script  (v1.0)
#
# Run this ON YOUR EC2 INSTANCE, after Task 2 is complete and BEFORE your
# sandbox session ends:
#
#     bash p1check.sh <YourStudentID>
#
# What it does (read-only, no sudo needed):
#   1. Reads your instance's identity document and its AWS signatures from the
#      instance metadata service (169.254.169.254). These are signed by AWS.
#   2. Reads your public IP (your Elastic IP) from the metadata service.
#   3. Requests your site at http://<public IP>/ and records the HTTP status
#      and page title.
#   4. Tries to connect to port 3306 on your public IP.
#   5. Checks whether httpd and mariadb are running.
#
# It changes nothing on your instance. Its only output is the file
#   ~/p1check_<YourStudentID>.txt
# which you submit on Brightspace. Do not edit that file.
# =============================================================================

VERSION="1.0"
IMDS="http://169.254.169.254"

# ---------- arguments ----------
if [ $# -ne 1 ]; then
  echo "Usage: bash p1check.sh <YourStudentID>"
  exit 1
fi
SID=$(echo "$1" | tr '[:lower:]' '[:upper:]')
if ! [[ "$SID" =~ ^[A-Z0-9]{4,20}$ ]]; then
  echo "Student ID should contain only letters and digits (you entered: $1)"
  exit 1
fi
OUT="$HOME/p1check_${SID}.txt"

# ---------- helpers ----------
TOKEN=$(curl -s -m 5 -X PUT "$IMDS/latest/api/token" \
          -H "X-aws-ec2-metadata-token-ttl-seconds: 300" 2>/dev/null)
imds() {
  if [ -n "$TOKEN" ]; then
    curl -s -f -m 5 -H "X-aws-ec2-metadata-token: $TOKEN" "$IMDS/latest/$1" 2>/dev/null
  else
    curl -s -f -m 5 "$IMDS/latest/$1" 2>/dev/null
  fi
}
json_field() {  # json_field <json> <key>
  printf '%s' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" | head -n1
}
page_title() {  # page_title <file>
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" <<'PY'
import html, re, sys
try:
    data = open(sys.argv[1], encoding="utf-8", errors="replace").read()
    m = re.search(r"<title[^>]*>(.*?)</title>", data, re.I | re.S)
    print(html.unescape(" ".join(m.group(1).split())) if m else "")
except Exception:
    print("")
PY
  else
    tr -d '\n' < "$1" | sed -n 's/.*<title[^>]*>\([^<]*\)<\/title>.*/\1/Ip' | head -n1
  fi
}
wrap64() { tr -d ' \r\n' | fold -w 64; echo; }

echo "44SACF Project 1 live check v$VERSION - please wait (about 15 seconds)..."

# ---------- 1. identity document and signatures ----------
DOC=$(imds dynamic/instance-identity/document)
SIG_PKCS7=$(imds dynamic/instance-identity/pkcs7)
SIG_RSA2048=$(imds dynamic/instance-identity/rsa2048)
if [ -z "$DOC" ] || { [ -z "$SIG_PKCS7" ] && [ -z "$SIG_RSA2048" ]; }; then
  echo
  echo "ERROR: could not read the instance metadata service."
  echo "This script must be run ON your EC2 instance (e.g. via EC2 Instance Connect),"
  echo "not on your own computer or in CloudShell."
  exit 2
fi
INSTANCE_ID=$(json_field "$DOC" instanceId)
ACCOUNT_ID=$(json_field "$DOC" accountId)
REGION=$(json_field "$DOC" region)
PENDING=$(json_field "$DOC" pendingTime)

# ---------- 2. public IP ----------
PUBIP=$(imds meta-data/public-ipv4)

# ---------- 3. HTTP via public IP, and locally ----------
TMPB=$(mktemp)
HTTP_CODE="none"; REDIR=""; TITLE=""
if [ -n "$PUBIP" ]; then
  RES=$(curl -s -m 10 -o "$TMPB" -w '%{http_code} %{redirect_url}' "http://$PUBIP/" 2>/dev/null)
  HTTP_CODE=${RES%% *}; REDIR=${RES#* }
  [ "$REDIR" = "$RES" ] && REDIR=""
  [ "$HTTP_CODE" = "000" ] && HTTP_CODE="none"
  [ "$HTTP_CODE" = "200" ] && TITLE=$(page_title "$TMPB")
fi
LOCAL_CODE=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1/" 2>/dev/null)
[ "$LOCAL_CODE" = "000" ] && LOCAL_CODE="none"
rm -f "$TMPB"

# ---------- 4. port 3306 via public IP ----------
P3306="not tested (no public IP)"
if [ -n "$PUBIP" ]; then
  timeout 5 bash -c "exec 3<>/dev/tcp/$PUBIP/3306" >/dev/null 2>&1
  case $? in
    0)   P3306="OPEN" ;;
    124) P3306="CLOSED (timed out)" ;;
    *)   P3306="CLOSED (refused)" ;;
  esac
fi
LISTEN3306=$(ss -tln 2>/dev/null | awk '$4 ~ /:3306$/ {print $4}' | paste -sd' ' -)
[ -z "$LISTEN3306" ] && LISTEN3306="not listening"

# ---------- 5. services ----------
SVC_HTTPD=$(systemctl is-active httpd 2>/dev/null); [ -z "$SVC_HTTPD" ] && SVC_HTTPD="unknown"
SVC_DB=$(systemctl is-active mariadb 2>/dev/null);  [ -z "$SVC_DB" ] && SVC_DB="unknown"

# ---------- summary ----------
NOW_UTC=$(date -u '+%Y-%m-%d %H:%M:%S UTC')
NOW_SGT=$(TZ=Asia/Singapore date '+%Y-%m-%d %H:%M:%S SGT')
SUMMARY=()
add() { SUMMARY+=("$1"); }
if [ -z "$PUBIP" ]; then
  add "[FAIL] Instance has no public IP. Associate your Elastic IP."
elif [ "$HTTP_CODE" = "200" ]; then
  add "[PASS] Site responds on public IP $PUBIP (HTTP 200)"
elif [ "$HTTP_CODE" = "none" ] && [ "$LOCAL_CODE" != "none" ]; then
  add "[FAIL] Site works on the instance but not via $PUBIP. Check the inbound HTTP (80) rule."
elif [ "$HTTP_CODE" = "none" ]; then
  add "[FAIL] No response on port 80. Is httpd running?"
else
  add "[FAIL] Site on $PUBIP returned HTTP $HTTP_CODE"
fi
if [ -n "$REDIR" ]; then
  RHOST=$(printf '%s' "$REDIR" | sed -E 's#^[a-zA-Z]+://([^/:]+).*#\1#')
  if [ "$RHOST" != "$PUBIP" ]; then
    add "[FAIL] Site redirects to $RHOST, not your EIP. Fix the WordPress/Site Address (Settings > General)."
  else
    add "[FAIL] Site redirects to $REDIR. Is the WordPress installation finished?"
  fi
fi
if [ -n "$TITLE" ]; then
  add "[INFO] Site title: $TITLE"
elif [ "$HTTP_CODE" = "200" ]; then
  add "[WARN] Page has no title. Is this your WordPress site?"
fi
case "$P3306" in
  OPEN)                 add "[FAIL] Port 3306 is reachable on your public IP. Remove that inbound rule." ;;
  "CLOSED (timed out)") add "[PASS] Port 3306 not reachable on your public IP" ;;
  "CLOSED (refused)")   add "[WARN] Port 3306 refused rather than blocked. Your security group may allow 3306." ;;
esac
[ "$SVC_HTTPD" = "active" ] && add "[PASS] httpd running" || add "[FAIL] httpd is $SVC_HTTPD"
[ "$SVC_DB" = "active" ]    && add "[PASS] mariadb running" || add "[FAIL] mariadb is $SVC_DB"

# ---------- write output file ----------
{
  echo "#### 44SACF PROJECT 1 LIVE CHECK v$VERSION ####"
  echo "student_id    : $SID"
  echo "run_time_sgt  : $NOW_SGT"
  echo "run_time_utc  : $NOW_UTC"
  echo "instance_id   : $INSTANCE_ID"
  echo "account_id    : $ACCOUNT_ID"
  echo "region        : $REGION"
  echo "launched_utc  : $PENDING"
  echo "public_ip     : ${PUBIP:-none}"
  echo "http_on_ip    : $HTTP_CODE"
  echo "redirect_to   : ${REDIR:--}"
  echo "site_title    : ${TITLE:--}"
  echo "http_local    : $LOCAL_CODE"
  echo "port_3306_ip  : $P3306"
  echo "listen_3306   : $LISTEN3306"
  echo "svc_httpd     : $SVC_HTTPD"
  echo "svc_mariadb   : $SVC_DB"
  echo "---- SUMMARY ----"
  printf '%s\n' "${SUMMARY[@]}"
  if [ -n "$SIG_RSA2048" ]; then
    echo "-----BEGIN RSA2048-----"; printf '%s' "$SIG_RSA2048" | wrap64; echo "-----END RSA2048-----"
  fi
  if [ -n "$SIG_PKCS7" ]; then
    echo "-----BEGIN PKCS7-----"; printf '%s' "$SIG_PKCS7" | wrap64; echo "-----END PKCS7-----"
  fi
  echo "#### END ####"
} | sed '/^$/d' > "$OUT"

# ---------- screen output ----------
echo
echo "================ 44SACF PROJECT 1 LIVE CHECK ================"
echo " Student ID : $SID"
echo " Run at     : $NOW_SGT"
echo " Instance   : $INSTANCE_ID   Public IP: ${PUBIP:-none}"
echo "-------------------------------------------------------------"
printf ' %s\n' "${SUMMARY[@]}"
echo "============================================================="
echo
echo "1. Take a screenshot of the box above for your report."
echo "2. Run:  cat $OUT"
echo "   Copy ALL of the output into a text file named p1check_${SID}.txt"
echo "   on your computer and upload it to Brightspace. Do not edit it."
if printf '%s\n' "${SUMMARY[@]}" | grep -q '^\[FAIL\]'; then
  echo
  echo "Some checks FAILED. Fix them, then run this script again."
fi
