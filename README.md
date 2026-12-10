# mfi — Apple silicon용 동영상 프레임 보간 (mpv + VapourSynth)

SVP처럼 mpv 재생 중에 중간 프레임을 만들어 넣는 VapourSynth 플러그인이다.
arm64 네이티브로 빌드하고 GPU는 Metal을 쓴다. 움직임은 macOS VideoToolbox의 ML 광학 흐름에서 얻고, 프레임 합성은 직접 만든 Metal 커널이 한다.

| 항목 | 상태 (2026-12-11) |
|---|---|
| 1단계: VideoToolbox 엔진 (`engine="vt"`) | 동작함. 1080p 실시간, 4K는 실시간이 안 됨 |
| 2단계 M1·M2: 흐름 + Metal 합성 엔진 (`engine="flow"`, 기본값) | **동작함.** 1080p·4K 평가에서 `vt`보다 PSNR이 높고, 4K 23.976→60이 실시간 1.38배 |
| 2단계 M3\~M5 | 계획 — [docs/plan.md](docs/plan.md) |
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
| `src/flow_engine.mm` | `flow` 엔진: VTOpticalFlow 호출과 Metal 커널 실행 순서 |
| `src/vt_engine.mm` | `vt` 엔진: VideoToolbox `VTFrameRateConversion` |
| `src/shaders.metal` | Metal 커널 전부: YUV ↔ RGBA16F, 축소, 흐름 보정, 투사, 합성 |
| `src/metal_color.mm` | YUV ↔ RGBA16F 변환 호출 |
| `src/engine.h` | 엔진 인터페이스와 `flow` 엔진 옵션 |
| `mpv/mfi.vpy` | mpv가 부르는 스크립트. 목표 fps는 디스플레이 주사율 |
| `tools/eval.sh` | 정답 영상과 비교하는 품질 평가 (패닝, 가림, 4K 패닝·가림) |
| `tools/bench.mm` | 엔진 단계별 시간 측정 (`cmake --build build --target mfi_bench`, `build/mfi_bench 3840 2160`) |

## 빌드와 설치

필요한 것: Xcode(Command Line Tools), CMake, Homebrew `mpv`·`vapoursynth`. macOS 15.4 이상, Apple silicon.

```sh
scripts/install.sh          # build/ 에 빌드하고 ~/.config/mpv/vapoursynth/ 에 복사한다
```

`~/.config/mpv/mpv.conf`에 아래를 넣는다. `install.sh`는 이 파일을 건드리지 않는다.

```
hwdec=videotoolbox-copy
vf=vapoursynth=~~/vapoursynth/mfi.vpy:buffered-frames=8:concurrent-frames=4
video-sync=display-resample
```

켜고 끄기만 하려면 `vf=` 줄 대신 `input.conf`에 단축키를 둔다.

```
I vf toggle vapoursynth=~~/vapoursynth/mfi.vpy:buffered-frames=8:concurrent-frames=4
```

### 조절 (환경 변수)

| 변수 | 기본값 | 뜻 |
|---|---|---|
| `MFI_FPS` | 디스플레이 주사율, 모르면 60 | 목표 fps |
| `MFI_ENGINE` | `flow` | `flow` 또는 `vt` |
| `MFI_QUALITY` | 0 | 1이면 VideoToolbox 품질 우선 모드(`flow`는 흐름, `vt`는 보간 전체) |
| `MFI_SCENE` | 0.12 | 장면 전환 문턱(0\~1). 0이면 끈다 |
| `MFI_OCC` | 1.5 | `flow`만: 가림 판정의 앞뒤 흐름 일치 허용치(픽셀) |
| `MFI_MODE` | 0 | `flow`만: 0 = 흐름 투사, 1 = 선형 근사(비교용) |
| `MFI_MAX_SRC_FPS` | 40 | 원본 fps가 이보다 높으면 보간하지 않는다(48/50/60fps 영상은 그대로 재생) |
| `MFI_MAX_PIXELS` | 2073600 (1920×1080) | 이보다 큰 영상은 보간하지 않는다 |
| `MFI_PLUGIN` | 스크립트 옆 `libmfi.dylib` | 플러그인 경로 |

## 측정 결과 (M5 Max, macOS 27.2)

### 품질 — `tools/eval.sh`

정지 이미지(만델브로 집합 깊은 확대: 가운데 띠는 촘촘한 질감, 나머지는 매끈한 그라데이션)로 24fps 입력과 60fps 정답을 같은 시간축에서 만들었다. 출력 10\~470번 프레임 중 보간된 프레임만의 PSNR 평균이다. 소스와 시각이 겹쳐 그대로 통과하는 다섯 번째 프레임은 뺐다.

- `pan`: 대각선 패닝 (240, −240) px/s.
- `occl`: 가로 패닝 위로 질감 있는 480×360 조각이 반대로 지나간다. 입력 프레임마다 배경 20px가 가려지고 드러난다.

| 방법 | pan 평균 | pan 최악 | occl 평균 | occl 최악 |
|---|---:|---:|---:|---:|
| 프레임 반복 (`fps=60`) | 19.40 | 15.82 | 16.75 | 15.61 |
| 섞기 (`framerate=60`) | 20.69 | 17.68 | 18.09 | 17.55 |
| ffmpeg `minterpolate` (mci) | 25.52 | 19.39 | 23.35 | 19.39 |
| MVTools `FlowFPS` (SVP 엔진의 원조) | 26.88 | 23.25 | 33.96 | 22.88 |
| mfi `vt` | 43.44 | 38.02 | 41.53 | 38.94 |
| mfi `vt`, `quality=1` | 44.74 | 40.61 | 43.91 | 41.94 |
| mfi `flow` | 43.82 | 36.38 | 48.30 | 41.55 |
| **mfi `flow`, `quality=1`** | **47.24** | 39.79 | **51.57** | **47.23** |

단위는 dB다. 합성 영상 두 개의 결과다. 자막·애니메이션·실제 카메라 영상에서는 아직 평가하지 않았다.

4K(`SCENES="pan4k occl4k"`): 같은 이미지에서 3840×2160을 잘라 2초 동안 움직인다. `pan4k`는 (480, 240) px/s 패닝, `occl4k`는 (480, 0) px/s 배경 위로 960×720 조각이 (−480, 0) px/s로 지나간다. 출력 10\~111번 프레임 중 보간된 프레임만 센다.

| 방법 | pan4k 평균 | pan4k 최악 | occl4k 평균 | occl4k 최악 |
|---|---:|---:|---:|---:|
| 프레임 반복 | 17.67 | 17.01 | 17.77 | 17.09 |
| mfi `vt` | 42.62 | 40.49 | 45.55 | 43.23 |
| mfi `vt`, `quality=1` | 45.57 | 43.42 | 46.60 | 44.40 |
| mfi `flow` | 45.25 | 41.46 | 48.16 | 44.37 |
| **mfi `flow`, `quality=1`** | **51.67** | **47.98** | **52.66** | **47.54** |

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

엔진만의 시간(`build/mfi_bench 3840 2160`, 입력 2프레임에 중간 프레임 2장): YUV → RGBA 0.5 ms, 축소 0.4, VTOpticalFlow 6.7, 흐름 보정 7.5, 투사·합성 5.6, RGBA → YUV 1.5, CPU 쪽 대기까지 합계 22.6 ms. 1080p는 합계 11.9 ms이고 그중 VTOpticalFlow가 6.4 ms다.

### 정확도

- 정지 영상 왕복(YUV → RGBA16F → 엔진 → YUV), `flow`: 8비트 1080p Y 63.1 dB / U 78.5 / V 81.2, 10비트 4K Y 59.4 / U 70.7 / V 70.3. (`vt`는 Y 49.9\~54.4, U/V 56.7\~63.9.)
- 장면 전환: 감지기를 켜면 섞인 프레임 없이 넘어간다(두 엔진 모두 확인). 끄면(`MFI_SCENE=0`) `vt`가 두 장면을 일그러뜨려 이어 붙인다. 문턱 0.12는 합성 영상으로만 확인했다.
- 입력 4:4:4 8비트 1279×719, 4:2:2 10비트 1280×720, 4:2:0 1918×1080, 4K 10비트, 3840×1600, 2560×1440에서 오류 없이 동작한다.

## 알려진 한계

- 2560×1440에서 `vt`가 29.05 dB로 낮게 나온다(`flow`는 53.92 dB). 원인은 보지 않았다.
- mpv 인코딩 모드(`--o`)에서 끝의 프레임 2\~3개가 빠진다(480개 중 478개). 재생에는 영향이 없을 것으로 보지만 확인하지 않았다.
- 엔진 호출이 끝날 때까지 필터가 멈춰 기다리고, YUV ↔ RGBA 변환은 CPU 복사를 거친다. M5에서 줄인다.
- 실제 화면 재생(ProMotion 120Hz)에서 끊김이 없는지는 아직 눈으로 확인하지 않았다.
