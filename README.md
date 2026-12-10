# mfi — Apple silicon용 동영상 프레임 보간 (mpv + VapourSynth)

SVP처럼 mpv 재생 중에 중간 프레임을 만들어 넣는 VapourSynth 플러그인이다.
arm64 네이티브로 빌드하고 GPU는 Metal, 보간은 macOS VideoToolbox를 쓴다.

| 항목 | 상태 (2026-12-10) |
|---|---|
| 1단계: VideoToolbox 엔진 (`engine="vt"`) | **동작함.** 1080p 실시간, 4K는 실시간이 안 됨 |
| 2단계: Metal 엔진 (`engine="metal"`) | 설계만 있음 — [docs/plan.md](docs/plan.md) |
| 관련 알고리즘·논문 조사 | [docs/svp_algorithms_and_papers.md](docs/svp_algorithms_and_papers.md) |

## 구조

```
mpv ──(디코딩된 YUV 프레임)──► mfi.vpy ──► mfi.Interpolate
                                              │
                    YUV → RGBA16F (Metal) ────┤
                    VTFrameRateConversion ────┤  소스 프레임 쌍 하나당 한 번 호출
                    RGBA16F → YUV (Metal) ────┘  그 사이 출력 프레임을 한꺼번에 만든다
```

- 출력 프레임 n의 시각이 소스 프레임과 정확히 겹치면 소스를 그대로 내보낸다.
- 장면 전환(밝기 평균 차이가 `scene`을 넘음)에서는 보간하지 않고 가까운 소스 프레임을 반복한다.
- 입력: YUV 4:2:0 / 4:2:2 / 4:4:4, 8\~16비트. 색 행렬은 프레임 속성 `_Matrix`·`_ColorRange`를 따른다(없으면 크기로 BT.709/601을 고른다).

| 파일 | 내용 |
|---|---|
| `src/plugin.mm` | VapourSynth 필터: 시간 계산, 프레임 쌍 캐시, 장면 전환 |
| `src/vt_engine.mm` | VideoToolbox `VTFrameRateConversion` 엔진 |
| `src/metal_color.mm`, `src/shaders.metal` | YUV ↔ RGBA16F 변환 (Metal compute) |
| `src/engine.h` | 엔진 인터페이스 (2단계 Metal 엔진이 같은 자리에 들어간다) |
| `mpv/mfi.vpy` | mpv가 부르는 스크립트. 목표 fps는 디스플레이 주사율 |
| `tools/eval_pan.sh` | 정답 영상과 비교하는 품질 평가 |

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
| `MFI_QUALITY` | 0 | 1이면 VideoToolbox 품질 우선 모드 |
| `MFI_SCENE` | 0.12 | 장면 전환 문턱(0\~1). 0이면 끈다 |
| `MFI_MAX_PIXELS` | 2073600 (1920×1080) | 이보다 큰 영상은 보간하지 않는다 |
| `MFI_PLUGIN` | 스크립트 옆 `libmfi.dylib` | 플러그인 경로 |

## 측정 결과 (M5 Max, macOS 27.2)

### 품질 — `tools/eval_pan.sh`

정지 이미지를 알려진 속도로 패닝한 23.976fps 영상을 60fps로 바꾸고, 같은 경로로 직접 만든 60fps 정답과 비교했다. 10\~470번 프레임의 PSNR 평균이다.

| 방법 | 평균 PSNR | 가장 나쁜 프레임 |
|---|---:|---:|
| 프레임 반복 (`fps=60`) | 26.43 dB | 20.93 dB |
| 섞기 (`framerate=60`) | 27.61 dB | 23.14 dB |
| ffmpeg `minterpolate` (mci) | 30.66 dB | 24.21 dB |
| MVTools `FlowFPS` (SVP 엔진의 원조) | 34.39 dB | 26.91 dB |
| **mfi `vt`** | **37.86 dB** | **31.37 dB** |
| mfi `vt`, `quality=1` | 37.49 dB | 22.48 dB |

패닝은 쉬운 움직임이다. 가림·빠른 움직임·자막이 있는 실제 영상에서는 아직 평가하지 않았다.

### 속도 — `mpv --vo=null --untimed`, mpv 시작 시간 포함

| 입력 → 출력 | 실시간 대비 |
|---|---:|
| 1080p 23.976 → 60 | 1.65\~1.71배 |
| 1080p 23.976 → 120 | 1.36배 |
| 1080p 23.976 → 120, `quality=1` | 1.16배 |
| 4K 10비트 23.976 → 60 | **0.56배 (실시간 안 됨)** |

4K는 VideoToolbox 호출 하나가 약 54ms 걸려 24fps 예산(41.7ms)을 넘는다. 그래서 `mfi.vpy`는 기본으로 1080p보다 큰 영상을 보간하지 않는다. 4K는 2단계 Metal 엔진의 목표다.

### 정확도

- 정지 영상 왕복(YUV → RGBA16F → VideoToolbox → YUV): Y 49.9\~54.4 dB, U/V 56.7\~63.9 dB.
- 장면 전환: 감지기를 켜면 섞인 프레임 없이 넘어간다. 끄면(`MFI_SCENE=0`) VideoToolbox가 두 장면을 일그러뜨려 이어 붙인다. 문턱 0.12는 합성 영상으로만 확인했다.

## 알려진 한계

- mpv 인코딩 모드(`--o`)에서 끝의 프레임 2\~3개가 빠진다(480개 중 478개). 재생에는 영향이 없을 것으로 보지만 확인하지 않았다.
- VideoToolbox 호출이 끝날 때까지 필터가 멈춰 기다린다. 비동기로 바꾸면 1080p 여유가 더 생긴다.
- 실제 화면 재생(ProMotion 120Hz)에서 끊김이 없는지는 아직 눈으로 확인하지 않았다.
