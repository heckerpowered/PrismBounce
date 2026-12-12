# PrismBounce 原生 Vulkan 版

这套功能接在 Fabric 26.3 的静态场景渲染器里。游戏相机可以移动，场景几何和发光材质在加载时读取，日月位置与月相跟随游戏。修改 JVM 参数后需要重启。主分支的体素版和这个原生版单独使用。

## 选择 JAR

同一个游戏实例只放入一个原生渲染 JAR，也不要同时加载体素版。两种构建共用场景、渲染功能和普通 F2 截图入口。

| 文件 | 使用条件 |
| --- | --- |
| `prismbounce-native-standalone.jar` | Minecraft 26.3、Fabric Loader、Java 25、Vulkan。可直接比较采样与调度，不依赖 mc-dlss、Streamline 或 Fabric Command API。直接显示原生画面，省去 6 张 RR 引导图，没有 RR、异步 RR、帧生成和 Bloom。 |
| `prismbounce-native.jar` | 完整版，额外需要匹配的补丁版 mc-dlss、Streamline 以及 Fabric Command API v2。保留原有 RR 和 Bloom 接口。 |

将所选文件放入 `mods`。两个版本均需外部静态场景。只放 JAR、未设置 `prism.native.scene` 时仍显示原版世界。

## 从源码构建

已有 JAR 可跳过。用 JDK 25 在 `prototype\vulkan-native` 下运行 PowerShell。将 `PRISM_CLASSPATH` 设为命名版 26.3 客户端类路径，用分号分隔，包含 Minecraft 本体与依赖、Fabric Loader、Mixin、LWJGL（含 Vulkan、shaderc）和 JOML。完整版还需要 Fabric Command API v2、补丁版 mc-dlss 和嵌套的 Streamline JAR。可用 `-ClassPath $cp` 直接传入。

```powershell
.\build.ps1 -Standalone
```

构建完整版时省略 `-Standalone`。生成的 JAR 位于 `build`。保留源码包中的 `prototype\native-emission` 与 `prototype\native-section` 同级目录。前者提供构建源码，后者用于生成硬件射线元数据。依赖与私有场景均不随源码包分发。

## 启动

将以下内容作为 JVM 参数传给启动器，替换场景路径。`scene.properties` 的目录需要有 `geometry.pbm`、`materials.mtl`、`emission.pbe`。文件示例见 [README](README.md)。下方的波前预设会对首个样本使用复用管线。`samples=1` 表示每个像素一条主要相机路径，辅助候选仍会发射射线。

```text
-Dprism.native.scene=D:\Prism\scene\scene.properties
-Dprism.transport=wavefront
-Dprism.restir=combined
-Dprism.rt.clustered=false
-Dprism.rt.partitioned=false
-Dprism.rt.dispatch=ser
```

| 选择 | 生效方式 |
| --- | --- |
| 原有渲染模式 | 只给场景路径，默认 `legacy`。无需移除新 JAR。 |
| 实时光传输 | `-Dprism.transport=realtime`。首个散射点最多采两类光源，后续每次最多一类。支持体积多次散射、镜面路径 MIS 和世界空间方向引导。 |
| 独立参考 | `-Dprism.transport=reference`。逐类采光，关闭引导和显式镜面连接，保留相同的场景、镜头与介质模型。 |
| 合并采样 | `-Dprism.transport=unified`，默认 `combined`。用 `-Dprism.restir=independent` 单独运行材质、光源和大气采样。独立模式保留相同的次表面散射比例，也可开启 `area=true` 使用同一光圈。 |
| 波前调度 | `wavefront` 需要 `combined`。初始间接路径按反弹分阶段处理，复用和额外样本留在最终着色器。 |
| 严格硬件 | `-Dprism.native.rays=hardware` 要求匹配的场景元数据和设备。默认 `auto` 在不可用时允许软件 BVH。 |
| SER | 关闭 CLAS、PTLAS 后选择 `ser`。不支持时改走 compute。直接指定 `-Dprism.rt.dispatch=compute` 可固定计算路径。 |

## 实时光传输

沿用场景路径，选择下列启动参数。在场景文件中从 `samples=1` 起步。默认硬件自动选择仍然生效。

```text
-Dprism.native.scene=D:\Prism\scene\scene.properties
-Dprism.transport=realtime
```

- 实时档与参考档都忽略 `prism.restir`，停用 SHaRC 和 F2 VCM。两者默认用俄罗斯轮盘终止路径，分别从第 2 次和第 3 次延续开始。手动设置 `maxBounces` 或 `maxInterfaces` 会截断路径并可能损失能量。
- 实时档的 `guiding` 默认开启。每个渲染器最多使用 6 MiB 保存采样统计，受 `historyMiB` 限制。可用 `-Dprism.guiding=false` 关闭。上一轮数据只影响本帧的抽样分布。
- 独立版可用 `-Dprism.accumulate=true` 在色调映射前逐帧平均线性 HDR。参考档默认开启，实时档默认关闭。每像素需 16 字节，若超出历史预算或设备范围，启动日志 `PRISM_ACCUMULATION` 会说明回退原因。完整版由 RR 负责重建。
- 画面累积要求相机、分辨率、采样数、云层和日月光照状态保持一致。太阳移动也会重置累积。固定太阳可用 `-Dprism.celestial=false`。比较两个档位时请保持相同的累积设置。
- 完整版实时档遇到带光学标记的场景时，默认向 RR 提供镜面运动。加 `-Dprism.opticalMotion=false` 可关闭。独立版、无光学标记或手动关闭时，实时档省去这张引导图。无标记场景仍追踪雾和云的多次散射。
- 封闭介质需要 MTL1 光学标记或与原包匹配的 `fog-optics.bin`。启动日志中的 `PRISM_MEDIA` 给出介质栈容量。密度场、吸收、散射系数与色散设置见 [光学体积](TRANSPORT.md#optical-volumes)。
- 实时档和参考档默认追踪近场空气分子与气溶胶散射。散射点可以被场景遮挡，也能接收方块发光和间接光。远处天空在捕获范围外查表。设置 `-Dprism.atmosphere=false` 会一并关闭近场分子和气溶胶散射，雾和云仍独立生效。
- 新档位的实际帧时、噪声与运动稳定性仍待实测。采光次数不能直接换算为总射线数或帧率。

## 日月与云层

主世界天空默认使用 `-Dprism.celestial=true -Dprism.moonPhase=auto`。日月位置和月相取自当前帧，支持自定义时间线。固定月相只影响渲染，月亮仍会升落。例如在夜间用 `-Dprism.moonPhase=first_quarter` 预览上弦月。启动和换月相时可在 `PRISM_CELESTIAL` 日志中查看读到的月相与角度。

| 月相 | `prism.moonPhase` | 月面亮区占比 |
| --- | --- | --- |
| 满月 | `full_moon` | 100% |
| 亏凸月 | `waning_gibbous` | 85.4% |
| 下弦月 | `third_quarter` | 50% |
| 残月 | `waning_crescent` | 14.6% |
| 新月（朔） | `new_moon` | 0% |
| 蛾眉月 | `waxing_crescent` | 14.6% |
| 上弦月 | `first_quarter` | 50% |
| 盈凸月 | `waxing_gibbous` | 85.4% |

相同高度、晴空下的直射月光按亮区面积变化。盈和亏的亮面方向相反。新月没有直射月光，仍保留微弱的夜空底光和场景自发光。月相会影响月面、物体照明与软阴影、间接光、天空散射和体积雾。月相切换、日月中心跨越地平线或大幅跳时会重置光照历史。

云层与月相独立。看向月亮的视线和从地面射向月亮的光线分别穿过云图，因此一个位置看到的遮挡不会套用到整片场景。云图沿用捕获版的固定图案，不模拟实时风雨。

`-Dprism.moonStrength=0.015` 设置满月的光照系数（0 到 1），`-Dprism.moonRadiusDegrees=1.25` 设置月面角半径（0.1° 到 10°）。增大半径会加宽半影，同一月相下的总光照强度保持不变。默认值用于画面表现，未按实测照度标定。

`-Dprism.celestial=false` 恢复固定太阳。没有主世界天空的维度也会保留固定光源。`scene.properties` 中的 `skyScale` 同时缩放日、月和天空，设为 0 时只保留场景光源。

## 功能开关索引

下表采用合并采样预设。布尔开关用 `-Dprism.名称=true` 或 `false`。所有名称区分大小写。完整的算法范围和默认值见 [TRANSPORT](TRANSPORT.md)。

| 清单 | 功能 | 开关或条件 |
| --- | --- | --- |
| 01–02 | 稳健原点偏移、Hashed Alpha | 偏移共用。`hashedAlpha`、`coverageMips` 默认开。 |
| 03–05 | 发光纹理、三角形立体角、Warp Product | 纹理分布由 PBE1 数据生成。`solidAngle`、`warpProduct` 默认开。 |
| 06–07 | 天空、日月独立采样、Portal | `skySampling` 默认开。门户从 `transport.properties` 读取。 |
| 08 | ReGIR | `regir=grid`、`onion` 或 `off`。 |
| 09 | CLTC、EON BRDF | `cltc`、`eon` 默认开，粗糙度由场景控制。 |
| 10–16 | 材质专用着色器、SER 活跃状态精简、半精度、活跃路径压缩、子组队列、射线排序、有界工作组 | `wavefront` 下使用 `materialShaders`、`halfState`、`subgroupQueue`、`raySort`、`persistentThreads`、`waveGroups=1024`、`waveMiB=64`。SER 独立选择。 |
| 17–18 | PT 压缩、时域梯度 | PT 每条 16 字节，`temporalGradient` 默认开。 |
| 19–21 | Area、Conditional、Two-Level Monte Carlo | `area` 和 `twoLevel` 默认关，`conditional` 默认开。`twoLevel` 使用六方向入射光缓存，每个渲染器增加 4 MiB。 |
| 22–24 | 世界空间持久储存、神经稀疏采样、ReSTIR-MCMC | `worldReservoirs` 默认开。`adaptive=true` 同时启用 `neural`，可单独关闭网络。`mcmc` 默认关。 |
| 25–26 | ReSTIR SSS、协作过滤 | `sss` 需要散射半径大于零，散射比例为 0 到 1，同材质三角形必须有共边连接。`collaborative` 需要子组 shuffle 和 ballot，关闭后仍做双线性过滤。`bilinear=false` 使用最近邻。 |
| ReSTIR DI / GI / PT Enhanced | 直接、间接、联合重放、互配邻居、重复计数 | `di`、`gi`、`pt`、`jointPT`、`spatial` 默认开。`spatial` 允许第一帧就使用当前帧的配对候选。`jointPT` 依赖 DI 和 PT。`disocclusion` 在历史失效后补选当前帧邻居，`colorTarget` 按 RGB 均方根选择候选。 |
| ReSTIR PG、NEE-AT | 路径引导、全局和局部光源反馈 | `guiding`、`neeAT` 默认开。 |
| Volumetric ReSTIR、Hillaire | 近地雾的本地光、天空、日月光复用和大气查找表 | `volumeReuse`、`atmosphere` 默认开。 |
| ReSTIR SMS / MNEE | 光滑平面反射及至多两段玻璃折射，复用本地光、日月和天空的界面序列 | `sms`、`extendedGlass` 默认开。需要光学材质或 `fog-optics.bin`。没有本地光源也可以用日月和天空。关掉 `sms` 仍保留 DI 的发光点复用。 |
| SHaRC | 训练、解析和查询世界空间辐射缓存 | `-Dprism.sharc=true -Dprism.sharc.sdk=D:\SDK\SHARC`。需要[指定 SDK 版本](TRANSPORT.md#spatially-hashed-radiance-cache)和对应设备特性。 |
| Hero Wavelength / RGB2Spec | 四波长材质与照明 | `spectral=true`。可放入 `srgb.coeff`，缺省使用内置拟合。 |
| Adaptive Sub-1 SPP、V-Buffer | 动态刷新着色，保持全分辨率可见性及引导图 | `adaptive=true`。`maxReuseFrames=8` 限制每个像素连续跳过的次数，设为 0 会全量刷新。V-Buffer 在 `combined` 中常开。 |
| GPU Light Tree、Ray Cone | GPU 建树和材质纹理足迹 | `gpuLightTree`、`rayCone` 默认开。 |
| BLAS 压缩、Opacity Micromap | 常规 KHR 三角形加速结构 | `rt.compact=true`、`rt.opacity=true`。两者均会关闭 CLAS 和 PTLAS。 |

## 场景参数

以下示例保存在 `scene.properties` 同目录的 `transport.properties`，按场景实际坐标、材质编号调整。门户由捕获空间中的一个角和两条边定义，只引导采样。`material.7` 中的编号从 0 起。距离单位为方块。

```properties
roughness=0.6
material.7.roughness=0.85
material.7.scatterRadius=0.06
material.7.scatterWeight=0.5
apertureRadius=0.02
focusDistance=8
portals=1
portal.0=4 1 5, 2 0 0, 0 3 0
```

从原始区块捕获包生成硬件元数据和微映射需要 Python 3.10+ 和 NumPy。目标目录应已有上述场景文件，且没有旧的射线元数据。程序会对照三角形顺序和材质指纹，拒绝覆盖。

```powershell
python .\prepare_ray_layout.py D:\Prism\captures D:\Prism\scene --opacity-level 5
```

启用 OMM 后使用基础层透明度，部分透明的微三角形由着色器决定。`-Dprism.rt.compactMiB=64` 限制每一批压缩目标的存储量。`-Dprism.historyMiB=272` 控制每个渲染器的两份历史缓冲和当前帧配对候选的总预算。它不包含可见性缓冲、光源反馈、波前队列和其他 GPU 资源。

## 仅普通 F2 截图使用 VCM

`unified` 和 `wavefront` 默认开启 `f2Vcm`。按截图键（支持改键）后锁定相机、日月位置、月相和云层参数，默认每个渲染帧累积一次。`f2Samples=16`、`f2LightLog2=17` 和 `f2Radius=0.125` 分别控制迭代次数、每轮发光路径数量的以 2 为底的指数、初始合并半径。`f2MergeLimit=32` 限制每个邻近哈希桶的采样量，支持 1 到 1024。保存沿用游戏截图目录、命名和通知。

光源路径可从发光方块、太阳、月面亮区和天空出发。日月和天空的首个连接顶点限于相机周围 64 格，范围外由相机路径估计。

高分辨率截图可设 `-Dprism.f2Rows=256`，每帧只处理 256 行，减轻单帧工作量。每轮只构建一次光子图。例如 2160 行、16 轮需要 144 个渲染帧。默认 0 表示整幅图一起算。

截图仅含原生场景，不含 HUD、DLSS 和显示后处理。离开场景或改变渲染目标会取消未完成的截图。常规帧、全景和其他调用者的截图不运行 VCM。`-Dprism.f2Vcm=false` 可恢复普通截图。

## 启动日志

`PRISM_TRANSPORT`、`PRISM_PASSES`、`PRISM_WAVEFRONT` 和 `PRISM_RESTIR` 记录生效的变体、采样及存储。`PRISM_NATIVE_RAYS` 表示实际射线后端。`PRISM_RT_OPACITY_MICROMAP`、`PRISM_OMM_DISABLED` 和 `PRISM_BLAS_COMPACT` 分别记录微映射启用、回退和压缩进度。`PRISM_SHARC_INIT` 或 `PRISM_SHARC_DISABLED` 表示外部缓存状态。
