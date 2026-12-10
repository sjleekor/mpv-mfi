# mfi — Apple silicon용 동영상 프레임 보간 (mpv + VapourSynth)

SVP처럼 mpv 재생 중에 중간 프레임을 만들어 넣는 VapourSynth 플러그인이다.
arm64 네이티브로 빌드하고 GPU는 Metal을 쓴다. 움직임은 macOS VideoToolbox의 ML 광학 흐름에서 얻고, 프레임 합성은 직접 만든 Metal 커널이 한다.

| 항목 | 상태 (2026-12-11) |
|---|---|
| 1단계: VideoToolbox 엔진 (`engine="vt"`) | 동작함. 1080p 실시간, 4K는 실시간이 안 됨 |
| 2단계 M1·M2: 흐름 + Metal 합성 엔진 (`engine="flow"`, 기본값) | **동작함.** 1080p·4K 평가에서 `vt`보다 PSNR이 높고, 4K 23.976→60이 실시간 1.3배 |
| 2단계 M3: 블록 매칭 움직임 (`motion="bm"`) | **동작함.** 움직임 추정이 VTOpticalFlow의 1/3 시간(1080p 2.1 ms)이고, 평가 장면 대부분에서 PSNR이 더 높다 |
| 2단계 M4\~M5 | 계획 — [docs/plan.md](docs/plan.md) |
| 관련 알고리즘·논문 조사 | [docs/svp_algorithms_and_papers.md](docs/svp_algorithms_and_papers.md) |

## 구조

```
mpv ──(디코딩된 YUV 프레임)──► mfi.vpy ──► mfi.Interpolate
                                              │
                    YUV → RGBA16F (Metal) ────┤
                    엔진 ─────────────────────┤  소스 프레임 쌍 하나당 한 번 호출
                    RGBA16F → YUV (Metal) ────┘  그 사이 출력 프레임을 한꺼번에 만든다

엔진 "flow" (기본)                               엔진 "vt"
  1080p보다 크면 축소 (Metal)                      VTFrameRateConversion
  VTOpticalFlow: 양방향 흐름, 1/8 해상도            (움직임과 합성 모두 Apple)
  Lucas-Kanade 보정: 4px 격자, 서브픽셀 (Metal)
  시점 t로 흐름 투사 + 가림 판정 (Metal)
  픽셀마다 흐름 후보 선택 후 합성 (Metal)
```

- 출력 프레임 n의 시각이 소스 프레임과 정확히 겹치면 소스를 그대로 내보낸다.
- 장면 전환(밝기 평균 차이가 `scene`을 넘음)에서는 보간하지 않고 가까운 소스 프레임을 반복한다.
- 입력: YUV 4:2:0 / 4:2:2 / 4:4:4, 8\~16비트. 색 행렬은 프레임 속성 `_Matrix`·`_ColorRange`를 따른다(없으면 크기로 BT.709/601을 고른다).

| 파일 | 내용 |
|---|---|
| `src/plugin.mm` | VapourSynth 필터: 시간 계산, 프레임 쌍 캐시, 장면 전환 |
| `src/flow_engine.mm` | `flow` 엔진: 움직임 소스(VTOpticalFlow 또는 블록 매칭)와 Metal 커널 실행 순서 |
| `src/vt_engine.mm` | `vt` 엔진: VideoToolbox `VTFrameRateConversion` |
| `src/shaders.metal` | Metal 커널 전부: YUV ↔ RGBA16F, 축소, 블록 매칭, 흐름 보정, 투사, 합성 |
| `src/metal_color.mm` | YUV ↔ RGBA16F 변환 호출 |
| `src/engine.h` | 엔진 인터페이스와 `flow` 엔진 옵션 |
| `mpv/mfi.vpy` | mpv가 부르는 VapourSynth 스크립트. 설정은 `mfi.lua`가 `user-data`로 넘긴다 |
| `mpv/mfi.lua` | mpv Lua 스크립트: 프리셋, 메뉴, 단축키, 상태 표시, 해상도·fps 규칙 |
| `mpv/mfi.conf` | `mfi.lua` 설정 예시 |
| `scripts/install.sh` | 빌드하고 mpv 설정 폴더에 설치 |
| `macos/mpv-mfi.applescript`, `scripts/install-app.sh` | Finder 우클릭으로 여는 앱 `mpv (mfi).app` |
| `tools/eval.sh` | 정답 영상과 비교하는 품질 평가 (패닝, 가림, 빠른 패닝, 확대, 회전, 4K 패닝·가림) |
| `tools/bench.mm` | 엔진 단계별 시간 측정 (`cmake --build build --target mfi_bench`, `build/mfi_bench 3840 2160`) |

## 빌드와 설치

필요한 것: Xcode(Command Line Tools), CMake, Homebrew `mpv`(0.39 이상, 메뉴용)·`vapoursynth`. macOS 15.4 이상, Apple silicon.

```sh
scripts/install.sh
```

빌드한 뒤 `~/.config/mpv/` 아래에 넣는다. `MFI_MPV_DIR`로 다른 곳에 넣을 수 있다.

| 파일 | 위치 |
|---|---|
| `libmfi.dylib`, `mfi.vpy` | `vapoursynth/` |
| `mfi.lua` (프리셋·메뉴·상태) | `scripts/` |
| `mfi.conf` (설정) | `script-opts/`. 이미 있으면 덮지 않는다 |

`~/.config/mpv/mpv.conf`에는 아래만 넣는다. 필터는 `mfi.lua`가 넣고 바꾸므로 `vf=` 줄을 두지 않는다. 예전 안내대로 `vf=vapoursynth=...mfi.vpy` 줄이 있으면 지운다. 두면 필터가 두 개 걸린다.

```
hwdec=videotoolbox-copy
video-sync=display-resample
```

### Finder에서 열기

```sh
scripts/install-app.sh
```

`~/Applications/mpv (mfi).app`을 만든다. 동영상 파일을 우클릭해 "다음으로 열기 → mpv (mfi)"로 연다. 늘 이것으로 열려면 파일의 "정보 가져오기 → 다음으로 열기"에서 고르고 "모두 변경"을 누른다. 앱을 그냥 실행하면 빈 mpv 창이 뜨고, 거기에 파일을 끌어 놓으면 된다.

- Homebrew mpv에는 앱 번들이 없어 Finder 메뉴에 나오지 않는다. 이 앱은 파일을 받아 mpv를 실행하는 AppleScript 애플릿이다. 동영상 형식(mp4, mkv, mov, webm, avi, ts 등)만 등록한다.
- Finder에서 띄운 앱은 셸 설정(`.zshrc`)을 읽지 않는다. 그래서 mpv가 VapourSynth를 찾도록 앱이 `VSSCRIPT_PATH`를 직접 넣는다.
- 외장 디스크의 파일을 처음 열 때 macOS가 "mpv (mfi)"의 접근 허용을 물을 수 있다.
- 이렇게 띄운 mpv는 터미널 출력을 끈다(`pseudo-gui`). 보간이 안 되면 상태(`Alt+S`)에 나오는 이유를 보고, 더 자세한 것은 터미널에서 `mpv 파일`로 열어 본다.

### 쓰는 법

| 키 | 하는 일 |
|---|---|
| `Alt+I` | 메뉴: 프리셋, 목표 fps, 큰 영상(1080p 초과)용 프리셋, 상태 계속 보기 |
| `Alt+P` | 다음 프리셋 (끄기 → 빠름 → 균형 → 화질) |
| `Alt+O` | 끄기 ↔ 마지막 프리셋 |
| `Alt+S` | 상태 4초 표시. 보이는 동안 한 번 더 누르면 계속 표시, 또 누르면 끔 |

| 프리셋 | 내용 |
|---|---|
| 끄기 | 보간하지 않는다 |
| 빠름 | `flow` 엔진 + 블록 매칭(`motion=bm`). 가장 가볍다 |
| 균형 (기본) | `flow` 엔진 + VTOpticalFlow |
| 화질 | `flow` 엔진 + VTOpticalFlow 품질 우선 |

- 재생을 멈추지 않고 바뀐다. 120Hz 화면에서 1080p 영상으로 프리셋을 네 번 바꾸는 동안 프레임 누락이 없었다.
- 고른 프리셋·목표 fps·큰 영상 규칙은 다음 실행에도 남는다(`~/.config/mpv/mfi.json`, `remember=no`로 끈다).
- 상태 화면에는 보간 여부와 이유(예: "원본 59.940 fps가 상한 40 fps보다 높습니다"), 원본 → 목표 fps, 출력 fps, 프레임 누락 수가 나온다.
- 화면 주사율이 다른 모니터로 창을 옮기면 목표 fps를 다시 맞춘다(목표 fps가 자동일 때).
- 기본 규칙: 원본이 40fps보다 높거나 1080p보다 크면 보간하지 않는다. `mfi.conf`의 `max_src_fps`, `max_pixels`, `large_preset`으로 바꾼다. 설정 항목은 [`mpv/mfi.conf`](mpv/mfi.conf)에 설명이 있다.
- 키는 `input.conf`에서 바꾼다: `Ctrl+i script-binding mfi/menu` (이름: `menu`, `cycle`, `toggle`, `status`).
- 다른 프로그램에서 IPC로 조절할 수 있다: `script-message mfi-preset fast`, `script-message mfi-fps 120`, 상태는 속성 `user-data/mfi`.

### 조절 (환경 변수)

`mfi.lua` 없이 필터를 직접 걸 때(`--vf=vapoursynth=~~/vapoursynth/mfi.vpy:buffered-frames=8:concurrent-frames=4`)만 쓴다. `mfi.lua`가 필터를 걸면 그 설정이 이긴다.

| 변수 | 기본값 | 뜻 |
|---|---|---|
| `MFI_FPS` | 디스플레이 주사율, 모르면 60 | 목표 fps |
| `MFI_ENGINE` | `flow` | `flow` 또는 `vt` |
| `MFI_QUALITY` | 0 | 1이면 VideoToolbox 품질 우선 모드(`flow`는 흐름, `vt`는 보간 전체) |
| `MFI_SCENE` | 0.12 | 장면 전환 문턱(0\~1). 0이면 끈다 |
| `MFI_OCC` | 1.5 | `flow`만: 가림 판정의 앞뒤 흐름 일치 허용치(픽셀) |
| `MFI_MODE` | 0 | `flow`만: 0 = 흐름 투사, 1 = 선형 근사(비교용, `vt` 움직임에서만) |
| `MFI_MOTION` | `vt` | `flow`만: 움직임 소스. `vt` = VTOpticalFlow, `bm` = 블록 매칭(Metal). `bm`은 `MFI_QUALITY`를 쓰지 않는다 |
| `MFI_MAX_SRC_FPS` | 40 | 원본 fps가 이보다 높으면 보간하지 않는다(48/50/60fps 영상은 그대로 재생) |
| `MFI_MAX_PIXELS` | 2073600 (1920×1080) | 이보다 큰 영상은 보간하지 않는다 |
| `MFI_PLUGIN` | 스크립트 옆 `libmfi.dylib` | 플러그인 경로 |

## 측정 결과 (M5 Max, macOS 27.2)

### 품질 — `tools/eval.sh`

정지 이미지(만델브로 집합 깊은 확대: 가운데 띠는 촘촘한 질감, 나머지는 매끈한 그라데이션)로 24fps 입력과 60fps 정답을 같은 시간축에서 만들었다. 출력 10\~470번 프레임 중 보간된 프레임만의 PSNR 평균이다. 소스와 시각이 겹쳐 그대로 통과하는 다섯 번째 프레임은 뺐다. 장면에 전환이 없으므로 장면 전환 감지는 끄고 잰다(`MFI_SCENE=0`, 아래 한계 참고).

- `pan`: 대각선 패닝 (240, −240) px/s.
- `occl`: 가로 패닝 위로 질감 있는 480×360 조각이 반대로 지나간다. 입력 프레임마다 배경 20px가 가려지고 드러난다.

| 방법 | pan 평균 | pan 최악 | occl 평균 | occl 최악 |
|---|---:|---:|---:|---:|
| 프레임 반복 (`fps=60`) | 19.40 | 15.82 | 16.75 | 15.61 |
| 섞기 (`framerate=60`) | 20.69 | 17.68 | 18.09 | 17.55 |
| ffmpeg `minterpolate` (mci) | 25.52 | 19.39 | 23.35 | 19.39 |
| MVTools `FlowFPS` (SVP 엔진의 원조) | 26.88 | 23.25 | 33.96 | 22.88 |
| mfi `vt` | 43.44 | 38.02 | 41.53 | 38.94 |
| mfi `vt`, `quality=1` | 44.73 | 40.63 | 43.90 | 41.41 |
| mfi `flow` | 43.82 | 36.38 | 48.30 | 41.55 |
| mfi `flow`, `quality=1` | 47.24 | 39.79 | 51.57 | 47.23 |
| **mfi `flow`, `motion=bm`** | **50.68** | **43.27** | **53.04** | **48.33** |

움직임이 평행 이동이 아닌 장면도 더했다.

- `fast`: 2초 가로 패닝 1440 px/s. 입력 프레임마다 60px 움직이고 그만큼 새 내용이 들어온다.
- `zoom`: 4초 동안 가운데로 초당 10% 확대. `rot`: 4초 동안 가운데를 축으로 초당 0.15 rad 회전.
- 둘은 그림을 다시 샘플링하므로 흐린 사본을 2배 크기로 만들어 줄였다. 원래 프랙탈은 픽셀보다 잘게 변해서, 다시 샘플링하면 각도마다 다른 앨리어싱이 생기고 어느 방법도 그것을 예측하지 못한다.

| 방법 | fast 평균 | fast 최악 | zoom 평균 | rot 평균 |
|---|---:|---:|---:|---:|
| 프레임 반복 | 15.36 | 14.61 | 30.46 | 28.95 |
| mfi `vt` | 38.35 | 36.32 | 40.45 | 41.54 |
| mfi `vt`, `quality=1` | 39.99 | 36.42 | 40.46 | 41.57 |
| mfi `flow` | 36.64 | 33.10 | 40.68 | 41.80 |
| **mfi `flow`, `quality=1`** | **42.01** | 36.18 | 40.71 | 41.84 |
| mfi `flow`, `motion=bm` | 41.13 | **37.88** | 40.69 | 41.82 |

`zoom`·`rot`은 방법끼리 차이가 0.3 dB 안이다. 오차가 질감 전체에 고르게 퍼져 있고 색차(U·V 38 dB)가 밝기(Y 44.6 dB)보다 낮다. 움직임이 아니라 합성의 재샘플링(bicubic, 4:2:0 색차 변환)이 한계를 정한다.

단위는 dB다. 합성 영상 두 개의 결과다. 자막·애니메이션·실제 카메라 영상에서는 아직 평가하지 않았다.

4K(`SCENES="pan4k occl4k"`): 같은 이미지에서 3840×2160을 잘라 2초 동안 움직인다. `pan4k`는 (480, 240) px/s 패닝, `occl4k`는 (480, 0) px/s 배경 위로 960×720 조각이 (−480, 0) px/s로 지나간다. 출력 10\~111번 프레임 중 보간된 프레임만 센다.

| 방법 | pan4k 평균 | pan4k 최악 | occl4k 평균 | occl4k 최악 |
|---|---:|---:|---:|---:|
| 프레임 반복 | 17.67 | 17.01 | 17.77 | 17.09 |
| mfi `vt` | 42.62 | 40.49 | 45.55 | 43.23 |
| mfi `vt`, `quality=1` | 45.57 | 43.42 | 46.60 | 44.40 |
| mfi `flow` | 45.25 | 41.46 | 48.16 | 44.37 |
| mfi `flow`, `quality=1` | **51.67** | **47.98** | 52.66 | 47.54 |
| mfi `flow`, `motion=bm` | 50.49 | 47.89 | **57.03** | **54.52** |

### 속도 — `mpv --vo=null --untimed`, mpv 시작 시간 포함, 실시간 대비 배수

| 입력 → 출력 | `vt` | `vt` q=1 | `flow` | `flow` q=1 |
|---|---:|---:|---:|---:|
| 1080p 23.976 → 60 | 1.82 | 1.38 | **1.99** | 1.64 |
| 1080p 23.976 → 120 | 1.40 | 1.15 | **1.51** | 1.14 |
| 4K 8비트 23.976 → 60 (20초) | — | — | **1.38** | 1.13 |
| 4K 8비트 23.976 → 120 (20초) | — | — | 1.05 | — |
| 4K 10비트 23.976 → 60 (6초) | 0.56 | 0.54 | **1.23** | 1.06 |
| 4K 10비트 23.976 → 120 (6초) | 0.53 | — | 0.96 | — |

`flow`는 4K에서도 흐름을 1080p로 줄여 구하므로 4K 60fps가 실시간을 넘는다. 짧은 영상일수록 mpv 시작 시간 때문에 배수가 낮게 나온다. 4K → 120은 빠듯해서 `mfi.vpy`는 여전히 기본으로 1080p보다 큰 영상을 보간하지 않는다. 4K를 보간하려면 `MFI_MAX_PIXELS=8294400`을 준다.

움직임 소스별 속도(같은 시각에 연달아 잼, 20초 8비트 영상). 같은 조건이어도 실행마다 10\~20% 흔들린다.

| 입력 → 출력 | `motion=vt` | `motion=vt` q=1 | `motion=bm` |
|---|---:|---:|---:|
| 1080p 23.976 → 60 | 2.65 | 1.85 | **4.08** |
| 1080p 23.976 → 120 | 2.40 | — | **2.78** |
| 4K 23.976 → 60 | 1.30 | 1.02 | 1.31 |
| 4K 23.976 → 120 | 0.86 | — | 0.88 |

엔진만 돌리면(`mfi_bench`, 입력 2프레임에 중간 프레임 2장) 1080p는 `vt` 12.7 ms, `bm` 5.5 ms이고 4K는 `vt` 24.7 ms, `bm` 20.6 ms다. 4K mpv에서 차이가 없는 것은 디코딩과 프레임 복사가 더 느리기 때문이다.

엔진만의 시간(`build/mfi_bench 3840 2160`, 입력 2프레임에 중간 프레임 2장): YUV → RGBA 0.5 ms, 축소 0.4, VTOpticalFlow 6.7, 흐름 보정 7.5, 투사·합성 5.6, RGBA → YUV 1.5, CPU 쪽 대기까지 합계 22.6 ms. 1080p는 합계 11.9 ms이고 그중 VTOpticalFlow가 6.4 ms다.

### 정확도

- 정지 영상 왕복(YUV → RGBA16F → 엔진 → YUV), `flow`: 8비트 1080p Y 63.1 dB / U 78.5 / V 81.2, 10비트 4K Y 59.4 / U 70.7 / V 70.3. (`vt`는 Y 49.9\~54.4, U/V 56.7\~63.9.)
- 장면 전환: 감지기를 켜면 섞인 프레임 없이 넘어간다(두 엔진 모두 확인). 끄면(`MFI_SCENE=0`) `vt`가 두 장면을 일그러뜨려 이어 붙인다. 문턱 0.12는 합성 영상으로만 확인했다.
- 입력 4:4:4 8비트 1279×719, 4:2:2 10비트 1280×720, 4:2:0 1918×1080, 4K 10비트, 3840×1600, 2560×1440에서 오류 없이 동작한다.

## 알려진 한계

- 2560×1440에서 `vt`가 29.05 dB로 낮게 나온다(`flow`는 53.92 dB). 원인은 보지 않았다.
- **장면 전환 감지가 빠른 패닝을 전환으로 잘못 본다.** 촘촘한 질감이 입력 프레임마다 60px 움직이는 `fast` 장면에서 기본 문턱(0.12)이 걸려 보간을 멈췄다(17 dB, 끄면 42 dB). 감지가 프레임 사이 평균 밝기 차이만 보기 때문이다. M4에서 고친다.
- 4:2:0 색차는 RGBA로 올렸다 내리는 과정에서 손해를 본다. 회전·확대 장면에서 U·V가 Y보다 6 dB 낮다.
- mpv 인코딩 모드(`--o`)에서 끝의 프레임 2\~3개가 빠진다(480개 중 478개). 재생에는 영향이 없을 것으로 보지만 확인하지 않았다.
- 엔진 호출이 끝날 때까지 필터가 멈춰 기다리고, YUV ↔ RGBA 변환은 CPU 복사를 거친다. M5에서 줄인다.
- 실제 화면 재생(ProMotion 120Hz)에서 끊김이 없는지는 아직 눈으로 확인하지 않았다.
