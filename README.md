# Azure VNet Flow Log 데모용 트래픽 발생기 (trafficgen)

다양한 프로토콜·포트·목적지로 **소량의 트래픽**을 발생시켜, Azure **VNet Flow Log**가
실제 워크로드처럼 다채롭게 수집되도록 하는 경량 리눅스 스크립트입니다.

- **경량 / 의존성 최소**: `bash` + `curl` + `ping` 만 있으면 동작. `dig`, `nc`, `sntp`는 있으면 자동 활용.
- **비용 안전**: 인바운드(다운로드)는 무료인 Azure 특성을 활용해 다운로드 위주로 구성.
  아웃바운드(업로드/egress)는 기본 2KB로 아주 작게 제한.
- **설정 간단**: `trafficgen.conf` 값만 조정하면 됩니다.

---

## 생성되는 트래픽 종류

| 종류    | 프로토콜/포트 | 목적지 예시                              | Flow Log 관점              |
| ------- | ------------- | ---------------------------------------- | -------------------------- |
| HTTPS   | TCP/443       | Cloudflare, Microsoft, GitHub, Wikipedia | 정상 허용 아웃바운드       |
| HTTP    | TCP/80        | neverssl, msftconnecttest, Debian mirror | 평문 허용 아웃바운드       |
| DNS     | UDP/53        | 1.1.1.1, 8.8.8.8, 9.9.9.9, OpenDNS       | UDP 플로우                 |
| ICMP    | ICMP          | 1.1.1.1, 8.8.8.8, 9.9.9.9                | Echo 요청/응답             |
| NTP     | UDP/123       | pool.ntp.org, time.windows.com           | UDP 플로우                 |
| Upload  | TCP/443       | httpbin, postman-echo (POST, 소량)       | egress 플로우(소량)        |
| Denied  | TCP (닫힌포트)| TEST-NET(RFC5737) 대역의 미응답 포트     | **Deny/실패 플로우** 생성  |

> 목적지 IP를 의도적으로 다양화하여 서로 다른 5-tuple(출발지/목적지 IP·포트·프로토콜)이
> 많이 생성되도록 했습니다. Flow Log 데모에서는 데이터 양보다 **플로우 다양성**이 중요합니다.

---

## 빠른 시작

```bash
# 1) 필수 도구 설치 (Ubuntu/Debian)
sudo apt-get update && sudo apt-get install -y curl iputils-ping dnsutils netcat-openbsd sntp

#    (RHEL/CentOS/AlmaLinux)
# sudo dnf install -y curl iputils bind-utils nmap-ncat

# 2) 실행 권한 부여
chmod +x trafficgen.sh

# 3) 동작 확인 (1회만 실행)
LOOP=0 ./trafficgen.sh

# 4) 상시 실행 (Ctrl+C 로 종료)
./trafficgen.sh
```

---

## 배포 없이 실행 (GitHub public repo → curl | bash)

파일을 VM에 복사할 필요 없이, 공개 저장소의 **raw URL**에서 바로 받아 실행합니다.
설정 파일(`trafficgen.conf`)이 없어도 **내장 기본값**으로 동작하며, 필요한 값만
`KEY=VALUE` 인자로 넘깁니다 (인자 > 환경변수 > conf > 기본값 우선순위).

아래에서 `<OWNER>/<REPO>`와 브랜치(`main`)를 본인 저장소에 맞게 바꾸세요.

```bash
# raw URL 형식
#   https://raw.githubusercontent.com/<OWNER>/<REPO>/main/trafficgen.sh

# (A) VM 안에서 직접: 120초 동안 실행 후 요약 출력하고 종료
curl -fsSL https://raw.githubusercontent.com/<OWNER>/<REPO>/main/trafficgen.sh \
  | bash -s -- DURATION_SECONDS=120

# (B) 네트워크 없이 동작 점검(트래픽 미발생, 즉시 요약)
curl -fsSL https://raw.githubusercontent.com/<OWNER>/<REPO>/main/trafficgen.sh \
  | bash -s -- DRY_RUN=1 LOOP=0

# (C) 백그라운드 상시 실행(로그아웃해도 유지). 로그는 /tmp/trafficgen.log
curl -fsSL https://raw.githubusercontent.com/<OWNER>/<REPO>/main/trafficgen.sh -o /tmp/tg.sh \
  && nohup bash /tmp/tg.sh >/tmp/trafficgen.log 2>&1 &
```

### Azure VM Run Command (SSH·복사 모두 불필요)

로컬 파일 첨부 대신, VM에서 raw URL을 받아 실행하는 한 줄을 인라인으로 넘깁니다.
Run Command는 스크립트가 **종료될 때** 출력을 반환하므로 `DURATION_SECONDS`로
실행 시간을 제한하면 요약까지 그대로 받아볼 수 있습니다.

```bash
az vm run-command invoke -g <RG> -n <VM> --command-id RunShellScript \
  --scripts "curl -fsSL https://raw.githubusercontent.com/<OWNER>/<REPO>/main/trafficgen.sh | bash -s -- DURATION_SECONDS=120"
```

> 주의: `curl | bash`는 원격 코드를 즉시 실행합니다. **본인이 소유/신뢰하는 저장소**에만
> 사용하고, 가능하면 특정 커밋 해시가 포함된 URL(`.../<COMMIT_SHA>/trafficgen.sh`)로
> 고정해 무결성을 확보하세요.

---

## 설정 (`trafficgen.conf`)

주요 항목만 요약합니다. 전체 설명은 파일 내 주석 참고.

| 설정 키                | 기본값 | 설명                                              |
| ---------------------- | ------ | ------------------------------------------------- |
| `LOOP`                 | 1      | 1=무한 반복, 0=1회만 실행                          |
| `DURATION_SECONDS`     | 0      | >0 이면 해당 초 동안만 실행 후 종료(Run Command용)|
| `DRY_RUN`              | 0      | 1=네트워크 없이 로직·요약만 즉시 확인(점검용)      |
| `CYCLE_MIN/MAX_SECONDS`| 15/45  | 사이클 간 대기(초) 범위 — 불규칙 워크로드 모사     |
| `REQUEST_TIMEOUT`      | 8      | 요청당 최대 대기(초)                              |
| `DOWNLOAD_MAX_BYTES`   | 100000 | 다운로드 1회 최대 크기(≈100KB)                    |
| `UPLOAD_MAX_BYTES`     | 2048   | 업로드 1회 최대 크기(≈2KB, egress 최소화)         |
| `ENABLE_*`             | 1      | 트래픽 종류별 on/off                              |
| `LOG_LEVEL`            | normal | quiet / normal / verbose                          |

우선순위는 **CLI 인자(`KEY=VALUE`) > 환경변수 > `trafficgen.conf` > 내장 기본값** 입니다.
예: `LOOP=0 LOG_LEVEL=verbose ./trafficgen.sh` 또는 `./trafficgen.sh DURATION_SECONDS=60`

---

## 상시 서비스로 실행 (systemd)

```bash
sudo mkdir -p /opt/trafficgen
sudo cp trafficgen.sh trafficgen.conf /opt/trafficgen/
sudo chmod +x /opt/trafficgen/trafficgen.sh
sudo cp trafficgen.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now trafficgen

# 로그 실시간 확인
journalctl -u trafficgen -f
```

> 비특권 사용자로 `ping`을 사용하려면 유닛에 `CAP_NET_RAW`가 부여되어 있습니다(포함됨).
> 환경에 따라 `sysctl net.ipv4.ping_group_range` 설정이 필요할 수 있습니다.

---

## 비용에 대한 참고

- Azure는 **인바운드 데이터 전송은 무료**, **아웃바운드(egress)** 에만 과금됩니다.
- 본 스크립트는 다운로드 위주이며, 업로드는 사이클당 수 KB 수준으로 제한되어 있어
  일반적인 무료 egress 한도 내에서 사실상 무시할 수 있는 수준입니다.
- 트래픽 양을 더 줄이려면 `CYCLE_*_SECONDS`를 늘리고 `DOWNLOAD_MAX_BYTES`를 낮추세요.

---

## VNet Flow Log 연동 팁

1. 대상 VM이 속한 **서브넷/VNet**에 VNet Flow Log를 활성화합니다
   (Network Watcher → Flow logs → VNet 선택).
2. 저장 계정과 (선택) **Traffic Analytics**를 연결합니다.
3. 본 스크립트를 VM에서 실행하면 수 분 내 다양한 플로우가 수집됩니다.
4. `ENABLE_DENIED=1` 덕분에 **허용/차단** 플로우를 함께 확인할 수 있어
   NSG 규칙 데모에 유용합니다.

---

## 트러블슈팅

| 증상                         | 원인/해결                                                        |
| ---------------------------- | ---------------------------------------------------------------- |
| ICMP만 실패                  | 비특권 실행 권한 문제 → `CAP_NET_RAW` 또는 root 로 실행          |
| DNS 항상 fail                | `dig`/`nslookup` 미설치 → `dnsutils`/`bind-utils` 설치           |
| NTP 항상 fail                | `sntp`/`ntpdate`/`chronyc` 없음 → 해당 도구 설치(선택 기능)      |
| 아웃바운드 전부 실패          | VM의 NSG/방화벽에서 아웃바운드 차단 여부 확인                     |
