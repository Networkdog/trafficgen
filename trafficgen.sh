#!/usr/bin/env bash
# =============================================================================
# trafficgen.sh - Azure VNet Flow Log 데모용 경량 트래픽 발생기
# -----------------------------------------------------------------------------
# 목적:
#   다양한 프로토콜(TCP/UDP/ICMP)과 포트, 다수의 목적지로 소량의 트래픽을
#   발생시켜 VNet Flow Log 가 실제 워크로드처럼 다채롭게 수집되도록 합니다.
#
#   - 비용 안전: 잘 알려진 무료 엔드포인트에서 "소량 다운로드" 위주.
#                업로드(egress)는 매우 작게 제한(기본 2KB).
#   - 의존성 최소: 사실상 bash + ping(iputils) 만으로 동작.
#                 curl/wget/dig/nslookup/nc/sntp 는 "있으면" 활용하고,
#                 없으면 bash 내장 /dev/tcp, /dev/udp 와 glibc getent 로 폴백.
#                 => 대부분의 리눅스 배포판에서 추가 패키지 설치가 거의 불필요.
#   - 설정 간단: trafficgen.conf 파일의 값만 조정(없어도 내장 기본값으로 동작).
#
# 사용법:
#   ./trafficgen.sh                 # 기본 설정 파일(trafficgen.conf) 사용
#   ./trafficgen.sh -c /path/to.conf
#   LOOP=0 ./trafficgen.sh          # 환경변수로 설정 덮어쓰기(1회만 실행)
#   DURATION_SECONDS=120 ./trafficgen.sh   # 120초 동안 실행 후 요약 출력
#
# Azure VM Run Command 실행(권장 - 시간 제한 후 자동 종료 & 결과 요약 출력):
#   az vm run-command invoke -g <RG> -n <VM> --command-id RunShellScript \
#     --scripts @trafficgen.sh --parameters DURATION_SECONDS=120 LOOP=1
#   (파라미터는 스크립트에서 환경변수로 읽혀 무한루프 대신 120초만 실행됩니다.)
# =============================================================================

set -uo pipefail

# ------------------------------- 기본값 --------------------------------------
# stdin 실행(예: curl -fsSL <url> | bash)에서는 BASH_SOURCE 가 비어 있을 수 있다.
# 이 경우에도 안전하게 동작하도록 폴백 처리한다.
_TG_SRC="${BASH_SOURCE[0]:-}"
if [[ -n "$_TG_SRC" && -f "$_TG_SRC" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$_TG_SRC")" && pwd)"
else
  SCRIPT_DIR="$PWD"   # 파이프 실행 시 현재 디렉터리 기준
fi
CONF_FILE="${SCRIPT_DIR}/trafficgen.conf"

# 설정 파일 경로 인자 처리
while getopts ":c:h" opt; do
  case "$opt" in
    c) CONF_FILE="$OPTARG" ;;
    h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "알 수 없는 옵션: -$OPTARG" >&2; exit 1 ;;
  esac
done

# 설정 우선순위: CLI 파라미터(KEY=VALUE) > 환경변수 > conf 파일 > 내장 기본값.
# conf 를 source 하면 conf 값이 셸 변수를 덮어쓰므로, 먼저 "이미 설정된
# 환경변수"를 스냅샷해 두었다가 conf 로드 후 다시 복원하여 환경변수가 이기게 한다.
TG_KEYS=(LOOP DURATION_SECONDS CYCLE_MIN_SECONDS CYCLE_MAX_SECONDS \
         JITTER_MIN_SECONDS JITTER_MAX_SECONDS REQUEST_TIMEOUT \
         DOWNLOAD_MAX_BYTES UPLOAD_MAX_BYTES ENABLE_HTTPS ENABLE_HTTP \
         ENABLE_DNS ENABLE_ICMP ENABLE_NTP ENABLE_UPLOAD ENABLE_DENIED \
         LOG_LEVEL DRY_RUN)

for k in "${TG_KEYS[@]}"; do
  if [[ -n "${!k+x}" ]]; then eval "_TG_ENV_$k=\${$k}"; fi
done

# 설정 파일 로드 (있으면).
if [[ -f "$CONF_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONF_FILE"
fi

# 환경변수 스냅샷 복원(conf 보다 우선).
for k in "${TG_KEYS[@]}"; do
  ev="_TG_ENV_$k"
  if [[ -n "${!ev+x}" ]]; then eval "$k=\${$ev}"; fi
done

# Run Command 파라미터 대응: '--parameters KEY=VALUE' 는 위치 인자로 전달되므로
# KEY=VALUE 형태의 인자를 환경변수로 승격시킨다(최우선 적용).
for arg in "$@"; do
  case "$arg" in
    *=*) export "${arg%%=*}=${arg#*=}" ;;
  esac
done

# 설정 기본값 (conf 에 없을 때 대비)
LOOP="${LOOP:-1}"
# DURATION_SECONDS>0 이면 해당 시간(초) 동안만 실행 후 종료(Run Command 용).
# 0 이면 시간 제한 없음(LOOP 값에 따름).
DURATION_SECONDS="${DURATION_SECONDS:-0}"
CYCLE_MIN_SECONDS="${CYCLE_MIN_SECONDS:-15}"
CYCLE_MAX_SECONDS="${CYCLE_MAX_SECONDS:-45}"
JITTER_MIN_SECONDS="${JITTER_MIN_SECONDS:-1}"
JITTER_MAX_SECONDS="${JITTER_MAX_SECONDS:-5}"
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-8}"
DOWNLOAD_MAX_BYTES="${DOWNLOAD_MAX_BYTES:-100000}"
UPLOAD_MAX_BYTES="${UPLOAD_MAX_BYTES:-2048}"
ENABLE_HTTPS="${ENABLE_HTTPS:-1}"
ENABLE_HTTP="${ENABLE_HTTP:-1}"
ENABLE_DNS="${ENABLE_DNS:-1}"
ENABLE_ICMP="${ENABLE_ICMP:-1}"
ENABLE_NTP="${ENABLE_NTP:-1}"
ENABLE_UPLOAD="${ENABLE_UPLOAD:-1}"
ENABLE_DENIED="${ENABLE_DENIED:-1}"
LOG_LEVEL="${LOG_LEVEL:-normal}"
# DRY_RUN=1 : 실제 네트워크 요청 없이 각 트래픽 로직만 즉시 수행(성공으로 집계).
#            문법/설정/요약 출력을 빠르게 점검할 때 사용(Run Command 사전 점검).
DRY_RUN="${DRY_RUN:-0}"

# --------------------------- 엔드포인트 목록 ---------------------------------
# 잘 알려진 무료/공개 엔드포인트. 목적지 IP 를 다양화해 5-tuple 다양성 확보.

# HTTPS(TCP 443) 소량 다운로드 대상
HTTPS_DOWNLOAD_URLS=(
  "https://speed.cloudflare.com/__down?bytes=${DOWNLOAD_MAX_BYTES}"
  "https://www.google.com/"
  "https://www.microsoft.com/"
  "https://azure.microsoft.com/"
  "https://github.com/"
  "https://raw.githubusercontent.com/torvalds/linux/master/README"
  "https://www.wikipedia.org/"
  "https://www.cloudflare.com/"
  "https://aka.ms/"
  "https://www.debian.org/"
)

# HTTP(TCP 80) 평문 요청 대상
HTTP_URLS=(
  "http://neverssl.com/"
  "http://www.msftconnecttest.com/connecttest.txt"
  "http://ftp.debian.org/debian/README"
  "http://mirror.centos.org/"
  "http://connectivitycheck.gstatic.com/generate_204"
)

# 소량 POST 업로드 대상(egress 최소화). httpbin 계열.
UPLOAD_URLS=(
  "https://httpbin.org/post"
  "https://postman-echo.com/post"
)

# DNS(UDP 53) 리졸버
DNS_RESOLVERS=(
  "1.1.1.1"    # Cloudflare
  "8.8.8.8"    # Google
  "9.9.9.9"    # Quad9
  "208.67.222.222" # OpenDNS
)
# DNS 질의 도메인
DNS_QUERY_NAMES=(
  "www.microsoft.com"
  "azure.microsoft.com"
  "www.google.com"
  "github.com"
  "cloudflare.com"
  "example.com"
)

# ICMP ping 대상
ICMP_TARGETS=(
  "1.1.1.1"
  "8.8.8.8"
  "9.9.9.9"
  "208.67.222.222"
)

# NTP(UDP 123) 시간 서버
NTP_SERVERS=(
  "pool.ntp.org"
  "time.windows.com"
  "time.google.com"
  "time.cloudflare.com"
)

# Deny/실패 플로우 생성용: 응답하지 않을 가능성이 높은 포트로 짧게 연결 시도.
# (RFC 5737 문서화용 IP 대역 + 잘 안 쓰는 포트 조합)
DENIED_TARGETS=(
  "192.0.2.1:9"      # TEST-NET-1, discard 포트
  "198.51.100.1:81"  # TEST-NET-2
  "203.0.113.1:8443" # TEST-NET-3
)

# ------------------------------- 유틸 ----------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

ts() { date '+%Y-%m-%dT%H:%M:%S%z'; }

log() {
  # log <level> <message>
  local level="$1"; shift
  case "$LOG_LEVEL" in
    quiet)   [[ "$level" == "ERROR" ]] || return 0 ;;
    normal)  [[ "$level" == "DEBUG" ]] && return 0 ;;
    verbose) : ;;
  esac
  printf '%s [%-5s] %s\n' "$(ts)" "$level" "$*"
}

rand_between() {
  # rand_between <min> <max> -> stdout 정수
  local min="$1" max="$2"
  if (( max <= min )); then echo "$min"; return; fi
  echo $(( min + RANDOM % (max - min + 1) ))
}

pick() {
  # 배열 인자들 중 임의 1개 출력
  local arr=("$@")
  echo "${arr[$(( RANDOM % ${#arr[@]} ))]}"
}

jitter() {
  local s
  s="$(rand_between "$JITTER_MIN_SECONDS" "$JITTER_MAX_SECONDS")"
  sleep "$s"
}

# --------------------------- 결과 카운터 -------------------------------------
declare -A CNT_ATTEMPT CNT_OK CNT_FAIL
DL_BYTES_TOTAL=0
UL_BYTES_TOTAL=0

record() {
  # record <type> <rc>  (rc 0 = 성공)
  local t="$1" rc="$2"
  CNT_ATTEMPT[$t]=$(( ${CNT_ATTEMPT[$t]:-0} + 1 ))
  if [[ "$rc" == "0" ]]; then
    CNT_OK[$t]=$(( ${CNT_OK[$t]:-0} + 1 ))
  else
    CNT_FAIL[$t]=$(( ${CNT_FAIL[$t]:-0} + 1 ))
  fi
}

# --------------------- HTTP 클라이언트 추상화(폴백) --------------------------
# curl -> wget -> bash /dev/tcp(http 전용) 순으로 자동 선택.
if have curl; then HTTP_TOOL="curl"
elif have wget; then HTTP_TOOL="wget"
else HTTP_TOOL="devtcp"; fi

_devtcp_get() {
  # bash 내장 /dev/tcp 로 평문 HTTP GET (TLS 불가). 성공 0 / 실패 1
  local u="${1#http://}" host port path
  path="/"; [[ "$u" == */* ]] && path="/${u#*/}"
  host="${u%%/*}"; port=80
  [[ "$host" == *:* ]] && { port="${host##*:}"; host="${host%%:*}"; }
  exec 3<>"/dev/tcp/${host}/${port}" 2>/dev/null || return 1
  printf 'GET %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: trafficgen-demo/1.0\r\nConnection: close\r\n\r\n' \
    "$path" "$host" >&3 2>/dev/null || { exec 3>&- 3<&- 2>/dev/null; return 1; }
  timeout "$REQUEST_TIMEOUT" cat <&3 >/dev/null 2>&1
  exec 3>&- 3<&- 2>/dev/null
  return 0
}

http_get() {
  # http_get <url> <max_bytes> : 다운로드 바이트를 stdout 출력, rc 로 성공/실패
  local url="$1" maxb="$2" bytes=0 rc=1
  case "$HTTP_TOOL" in
    curl)
      bytes="$(curl --silent --show-error --location --max-time "$REQUEST_TIMEOUT" \
                    --user-agent "trafficgen-demo/1.0" --range "0-${maxb}" \
                    --output /dev/null --write-out '%{size_download}' "$url" 2>/dev/null)"
      rc=$?; [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0 ;;
    wget)
      wget -q -O /dev/null --timeout="$REQUEST_TIMEOUT" --tries=1 "$url"; rc=$? ;;
    devtcp)
      [[ "$url" == http://* ]] && { _devtcp_get "$url"; rc=$?; } || rc=1 ;;
  esac
  echo "$bytes"; return $rc
}

http_post() {
  # http_post <url> <payload> : rc 로 성공/실패
  local url="$1" payload="$2" rc=1
  case "$HTTP_TOOL" in
    curl) curl --silent --show-error --max-time "$REQUEST_TIMEOUT" \
               --user-agent "trafficgen-demo/1.0" --data-binary "$payload" \
               --output /dev/null "$url"; rc=$? ;;
    wget) wget -q -O /dev/null --timeout="$REQUEST_TIMEOUT" --tries=1 \
               --post-data="$payload" "$url"; rc=$? ;;
    devtcp) rc=1 ;;  # HTTPS 업로드는 TLS 필요 -> 건너뜀
  esac
  return $rc
}

_ntp_udp() {
  # bash 내장 /dev/udp 로 48바이트 NTP 요청 전송(UDP/123 플로우 생성). 항상 0
  local server="$1"
  exec 4<>"/dev/udp/${server}/123" 2>/dev/null || return 1
  { printf '\x1b'; head -c 47 /dev/zero; } >&4 2>/dev/null \
    || { exec 4>&- 4<&- 2>/dev/null; return 1; }
  timeout 2 head -c 48 <&4 >/dev/null 2>&1
  exec 4>&- 4<&- 2>/dev/null
  return 0
}

# ------------------------- 트래픽 발생 함수들 --------------------------------
gen_https() {
  local url b rc
  url="$(pick "${HTTPS_DOWNLOAD_URLS[@]}")"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   HTTPS  $url"; record HTTPS 0; return; fi
  log INFO "HTTPS  GET  $url"
  b="$(http_get "$url" "$DOWNLOAD_MAX_BYTES")"; rc=$?
  [[ "$b" =~ ^[0-9]+$ ]] && DL_BYTES_TOTAL=$(( DL_BYTES_TOTAL + b ))
  record HTTPS "$rc"
  (( rc == 0 )) && log DEBUG "HTTPS ok ${b}B" || log DEBUG "HTTPS fail $url"
}

gen_http() {
  local url b rc
  url="$(pick "${HTTP_URLS[@]}")"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   HTTP   $url"; record HTTP 0; return; fi
  log INFO "HTTP   GET  $url"
  b="$(http_get "$url" "$DOWNLOAD_MAX_BYTES")"; rc=$?
  [[ "$b" =~ ^[0-9]+$ ]] && DL_BYTES_TOTAL=$(( DL_BYTES_TOTAL + b ))
  record HTTP "$rc"
  (( rc == 0 )) && log DEBUG "HTTP ok ${b}B" || log DEBUG "HTTP fail $url"
}

gen_upload() {
  local url payload rc
  if [[ "$HTTP_TOOL" == "devtcp" ]]; then
    log DEBUG "curl/wget 없음 - 업로드 건너뜀"; return
  fi
  url="$(pick "${UPLOAD_URLS[@]}")"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   UPLOAD $url"; record UPLOAD 0; return; fi
  # UPLOAD_MAX_BYTES 크기의 소량 페이로드 생성(egress 최소화)
  payload="$(head -c "$UPLOAD_MAX_BYTES" /dev/zero 2>/dev/null | tr '\0' 'x')"
  log INFO "UPLOAD POST $url (${UPLOAD_MAX_BYTES}B)"
  http_post "$url" "$payload"; rc=$?
  (( rc == 0 )) && UL_BYTES_TOTAL=$(( UL_BYTES_TOTAL + UPLOAD_MAX_BYTES ))
  record UPLOAD "$rc"
  (( rc == 0 )) && log DEBUG "UPLOAD ok" || log DEBUG "UPLOAD fail $url"
}

gen_dns() {
  local resolver name rc=1
  resolver="$(pick "${DNS_RESOLVERS[@]}")"
  name="$(pick "${DNS_QUERY_NAMES[@]}")"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   DNS    $name @ $resolver"; record DNS 0; return; fi
  if have dig; then
    log INFO "DNS    Q    $name @ $resolver (dig)"
    dig +time=2 +tries=1 "@${resolver}" "$name" A >/dev/null 2>&1; rc=$?
  elif have nslookup; then
    log INFO "DNS    Q    $name @ $resolver (nslookup)"
    nslookup -timeout=2 "$name" "$resolver" >/dev/null 2>&1; rc=$?
  elif have getent; then
    # glibc 내장. 특정 리졸버 지정은 불가하나 시스템 리졸버로 UDP/53 플로우 생성.
    log INFO "DNS    Q    $name (getent, 시스템 리졸버)"
    getent hosts "$name" >/dev/null 2>&1; rc=$?
  else
    log DEBUG "DNS 도구 없음 - 건너뜀"; return
  fi
  record DNS "$rc"
  (( rc == 0 )) && log DEBUG "DNS ok" || log DEBUG "DNS fail"
}

gen_icmp() {
  local target rc
  target="$(pick "${ICMP_TARGETS[@]}")"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   ICMP   $target"; record ICMP 0; return; fi
  have ping || { log DEBUG "ping 없음 - ICMP 건너뜀"; return; }
  log INFO "ICMP   ping $target"
  # -c 개수, -W 초 단위 타임아웃(리눅스 iputils 기준)
  ping -c 2 -W 2 "$target" >/dev/null 2>&1; rc=$?
  record ICMP "$rc"
  (( rc == 0 )) && log DEBUG "ICMP ok  $target" || log DEBUG "ICMP fail $target"
}

gen_ntp() {
  local server rc=1
  server="$(pick "${NTP_SERVERS[@]}")"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   NTP    $server"; record NTP 0; return; fi
  if have sntp; then
    log INFO "NTP    Q    $server (sntp)"
    sntp -t 2 "$server" >/dev/null 2>&1; rc=$?
  elif have ntpdate; then
    log INFO "NTP    Q    $server (ntpdate)"
    ntpdate -q -t 2 "$server" >/dev/null 2>&1; rc=$?
  else
    # 추가 패키지 없이 bash 내장 /dev/udp 로 NTP 요청 전송.
    log INFO "NTP    Q    $server (/dev/udp)"
    _ntp_udp "$server"; rc=$?
  fi
  record NTP "$rc"
  (( rc == 0 )) && log DEBUG "NTP ok" || log DEBUG "NTP fail"
}

gen_denied() {
  # 닫힌/미응답 포트로 짧게 연결 시도 -> 실패/Deny 플로우 생성
  local pair host port
  pair="$(pick "${DENIED_TARGETS[@]}")"
  host="${pair%%:*}"; port="${pair##*:}"
  if [[ "$DRY_RUN" == "1" ]]; then log INFO "DRY   DENY   $host:$port"; record DENY 0; return; fi
  log INFO "DENY   try  $host:$port (실패 예상)"
  if have nc; then
    nc -z -w 2 "$host" "$port" >/dev/null 2>&1
  else
    # /dev/tcp 폴백 (bash 내장, 추가 패키지 불필요)
    timeout 3 bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1
  fi
  # 목적은 Deny/실패 플로우 '생성' 이므로 시도 자체를 성공으로 집계.
  record DENY 0
  log DEBUG "DENY 시도 종료 $host:$port"
}

# ------------------------------- 사이클 --------------------------------------
run_cycle() {
  log INFO "===== 트래픽 사이클 시작 ====="
  [[ "$ENABLE_HTTPS"  == "1" ]] && { gen_https;  jitter; }
  [[ "$ENABLE_HTTP"   == "1" ]] && { gen_http;   jitter; }
  [[ "$ENABLE_DNS"    == "1" ]] && { gen_dns;    jitter; }
  [[ "$ENABLE_ICMP"   == "1" ]] && { gen_icmp;   jitter; }
  [[ "$ENABLE_NTP"    == "1" ]] && { gen_ntp;    jitter; }
  [[ "$ENABLE_UPLOAD" == "1" ]] && { gen_upload; jitter; }
  [[ "$ENABLE_DENIED" == "1" ]] && { gen_denied; jitter; }
  log INFO "===== 트래픽 사이클 종료 ====="
}

# --------------------------- 종료 처리 / 요약 --------------------------------
RUNNING=1
START_EPOCH="$(date +%s)"
SUMMARY_PRINTED=0

on_term() { log INFO "종료 신호 수신 - 정리 후 종료합니다."; RUNNING=0; }
trap on_term INT TERM

print_summary() {
  # Run Command 등에서 결과를 바로 확인할 수 있도록 표 형태로 출력.
  (( SUMMARY_PRINTED )) && return 0
  SUMMARY_PRINTED=1
  local t a o f
  echo ""
  echo "================= trafficgen 결과 요약 ================="
  printf '%-8s %8s %8s %8s\n' "TYPE" "ATTEMPT" "OK" "FAIL"
  echo "--------------------------------------------------------"
  for t in HTTPS HTTP DNS ICMP NTP UPLOAD DENY; do
    a=${CNT_ATTEMPT[$t]:-0}; o=${CNT_OK[$t]:-0}; f=${CNT_FAIL[$t]:-0}
    (( a == 0 )) && continue
    printf '%-8s %8d %8d %8d\n' "$t" "$a" "$o" "$f"
  done
  echo "--------------------------------------------------------"
  printf '다운로드 합계 : %d bytes\n' "$DL_BYTES_TOTAL"
  printf '업로드 합계   : %d bytes (egress)\n' "$UL_BYTES_TOTAL"
  printf '경과 시간     : %d초\n' "$(( $(date +%s) - START_EPOCH ))"
  printf 'HTTP 도구     : %s\n' "$HTTP_TOOL"
  echo "========================================================"
}
trap print_summary EXIT

should_continue() {
  (( RUNNING )) || return 1
  if (( DURATION_SECONDS > 0 )); then
    (( $(date +%s) - START_EPOCH < DURATION_SECONDS )) || return 1
  fi
  return 0
}

# ------------------------------- 메인 ----------------------------------------
log INFO "trafficgen 시작 (LOOP=$LOOP, DURATION=${DURATION_SECONDS}s, DRY_RUN=$DRY_RUN, HTTP_TOOL=$HTTP_TOOL, conf=$CONF_FILE)"
[[ "$DRY_RUN" != "1" && "$HTTP_TOOL" == "devtcp" ]] && \
  log ERROR "curl/wget 미설치: HTTPS/업로드 불가, HTTP 는 /dev/tcp 로만 동작합니다."
have ping || log ERROR "ping 미설치: ICMP 비활성(대부분 배포판은 iputils 로 기본 포함)."

# LOOP=0 이고 시간 제한도 없으면 1회만 실행.
if [[ "$LOOP" != "1" && "${DURATION_SECONDS:-0}" -le 0 ]]; then
  run_cycle
  log INFO "1회 실행 완료. 종료합니다."
  exit 0
fi

while should_continue; do
  run_cycle
  should_continue || break
  wait_s="$(rand_between "$CYCLE_MIN_SECONDS" "$CYCLE_MAX_SECONDS")"
  log INFO "다음 사이클까지 ${wait_s}초 대기..."
  # 신호/시간제한에 즉시 반응하도록 1초 단위로 나눠 대기
  for (( i=0; i<wait_s; i++ )); do should_continue || break; sleep 1; done
done

log INFO "trafficgen 종료됨."
