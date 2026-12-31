# MacTR

[English](README.md)

**Mac + Thermalright** — Thermalright Trofeo Vision 9.16 LCD 디스플레이를 위한 네이티브 macOS 메뉴바 앱.

Thermalright CPU 쿨러의 1920x480 LCD를 macOS에서 실시간 시스템 모니터링 대시보드로 활용합니다. Windows 없이 사용 가능.

![시스템 모니터 대시보드](img/monitor-final.png)

## 주요 기능

- **5패널 대시보드**: CPU, GPU, Memory, Disk, System
- **CPU 온도** — IOHIDEventSystemClient 사용 (sudo 불필요)
- **180° 회전 토글** — 화면이 뒤집혀 보이는 디스플레이를 위한 설정 옵션
- **네트워크 트래픽** — 다운로드/업로드 미러 바 차트
- **디스크 I/O** — 읽기/쓰기 미러 바 차트, 외장 디스크 표시 시 드라이브별 속도
- **외장 디스크 표시** — 내장 디스크와 함께 외장 드라이브를 개수 제한 없이 표시. 1대는 게이지, 2대는 목록, 3대 이상은 5초마다 순환
- **USB 핫플러그** — 연결/해제 자동 감지, 잠자기 복구
- **메뉴바 앱** — 백그라운드 실행, Dock 아이콘 없음
- **연결 상태 배지** — LCD 미연결 시 빨간색 표시
- **소프트웨어 밝기** — 10단계 조절
- **적응형 레이아웃** — 실행 시 CPU 코어 구성을 읽어 자동 배치. 20코어까지는 코어별 막대, 그 이상은 박스 격자 (36코어 M5 Ultra까지 확인)
- **자동 업데이트** — Sparkle 기반 1일 1회 자동 체크, 수동 ⌘U

## 하드웨어

|  |  |
|---|---|
| **제품** | <a href="https://www.thermalright.com/product/trofeo-vision-9-16-lcd-black/" target="_blank">Thermalright Trofeo Vision 9.16 LCD</a> (<a href="https://www.thermalright.com/product/trofeo-vision-9-16-lcd-white/" target="_blank">White</a>) |
| **디스플레이** | 9.16" IPS, 1920 x 480 |
| **연결** | USB Type-C (USB 2.0) |
| **Windows 소프트웨어** | [TRCC (공식)](https://www.thermalright.com/support/download/) |

## 요구 사항

- macOS 26 (Tahoe) — 개발 및 테스트 완료
- macOS 15 (Sequoia) — 호환 가능성 높음 (미테스트)
- macOS 14 (Sonoma) — 소수 수정으로 가능할 수 있음 (미테스트)
- Apple Silicon (M1/M2/M3/M4/M5)
- [Homebrew](https://brew.sh)
- Thermalright LCD 쿨러 (Trofeo Vision 9.16 또는 호환 제품)
- USB-C 직접 연결

## 설치

### 다운로드 (권장)

1. [Releases](https://github.com/beret21/MacTR/releases)에서 `MacTR-x.y.z.zip` 다운로드
2. 압축 해제 후 `MacTR.app`을 Applications로 이동
3. 최초 설치 이후 업데이트는 Sparkle을 통해 자동 배포

### 소스에서 빌드

```bash
brew install libusb pkg-config

git clone https://github.com/beret21/MacTR.git
cd MacTR
swift build -c release

.build/release/MacTR
```

## 사용법

### GUI 모드 (기본)

```bash
./MacTR
```

메뉴바 앱으로 실행됩니다. 디스플레이 아이콘을 클릭하면 연결 상태 확인, 설정, 종료가 가능합니다.

### CLI 모드

```bash
./MacTR --cli                    # LCD에 시스템 모니터 표시
./MacTR --cli --rotate           # 180° 회전 활성화
./MacTR --cli --test             # USB 연결 테스트
./MacTR --cli -b 7              # 밝기 7단계
./MacTR --cli --simulate 36 --ultra  # 36코어 시뮬레이션 화면을 LCD에 표시
```

### 스냅샷 모드 (개발용)

```bash
./MacTR --snapshot output.png            # 한 프레임을 PNG로 저장
./MacTR --snapshot output.png --cores 24 # 24코어 시뮬레이션 화면 (예시 데이터)
./MacTR --snapshot output.png --cores 36 --ultra --external   # 36코어 Ultra + 외장 디스크 1대
./MacTR --snapshot output.png --cores 10 --externals 2        # 외장 디스크 2대 (목록형)
```

## 대시보드 패널

| 패널 | 표시 항목 |
|------|----------|
| **CPU** | 사용률 아크 게이지, 코어별 바 차트 (20코어 초과 시 박스 격자), CPU 온도, Load average (1/5/15분) |
| **GPU** | Device/Renderer/Tiler 활용률, GPU 메모리, 네트워크 트래픽 차트 |
| **Memory** | Active/Wired/Compressed/Available 분류, 메모리 압력, Swap in/out 차트 |
| **Disk** | 내장 디스크와 선택한 외장 드라이브 사용량, 드라이브별 속도를 포함한 읽기/쓰기 I/O 차트 |
| **System** | 시계, 날짜, 가동 시간, 프로세스 수, Load average, 배터리, MacTR 자체 CPU·메모리 부하 |

### 화면 예시

외장 디스크 2대 — 드라이브마다 이름, 사용량, 여유 공간 표시:

![외장 디스크 2대](img/external-disks.png)

Mac Studio M5 Ultra (CPU 36코어, GPU 80코어, 512 GB) — CPU 코어 박스 격자, 외장 디스크 1대:

![36코어 M5 Ultra](img/ultra-36core.png)

두 화면 모두 `--snapshot`으로 예시 데이터를 그린 화면입니다.

## 지원 디바이스

| 디바이스 | VID:PID | 프로토콜 | 상태 |
|---------|---------|---------|------|
| Trofeo Vision 9.16 | `0416:5408` | LY Bulk | 테스트 완료 |
| LY1 변형 | `0416:5409` | LY1 Bulk | 지원 (미테스트) |

## 프로토콜

USB 통신은 [thermalright-trcc-linux](https://github.com/Lexonight1/thermalright-trcc-linux) 프로젝트에서 리버스 엔지니어링된 LY Bulk 프로토콜을 기반으로 합니다.

1. **핸드셰이크**: 2048바이트 초기화 → 512바이트 응답 → PM/SUB/FBL 추출
2. **프레임 전송**: JPEG 1920x480, 180° 회전, 512바이트 청크로 분할
3. **화면 유지**: 0.5초 간격으로 프레임 반복 전송 (중단 시 수 초 내 화면 꺼짐)

## 감사의 글

- [thermalright-trcc-linux](https://github.com/Lexonight1/thermalright-trcc-linux) — LY Bulk 프로토콜 리버스 엔지니어링
- [fermion-star/apple_sensors](https://github.com/fermion-star/apple_sensors) — IOHIDEventSystemClient 온도 읽기

## 변경 이력

### v1.3.25 (2026-12-31)
- CPU 코어가 20개를 넘으면 코어별 막대 대신 작은 박스로 표시 (채움 높이와 색으로 부하, 안에 수치). 게이지를 줄여 공간 확보 — 36코어 M5 Ultra까지 표시
- 외장 디스크 여러 대 선택 (설정 › Display › Disk, 체크한 순서대로 표시): 1대는 게이지, 2대는 목록, 3대 이상은 5초마다 순환하며 순서 점 표시. 디스크 이름 항상 표시
- Ext I/O 속도는 선택한 외장 드라이브 전체 합계
- 16코어에서 마지막 코어 줄이 잘리던 문제 수정
- 1.3.24에서 고른 외장 디스크 설정 유지

### v1.3.24 (2026-12-06)
- 메모리 누수 수정 — 이틀 실행 시 500 MB 넘게 늘던 문제. 메트릭 루프가 매 회차 autorelease pool을 비우고, 로그 시각 포맷터를 하나만 만들어 재사용
- 지속 부하 감시 기능 제거 (메뉴의 "지속 부하" 항목, 알림, 프로세스 스캔, 감시 강도 설정) — 잦은 이벤트 기록이 누수를 키운 원인

### v1.3.23 (2026-12-05)
- 드라이브별 I/O 라벨(Int / Ext) 위치 고정 — 수치 자릿수가 바뀌어도 줄 전체가 움직이지 않고, 수치는 각자 칸 안에서 오른쪽 정렬

### v1.3.22 (2026-12-05)
- 외장 디스크 선택 시 Disk I/O 차트에 드라이브별 읽기/쓰기 속도(내장·외장)를 합계 옆에 표시
- 볼륨마다 실제 물리 드라이브를 찾아 계산 — APFS 외장 드라이브도 정확히 구분

### v1.3.21 (2026-12-05)
- 외장 디스크 표시 옵션 추가 (설정 › Display › Disk) — 내장 디스크는 항상 표시, 외장 드라이브 하나를 골라 함께 표시
- 외장 디스크 선택 시 DISK 패널을 두 줄로 나눠 두 디스크를 함께 표시 (게이지, 전체 용량, 사용·여유)
- 선택한 드라이브 분리 시 "Not connected" 표시, 다시 연결하면 바로 갱신

이전 버전: 전체 릴리즈 이력은 [CHANGELOG.md](CHANGELOG.md)(영문)를 참고하세요.

## 후원

이 프로젝트가 도움이 되셨다면 커피 한 잔 사주세요 :)

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/beret21)

## 문의

질문, 버그 리포트, 기능 요청은 [Issue](https://github.com/beret21/MacTR/issues)를 열어주세요.

## 라이선스

MIT. [LICENSE](LICENSE) 참고.

LY 프로토콜은 [thermalright-trcc-linux](https://github.com/Lexonight1/thermalright-trcc-linux)(GPL-3.0)가 리버스 엔지니어링한 프로토콜 사양을 바탕으로 독자 구현했습니다. 이 저장소에는 그 프로젝트의 코드가 들어 있지 않으며, 출처는 예의로 밝혀 둡니다.

---

Swift 6.3 + libusb로 개발. [Claude](https://claude.ai)와 공동 개발.
