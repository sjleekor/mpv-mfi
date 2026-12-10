# SVP(SmoothVideo Project)가 쓰는 알고리즘과 관련 논문

2026-12-10 조사. SVP 공식 위키와 각 논문의 색인(arXiv·dblp 등)을 근거로 정리했다.
근거마다 링크를 달았고, 확인하지 못한 것은 따로 표시했다.

---

## 0. 요약

SVP는 엔진을 둘 쓴다.

| 엔진 | 원리 | 뿌리가 되는 연구 |
|---|---|---|
| **기본 엔진 (SVPflow)** | 블록 매칭으로 움직임 벡터를 구하고, 그 벡터로 중간 프레임을 그린다 | 계층 블록 매칭, 고속 탐색(hexagon·UMH), 움직임 보상 프레임 보간(MCFI) |
| **AI 엔진 (RIFE)** | 신경망이 중간 프레임 쪽 흐름(intermediate flow)을 바로 추정해 합성한다 | RIFE (Huang et al., ECCV 2022)와 그 앞의 학습 기반 보간 연구 |

- 움직임 추정 플러그인 `svpflow1`은 **MVTools2를 고친 것이고 GPL로 공개돼 있다.**
- 프레임 합성 플러그인 `svpflow2`는 **소스가 비공개다.** 그래서 합성 단계가 어떤 논문을 그대로 구현했는지는 확인할 수 없다. 이 문서의 3절은 위키에 적힌 동작과 그에 맞는 고전 기법을 짝지은 것이다.
- SVP 위키는 논문을 직접 인용하지 않는다. 논문과의 연결은 파라미터 이름과 동작 설명에서 끌어낸 것이다.

---

## 1. SVP의 구조

SVP는 동영상 플레이어(mpv, MPC-HC/BE, IINA, VLC 등)에 붙어 재생 중인 영상을
AviSynth나 VapourSynth 필터 체인으로 통과시킨다. SVP 3.1부터 AviSynth용 SVPflow 플러그인을
썼고, SVP 4에서 여러 OS용 VapourSynth 플러그인이 더해졌다
([Manual:SVPflow](https://www.svp-team.com/wiki/Manual:SVPflow)).

처리 순서는 세 단계다.

```
SVSuper  ──►  SVAnalyse  ──►  SVSmoothFps
(계층 피라미드 생성)  (움직임 벡터 탐색)   (중간 프레임 합성)
  svpflow1           svpflow1              svpflow2
```

| 플러그인 | 역할 | 소스 |
|---|---|---|
| `svpflow1` | 움직임 벡터 탐색 | 위키 원문: "a deeply refactored and modified version of MVTools2 Avisynth plugin", "distributed under terms of the GNU GPL license". 개발자가 포럼에 소스 zip을 올렸다 ([forum](https://www.svp-team.com/forum/viewtopic.php?id=4129)) |
| `svpflow2` | 프레임 합성 | 위키 원문: "A closed-source frame rendering plugin" |

위키는 MVTools 저자 "Manao, Fizick, Tsp, TSchniede and SEt"에게 감사한다고 적었다.
MVTools는 AviSynth용 움직임 추정·보상 플러그인이다 ([AviSynth wiki: MVTools](http://avisynth.nl/index.php/MVTools)).

---

## 2. 움직임 추정 (`svpflow1`)

### 2.1 SVP가 구현한 것

[Manual:SVPflow](https://www.svp-team.com/wiki/Manual:SVPflow)의 `SVSuper`·`SVAnalyse` 파라미터에서 확인했다.

| 요소 | SVP 파라미터 | 내용 |
|---|---|---|
| **계층(피라미드) 탐색** | `SVSuper`, `main.levels`, `scale.down` | 원본을 여러 단계로 줄인 "super" 클립을 만들고, 거친 단계에서 찾은 벡터를 고운 단계에서 다듬는다. "coarse" 단계와 "finest" 단계의 탐색 설정이 따로 있다 |
| **서브픽셀 정밀도** | `pel` = 1, 2(기본), 4 / `scale.up` | 1/2·1/4 화소까지 벡터를 찾는다. 보간 필터는 bilinear·bicubic·Wiener 중 고른다 |
| **블록 크기·겹침** | `block.w` = 8, 16(기본), 32 / `block.overlap` = 0\~3(기본 2) | 겹침 3은 블록 크기의 1/2만큼 겹친다 |
| **탐색 방식** | `main.search.type` | 2 = Hexagon ("similar to x264"), 3 = UMH ("similar to x264"), 4 = Exhaustive(전역 탐색, 기본값) |
| **매칭 비용** | `main.search.satd` (기본 false) / `main.search.coarse.satd` (기본 true) | 가장 고운 단계는 SAD, 거친 단계는 기본으로 SATD를 쓴다. 위키는 SATD가 밝기 깜빡임·페이드에서 벡터를 더 잘 찾는다고 적었다 |
| **정제 단계** | `refine[]` | 단계마다 블록을 4등분해 다시 찾는다 |
| **예측 벡터와 벡터장 일관성** | `main.search.sort`, `coarse.trymany`, `penalty.*` (`lambda`, `pnbour`, `pglobal`, `pzero` 등) | 이웃·전역·0 벡터를 후보로 쓰고, 이웃과 다른 벡터에 벌점을 줘 벡터장을 매끈하게 만든다 |
| **방향** | `vectors` | 앞방향·뒷방향·양방향 벡터 |

### 2.2 관련 논문

**계층 블록 매칭** — `SVSuper`/`levels` 구조의 원형이다.

- M. Bierling, "Displacement estimation by hierarchical blockmatching," *Proc. SPIE 1001, Visual Communications and Image Processing '88*, pp. 942–951, 1988.
  저해상도에서 큰 창으로 대략 찾고, 고해상도로 내려가며 작은 창으로 다듬는다. 움직임 보상 필드 보간에 쓰는 것이 목적이었다. (SPIE 페이지와 DOI는 확인하지 못했다.)

**고속 블록 매칭 탐색** — `main.search.type`의 선택지와 같은 계열이다.
위키가 hexagon·UMH를 "x264와 비슷하다"고 적었고, x264의 `hex`·`umh`가 아래 논문들의 방식이다.

| 방식 | 논문 | 핵심 |
|---|---|---|
| 3단계 탐색(TSS) | T. Koga et al., "Motion-Compensated Interframe Coding for Video Conferencing," *Proc. NTC '81*, 1981 | 9점을 보고 보폭을 반으로 줄이길 반복한다. ±7 범위에서 225점 대신 25점만 본다. TSS의 출처로 보통 이 논문을 든다 |
| 새 3단계 탐색(NTSS) | R. Li, B. Zeng, M. L. Liou, "A new three-step search algorithm for block motion estimation," *IEEE TCSVT* 4(4):438–442, 1994. DOI [10.1109/76.313138](https://doi.org/10.1109/76.313138) | 실제 벡터가 0 근처에 몰린다는 점을 이용해 중심부를 먼저 촘촘히 본다 |
| 4단계 탐색(4SS) | L.-M. Po, W.-C. Ma, "A novel four-step search algorithm for fast block motion estimation," *IEEE TCSVT* 6(3):313–317, 1996. DOI [10.1109/76.499840](https://doi.org/10.1109/76.499840) | 5×5 → 3×3 중심 편향 패턴 |
| 다이아몬드 탐색(DS) | S. Zhu, K.-K. Ma, "A new diamond search algorithm for fast block-matching motion estimation," *IEEE Trans. Image Processing* 9(2):287–290, 2000. [dblp](https://dblp.uni-trier.de/rec/journals/tip/ZhuM00.html) | 큰 다이아몬드로 찾고 작은 다이아몬드로 마무리한다 |
| 육각형 탐색(HEX) | C. Zhu, X. Lin, L.-P. Chau, "Hexagon-based search pattern for fast block motion estimation," *IEEE TCSVT* 12(5):349–355, 2002. DOI [10.1109/TCSVT.2002.1003474](https://doi.org/10.1109/TCSVT.2002.1003474) | 6점 육각형 패턴이 다이아몬드보다 한 걸음에 더 넓게 본다. SVP `type=2`에 해당한다 |
| UMHexagonS | Z. Chen, P. Zhou, Y. He, Y. Chen, "Fast integer-pel and fractional-pel motion estimation for H.264/AVC," *J. Visual Communication and Image Representation* 17(2):264–290, 2006 (JVT 제안서 JVT-F017, 2002의 저널판) | 비대칭 십자 탐색 + 다중 육각형 격자 + 조기 종료. 큰 움직임에서 지역 최소에 빠지는 것을 줄인다. H.264 참조 SW(JM)에 들어갔고 x264 `umh`의 바탕이다. SVP `type=3`에 해당한다 |
| 예측 구역 탐색(EPZS) | A. M. Tourapis, "Enhanced predictive zonal search for single and multiple frame motion estimation," *Proc. SPIE 4671 (VCIP 2002)*, pp. 1069–1079 | 이웃·이전 프레임 벡터를 후보로 먼저 보고 조기 종료한다. SVP의 예측 벡터 정렬(`search.sort`)·다중 후보(`trymany`)와 같은 생각이다 |

**참 움직임 추정(true-motion estimation)** — 압축용 탐색과 목표가 다르다.
압축은 잔차가 작은 벡터면 충분하지만, 프레임 보간은 **실제 물체의 움직임**을 찾아야 화면이 깨지지 않는다.

- G. de Haan, P. W. A. C. Biezen, H. Huijgen, O. A. Ojo, "True-motion estimation with 3-D recursive search block matching," *IEEE TCSVT* 3(5):368–379, 1993. DOI [10.1109/76.246088](https://doi.org/10.1109/76.246088).
  블록마다 이웃 블록과 이전 프레임의 벡터에서 후보를 8개만 골라 비교한다. 계산이 적고 벡터장이 매끈하다. TV의 모션 스무딩 칩이 이 계열(3DRS)을 오래 썼다.
  **SVP가 3DRS를 쓴다는 근거는 없다.** SVP는 계층 블록 매칭 + 예측 후보 + 이웃 벌점(`penalty.pnbour`)으로 같은 목표(매끈한 참 움직임)를 노린다.
- G. de Haan, "Progress in motion estimation for consumer video format conversion," *IEEE Trans. Consumer Electronics* 46(3):449–459, 2000. DOI [10.1109/30.883392](https://doi.org/10.1109/30.883392). 3DRS 기반 포맷 변환 칩을 정리한 글이다.

---

## 3. 중간 프레임 합성 (`svpflow2`, 비공개)

### 3.1 SVP가 구현한 것

`SVSmoothFps`의 `algo` 값이 합성 방식을 정한다. 아래 설명은 위키 원문을 옮긴 것이다.

| `algo` | 위키 설명 | 풀이 |
|---|---|---|
| 1 | "sharp picture without any blending, moves pixels by motion vectors from next frame to current" | 한 방향 벡터로 화소를 옮긴다. 섞지 않아 선명하다 |
| 2 | "moves pixels from the nearest (in terms of time) frame so it uses both backward and forward vectors." "Recommended for 2D animations" | 시간상 가까운 프레임에서 가져온다 |
| 11 | "time weighted blend of forward and backward partial motion compensations" | 앞·뒤 프레임을 각각 움직임 보상하고 시간 비율로 섞는다 |
| **13 (기본)** | "same as 11th but with dynamic median added. Produces minimum artifacts but with noticeable halos around moving objects" | 중간값 필터로 깨짐을 줄이지만 물체 둘레에 후광(halo)이 남는다 |
| 21 | "11th plus additional cover/uncover masking to minimize halos and improve frame edges" | 가려지는 곳·드러나는 곳을 따로 처리한다 |
| 23 | "21th plus extra vectors from adjacent frames for further decreasing of halos" | 이웃 프레임 벡터를 더 써서 후광을 더 줄인다 |

그 밖의 장치:

- **가림 처리**: `mask.cover`(가려짐/드러남 영역), `mask.area`(벡터가 나쁜 영역을 덜 보간).
- **장면 전환 감지**: `scene.mode`(기본 3, 적응형). 블록 SAD가 큰 블록이 일정 비율(`scene.limits.blocks`, 기본 20)을 넘으면 장면 전환으로 보고 보간 대신 프레임을 반복하거나 섞는다.
- **GPU 렌더링**: `SVSuper gpu=1`로 켠다. 위키의 `gpuid` 설명에 "1st GPU device on 1st **OpenCL** platform"이라고 적혀 있다. GPU 렌더링에서는 블록 단위가 아니라 화소 단위 보상만 쓴다(`block`이 "always off with GPU rendering").
- **NVIDIA Optical Flow**: 하드웨어 광학 흐름을 쓰는 `SVSmoothFps_NVOF`도 있다. 위키 설명은 "TODO!"로 비어 있다.

### 3.2 관련 논문

| 기법 | 논문 | SVP와의 관계 |
|---|---|---|
| 겹침 블록 움직임 보상(OBMC) | M. T. Orchard, G. J. Sullivan, "Overlapped block motion compensation: an estimation-theoretic approach," *IEEE Trans. Image Processing* 3(5):693–699, 1994. DOI [10.1109/83.334974](https://doi.org/10.1109/83.334974) | 블록이 겹치게 보상하고 창 함수로 섞어 블록 경계 깨짐을 줄인다. SVP의 `block.overlap`과 블록 단위 합성이 이 방식이다 |
| 양방향 움직임 추정 FRUC | B.-T. Choi, S.-H. Lee, S.-J. Ko, "New frame rate up-conversion using bi-directional motion estimation," *IEEE Trans. Consumer Electronics* 46(3):603–609, 2000. [dblp](https://dblp.uni-trier.de/rec/journals/tce/ChoiLK00.html) | 보간할 프레임 위치에서 양쪽으로 벡터를 찾으면 구멍·겹침이 생기지 않는다. SVP `algo=11` 이상의 앞·뒤 보상 혼합과 같은 생각이다 |
| 확장 양방향 추정 | S.-J. Kang, K.-R. Cho, Y. H. Kim, "Motion compensated frame rate up-conversion using extended bilateral motion estimation," *IEEE Trans. Consumer Electronics* 53(4):1759–1767, 2007. DOI [10.1109/TCE.2007.4429281](https://doi.org/10.1109/TCE.2007.4429281) | 움직임 궤적을 넓게 찾고 양방향 보간에 가중치를 준다 |

후광(halo)과 가림(occlusion)은 움직임 보상 보간의 오래된 난제다.
앞 프레임에만 있거나 뒤 프레임에만 있는 화소는 양쪽 벡터가 맞지 않는다.
SVP의 `algo=21/23`과 `mask.cover`가 이 문제를 겨냥한다.

---

## 4. AI 보간: RIFE

### 4.1 SVP가 구현한 것

[RIFE AI interpolation](https://www.svp-team.com/wiki/RIFE_AI_interpolation) 위키에서 확인했다.

| 항목 | 내용 |
|---|---|
| 엔진 | **TensorRT**(NVIDIA 전용, ncnn보다 "up to 100% faster") 또는 **ncnn/Vulkan**(AMD, Apple M 시리즈도 됨) |
| VapourSynth 플러그인 | TensorRT: [vs-mlrt](https://github.com/AmusementClub/vs-mlrt) / ncnn: [VapourSynth-RIFE-ncnn-Vulkan](https://github.com/styler00dollar/VapourSynth-RIFE-ncnn-Vulkan) |
| 모델 | 4.4, 4.6을 기본 제공(4.6이 더 좋고 10\~15% 느림). 다른 모델은 직접 넣을 수 있다 |
| 요구 사양 (위키 기준) | 1080p 48fps에 RTX 3070 이상(일반), TensorRT로는 RTX 2060 이상 |

### 4.2 RIFE 논문

Z. Huang, T. Zhang, W. Heng, B. Shi, S. Zhou,
"Real-Time Intermediate Flow Estimation for Video Frame Interpolation," *ECCV 2022*.
[arXiv:2011.06294](https://arxiv.org/abs/2011.06294) · 코드 [megvii-research/ECCV2022-RIFE](https://github.com/megvii-research/ECCV2022-RIFE) (작가 사본 [hzwer/ECCV2022-RIFE](https://github.com/hzwer/ECCV2022-RIFE))

- **IFNet**: 기존 방식은 두 프레임 사이 양방향 광학 흐름을 먼저 구하고 그것을 시점 t로 옮겨 근사했다. RIFE는 **t → 0, t → 1 흐름(intermediate flow)을 거친 단계에서 고운 단계로 바로 추정한다.** 미리 학습된 광학 흐름 모델에 기대지 않는다.
- **특권 증류(privileged distillation)**: 학습 때 정답 중간 프레임을 보는 교사 모델이 흐름을 내고, 그 흐름으로 학생 모델(IFNet)을 감독한다. 학습이 안정된다.
- **시간 인코딩**: t를 입력으로 넣어 임의 시점 보간을 할 수 있다.
- **속도**: Super SloMo·DAIN보다 4\~27배 빠르다고 보고했다. README에는 2080Ti에서 720p 2배 보간이 30fps 넘게 나온다고 적혀 있다.

**주의**: SVP가 쓰는 4.x 모델은 [hzwer/Practical-RIFE](https://github.com/hzwer/Practical-RIFE)에서 나왔다.
이 저장소는 "built on RIFE and SAFA"라고 적었고, 논문과 다른 학습 틀로 만든 실용 모델이다.
4.x의 성능을 ECCV 논문의 결과로 인용하면 안 된다.

### 4.3 RIFE까지 이어진 학습 기반 보간 연구

| 연도 | 논문 | 핵심 |
|---|---|---|
| 2017 | S. Niklaus, L. Mai, F. Liu, "Video Frame Interpolation via Adaptive Convolution," *CVPR 2017*. [arXiv:1703.07514](https://arxiv.org/abs/1703.07514) | 화소마다 2D 커널을 CNN이 예측해 움직임과 합성을 한 번에 한다 |
| 2017 | 같은 저자, "Video Frame Interpolation via Adaptive Separable Convolution" (SepConv), *ICCV 2017*. [arXiv:1708.01692](https://arxiv.org/abs/1708.01692) | 2D 커널을 1D 커널 둘로 나눠 메모리를 줄인다 |
| 2018 | H. Jiang et al., "Super SloMo: High Quality Estimation of Multiple Intermediate Frames for Video Interpolation," *CVPR 2018*. [arXiv:1712.00080](https://arxiv.org/abs/1712.00080) | 양방향 흐름을 t 시점으로 선형 근사하고, 가시성 맵으로 가림을 처리한다. 임의 시점 보간 |
| 2018 | D. Sun et al., "PWC-Net: CNNs for Optical Flow Using Pyramid, Warping, and Cost Volume," *CVPR 2018*. [arXiv:1709.02371](https://arxiv.org/abs/1709.02371) | 피라미드 + 워핑 + 비용 볼륨. 학습 기반 흐름 추정의 표준 골격 |
| 2019 | W. Bao et al., "Depth-Aware Video Frame Interpolation" (DAIN), *CVPR 2019*. [arXiv:1904.00830](https://arxiv.org/abs/1904.00830) | 깊이로 가림을 판단한다. 품질은 좋지만 느리다. RIFE의 비교 대상 |
| 2020 | S. Niklaus, F. Liu, "Softmax Splatting for Video Frame Interpolation," *CVPR 2020*. [arXiv:2003.05534](https://arxiv.org/abs/2003.05534) | 미분 가능한 전방 워핑. 여러 화소가 한 곳에 몰리면 softmax 가중치로 고른다 |
| 2020 | Z. Teed, J. Deng, "RAFT: Recurrent All-Pairs Field Transforms for Optical Flow." [arXiv:2003.12039](https://arxiv.org/abs/2003.12039) | 전체 쌍 상관 볼륨 + 반복 정제. 정확하지만 무겁다 |
| 2022 | F. Reda et al., "FILM: Frame Interpolation for Large Motion," *ECCV 2022*. [arXiv:2202.04901](https://arxiv.org/abs/2202.04901) | 크기에 무관한 특징 피라미드로 큰 움직임을 다룬다 |

---

## 5. 광학 흐름의 기초

블록 매칭과 학습 기반 흐름 모두 아래 두 논문의 "밝기 불변" 가정에서 출발한다.

- B. K. P. Horn, B. G. Schunck, "Determining optical flow," *Artificial Intelligence* 17(1–3):185–203, 1981. DOI [10.1016/0004-3702(81)90024-2](https://doi.org/10.1016/0004-3702(81)90024-2).
  밝기 불변 + 전역 매끈함 제약으로 조밀한 흐름을 푼다.
- B. D. Lucas, T. Kanade, "An Iterative Image Registration Technique with an Application to Stereo Vision," *Proc. IJCAI '81*, pp. 674–679. [IJCAI](https://ijcai.org/proceedings/1981/127).
  작은 창 안에서 최소제곱으로 이동량을 푼다. 국소 흐름 추정의 뿌리다.

---

## 6. 확인하지 못한 것

| 항목 | 상태 |
|---|---|
| `svpflow2`의 실제 합성 알고리즘 | 비공개라 확인할 수 없다. 3절은 위키 설명에 맞는 고전 기법을 짝지은 것이다 |
| `svpflow2`가 MVTools 코드에서 왔는지 | SVP 개발자와 MVTools 쪽 주장이 엇갈린다는 포럼 글이 있다고 검색 요약에 나왔다. 원문은 읽지 않았다 |
| `svpflow1` 소스의 최신성 | 포럼에 올라온 zip이 지금 배포본과 같은지 확인하지 않았다 |
| TSS를 Koga et al.의 것으로 보는 것 | 관행적인 인용이다. 논문 원문에서 직접 확인하지 못했다 |
| IEEE·SPIE 논문의 DOI | dblp·색인 메타데이터로만 확인했다. 출판사 페이지는 열지 않았다. 다이아몬드 탐색(Zhu & Ma 2000)의 DOI는 확인하지 못해 dblp 링크만 달았다 |
| Bierling 1988, EPZS 2002 | 인용 정보만 확인했다. 원문과 DOI는 확인하지 못했다 |
| SVP의 NVIDIA Optical Flow 모드 | 위키 설명이 비어 있어 내부 동작을 확인하지 못했다 |
