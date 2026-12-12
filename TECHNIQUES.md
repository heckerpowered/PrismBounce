# PrismBounce 技术清单与原始资料

## 实时光传输 · 2026-12-12

**适用分支为 `codex/path-transport`。** 下表记录已接入的代码。此版本尚未编译着色器、运行游戏或测量帧时，旧版 RTX 记录不作为本版的性能或画质结论。

保留 `-Dprism.native.scene=…`，加上 `-Dprism.transport=realtime`，并在 `scene.properties` 中从 `samples=1` 起步。仅提供场景路径仍会选 `legacy`。需要独立对照时改用 `-Dprism.transport=reference`。详见 [Windows 启动选项](prototype/vulkan-native/WINDOWS.md) 和 [传输设置](prototype/vulkan-native/TRANSPORT.md)。

| 技术 | 用在什么地方 | 实现与资料 |
| --- | --- | --- |
| 路径追踪、俄罗斯轮盘和折射补偿 | 相机、间接光和体积散射共用路径状态。实时档默认从第 2 次延续开始轮盘，参考档从第 3 次开始。存活路径除以存活率，用折射率比的平方补偿辐亮度变化。两个档位默认都不设置人为反弹上限。 | `prism-primary.comp`、`optical-leg.glsl`，[PBRT 积分效率](https://pbr-book.org/4ed/Monte_Carlo_Integration/Improving_Efficiency) |
| 分层直接光采样与多重重要性采样（MIS） | 首个散射点在有可用日月盘时为它保留一次采样，再从面光源和天空中选一类。后续散射点每次最多选一类。路径保留抽样前各类光源的概率，命中光源或天空时直接用于 MIS。直采和方向引导共享一次历史表头读取。一次采样可能需要多段可见性射线。 | `next-event.glsl`、`triangle.glsl`、`sky.glsl`。沿用 GPU 光源树、发光纹理分布、三角形立体角和窗口引导。 |
| 直达光的保守半球剔除 | 对当前单面漫反射表面，先查询光学几何包围盒。确认没有反射、折射能把光引入正面时，再用光源树包围盒和日月盘角半径剔除不可见光源类别。背向直线仍可用来寻找折射界面。体积散射保留全方向采样。 | `next-event.glsl`、`chord.glsl`。后续双面或透射材质需要按各自的散射方向调整这个条件。 |
| 世界空间在线路径引导 | 按方块位置、朝向和当前介质索引，记录首个表面事件的八个等投影立体角分区及两类直采得分。每个 4×4 像素块最多一条训练路径。只用上一轮统计调整采样分布，当前帧重新追踪并计算贡献。方向引导的混合权重上限为 62.5%。 | `directional-guide.glsl`、`ReservoirLayout.java`。双缓冲每个渲染器最多 6 MiB，受 `historyMiB` 限制。可用 `-Dprism.guiding=false` 关闭。[路径引导原理](https://doi.org/10.1111/cgf.13227) |
| 平面流形直采（MNEE）与镜面路径 MIS | 支持一次平面反射、一至两组分离的透明面以及单层介质向空气的出口。用斯涅尔定律、射线微分与牛顿迭代重建光路。按面积或立体角雅可比、菲涅耳分支概率、光源与平面选择概率转换密度。无法重建的路径保留延续贡献。参考档只靠延续跨越这些界面。 | `manifold.glsl`、`interior.glsl`、`optical-leg.glsl`，[MNEE](https://doi.org/10.1111/cgf.12681)、[镜面流形采样](https://rgl.epfl.ch/publications/Zeltner2020Specular) |
| 减少重复求交与采样计算 | 光学几何包围盒外可直接查遮挡。范围内的直线连接复用最近命中作为折射起点。镜面按面积与均匀分布混合抽样。平行平板用带区间保护的牛顿法。同一路径只构造一次 Sobol 基点，各反弹分别扰乱维度。三角形立体角直接采样保留正向密度，纹理提议和延续命中仍反算几何密度。体积顶点省去表面余弦变换。 | `FogGlassPlanes.java`、`chord.glsl`、`triangle.glsl`、`prism-primary.comp` |
| 嵌套介质、吸收与全内反射 | 读取 MTL1 或匹配的 `fog-optics.bin`。用优先级和相接面处理非栈序退出。吸收随传播距离及网格密度积分变化。16 字节介质栈按场景材质数压缩，实际容量见 `PRISM_MEDIA` 日志。静态捕获中相机只旋转时复用所属介质。 | `TransportMedia.java`、`media.glsl`、`density.glsl`，[介电界面](https://pbr-book.org/4ed/Reflection_Models/Dielectric_BSDF)、[透射率](https://pbr-book.org/4ed/Volume_Scattering/Transmittance) |
| 参与介质、多次散射与体素遍历 | 指数高度雾使用光学厚度反演，周期云图用 XZ 平面 DDA 遍历，跨格时更新整数索引，角点同时推进两轴。相机自由程和阴影透射率共用同一遍历。带密度场的封闭介质使用三维 DDA。无光学标记的场景省去界面追踪，保留雾和云的多次散射。散射方向按 Henyey–Greenstein 相函数采样。阴影连接显式计算透射率，随机路径通过存活概率计入散射消光。 | `prism-primary.comp`、`scattering.glsl`、`optical-leg.glsl`、`density.glsl`，[PBRT 体积路径积分](https://pbr-book.org/4ed/Light_Transport_II_Volume_Rendering/Volume_Scattering_Integrators) |
| 日月盘、月相与大气 | 从世界读取日月角度和八种月相。按月面亮区等面积采样，两个盘重叠时累加混合概率密度。天空、直射、玻璃后方和体积散射共享方向及可见性模型。远场大气查表从局部空气边界开始。 | `CelestialLighting.java`、`celestial.glsl`、`atmosphere.glsl`，[Hillaire 大气模型](https://doi.org/10.1111/cgf.14050) |
| 近场瑞利散射与气溶胶散射 | 在捕获几何与远地形包围盒内采样空气自由程，和雾、云取最近事件。瑞利相函数按解析逆分布采样，RGB 混合提议按存活或碰撞概率补偿。气溶胶使用 HG 相函数。空气事件参与场景遮挡、直接采光和多次反弹。 | `local-air.glsl`、`scattering.glsl`、`TransportTables.java`。[PBRT 通道混合采样](https://pbr-book.org/3ed-2018/Light_Transport_II_Volume_Rendering/Sampling_Volume_Scattering)、[Bruneton 大气散射模型](https://ebruneton.github.io/precomputed_atmospheric_scattering/atmosphere/functions.glsl.html) |
| 可选光谱传输与色散 | `-Dprism.spectral=true` 使用四波长包。配置 `medium.N.abbeNumber` 后，以两项 Cauchy 关系近似折射率。第一次色散时保留主波长并补偿一次。着色和可见性连接按相同波长计算折射与吸收。 | `spectral.glsl`、`TransportMedia.java`，[Hero Wavelength](https://doi.org/10.1111/cgf.12419)、[RGB2Spec](https://rgl.epfl.ch/publications/Jakob2019Spectral) |
| RR 镜面运动引导 | 完整版保留第一表面深度，沿较强的菲涅耳分支追踪最多四个静态平面界面。单镜面用虚像，其余光路从上一帧相机反求方向，失败时回退到第一表面。针孔首样本方向相同时复用前两次命中。向 RR 传递 RG16F 格式的 NDC 位移。实时档没有光学标记或关闭此项时省去引导图的分配和写入，每个渲染像素少 4 字节图像数据。 | `optical-motion.glsl`、`NativeReconstruction.java`。可用 `-Dprism.opticalMotion=false` 关闭。[Streamline RR](https://github.com/NVIDIA-RTX/Streamline/blob/main/docs/ProgrammingGuideDLSS_RR.md)、[mc-dlss 引导接口](https://github.com/snowmii/mc-dlss/blob/d2ca18c8f587a451ec4c4c2dbb9f3c5f7b689ed1/src/main/kotlin/me/snowmii/dlss/api/RayReconstruction.kt) |
| 静止画面渐进累积 | 独立版在限幅和色调映射前逐帧平均线性 RGB，保留光谱转换产生的负分量。每像素三路 FP32 加帧计数，共 16 字节。相机或实际光照输入改变时丢弃旧值。超出历史预算或设备范围时回退到单帧输出。 | `PrimaryCompute.java`、`ReservoirLayout.java`、`prism-primary.comp`。参考档默认开，实时档可加 `-Dprism.accumulate=true`。 |

**适用范围与误差来源**

- 原生场景从相机射线开始求交。此分支覆盖已捕获几何和已标注的光学体积。动态实体、粒子及全部游戏绘制环节仍需单独核对。PBR 材质由另一项并行工作负责。
- `realtime` 和 `reference` 都绕开 ReSTIR 储存样本、SHaRC 辐亮度查询、F2 VCM 和加载边界淡雾。参考档逐类采样可用光源，关闭在线引导和显式镜面连接。两者都使用现有显示路径，RR 和色调映射后的画面不能直接用于判断积分误差。
- 显式设置 `maxBounces` 或 `maxInterfaces` 会截断路径。超过介质栈容量的路径会终止。几何需要封闭并正确朝外。任意曲面焦散、强色散及低采样数下的细小光源仍可能产生较大方差。
- 云图为固定的四格高体积，每段最多追踪 1728 格云层。近场空气采用平面高度分布，包围盒外延 1 格，上限为海平面以上 10 千米。月亮亮度、云层相函数、大气查表及 RGB 光谱重建都含模型假设。镜面运动只描述静态场景中的一条主导光路，折射引导在具体 RR 模型上的效果待实机确认。

## 历史记录 · 2026-12-09

以下保留当时的实机证据和研究队列。本分支的接入状态以上表为准。

更新：2026-12-09。**实测**表示至少有一条具体路径在实机验证，不代表默认开启或完整复现论文。**原型**表示隔离集成、编译或离线证据，尚未验收；**排队**表示没有可宣称完成的项目实现。链接用于归因与复现，不等于代码已移植或获得再分发授权，见 原工作区的 `THIRD_PARTY_NOTICES.md`。

## 已接入或有实机证据

| 技术 | PrismBounce 状态 | 原始资料 |
| --- | --- | --- |
| Vulkan 全路径追踪、蒙特卡洛／BSDF／NEE 与 MIS | 原生区块、贴图及面光源走自有 Vulkan 主路径，不依赖 Iris；动态内容尚未全覆盖，不能把全场景「除 UI 外零光栅」标为完成。 | [PBRT 4e：Path Tracing](https://pbr-book.org/4ed/Light_Transport_I_Surface_Reflection/Path_Tracing)、[Importance Sampling](https://pbr-book.org/4ed/Monte_Carlo_Integration/Improving_Efficiency) |
| Minecraft 原生网格、材质图集、Alpha Cutout | 实测：原版区块网格、UV 与贴图采集；历史 shaderpack 仅作实验。普通 alpha 测试不等于 Hashed Alpha。 | [Fabric API](https://github.com/FabricMC/fabric)、[区块捕获与网格](prototype/native-section/README.md)、[图集](prototype/atlas/README.md) |
| KHR Ray Query、BLAS/TLAS、软件 BVH 回退 | 实测：RTX 5080 上原生区块硬件求交；不支持或缺布局数据时有软件 BVH 路径。 | [Khronos Ray Tracing 指南](https://docs.vulkan.org/guide/latest/extensions/ray_tracing.html)、[Ray Query](https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_ray_query.html)、[加速结构](prototype/vulkan-native/ACCELERATION.md) |
| Opacity Micromap（OMM） | 实测：四态 KHR OMM 路径；切图材质仍需逐场景检查边缘一致性。 | [VK_KHR_opacity_micromap](https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_opacity_micromap.html) |
| RTX Mega Geometry：CLAS、PTLAS | 隔离实测：聚簇和分区结构均运行过；较小动态场景不保证比普通 KHR 路径快。内存驻留、按命中请求几何是独立任务。 | [NVIDIA RTX Mega Geometry 样例](https://github.com/nvpro-samples/vk_lod_clusters)、[CLAS](https://docs.vulkan.org/refpages/latest/refpages/source/VK_NV_cluster_acceleration_structure.html)、[PTLAS](https://docs.vulkan.org/refpages/latest/refpages/source/VK_NV_partitioned_acceleration_structure.html) |
| SER、Compute 工作组重排 | 实测：SER 在 RayGen 变体运行过，不是普通 Compute；目前不宣称全场景收益。工作组重排是另外一项。 | [VK_EXT_ray_tracing_invocation_reorder](https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_ray_tracing_invocation_reorder.html)、[NVIDIA Compute 工作组重排](https://developer.nvidia.com/blog/optimizing-compute-shaders-for-l2-locality-using-thread-group-id-swizzling/) |
| DLSS Ray Reconstruction 与重建引导缓冲 | 实测：实际游戏 4K 输出，内部 1920×1080，提供深度、法线、反照率和运动等引导。异步 RR 隔离测过，不默认开启，回调次数不等于 Present 或 FPS。 | [NVIDIA RR 集成指南](https://github.com/NVIDIA-RTX/Streamline/blob/main/docs/ProgrammingGuideDLSS_RR.md)、[mc-dlss](https://github.com/snowmii/mc-dlss) |
| PBR、薄叶透射、玻璃／水 | 现有材质和个别玻璃／水隔离用例有证据。逐方块完整材质、叶片多层透射、全部动态内容与光学边界未验收。 | [PBRT 4e：Reflection Models](https://pbr-book.org/4ed/Reflection_Models)、[Dielectric BSDF](https://pbr-book.org/4ed/Reflection_Models/Dielectric_BSDF) |
| 纹理驱动的真实面光源（PBE1） | 实测：火把、灯笼等原版三角形按 UV 发光，直接采光和相机命中分别核查；不把 Bloom 当照明。不是“全方块 PBR”或纹理重要性采样全部完成。 | [PBRT 4e：Area Lights](https://pbr-book.org/4ed/Light_Sources/Area_Lights)、[本项目面光源](prototype/native-emission/README.md) |
| 有限体积传输、局部光照雾、太阳圆盘 | 实测离线路径和原生 RTX 定向见证：实际远处火把能产生散射贡献；透射、可见性、相函数与局部估计分开。路径见证不等于整个画面的亮度或玻璃／体积闭环验收。 | [PBRT 4e：Transmittance](https://pbr-book.org/4ed/Volume_Scattering/Transmittance)、[辐射传输方程](https://www.pbr-book.org/4ed/Light_Transport_II_Volume_Rendering/The_Equation_of_Transfer)、[等角距离采样](https://doi.org/10.1111/j.1467-8659.2012.03148.x) |
| Hillaire 大气／天空 LUT、有限路径散射 | ATM1 查找表和实际 RTX 主／二次路径隔离验过；仍在查复杂几何、玻璃与局部气溶胶的统一输运。并非完整复刻 Unreal Sky Atmosphere。 | [Hillaire 2020 原论文](https://doi.org/10.1111/cgf.14050)、[作者参考实现](https://github.com/sebh/UnrealEngineSkyAtmosphere) |
| SHaRC 空间哈希辐射缓存 | NVIDIA SDK 的 Update / Resolve / Query 隔离跑过；2077 风格训练、查询和画质门槛未完成。 | [NVIDIA SHaRC 集成](https://github.com/NVIDIA-RTX/SHARC/blob/main/docs/Integration.md)、[CDPR 的 2077 ReSTIR 课程讲义](https://intro-to-restir.cwyman.org/presentations/2023ReSTIR_Course_Cyberpunk_2077_Integration.pdf)；后续 SHaRC 见 GPU Zen 3 第 7 章，[出版公告](https://forums.developer.nvidia.com/t/just-released-gpu-zen-3-advanced-rendering-techniques/317621) |
| Standard Bloom、Compute FFT Convolution、Local Exposure | 实测／可选：Lethal 移植与高斯 Bloom；特定正式出图另用已安装 UE 的原版核。原生 4K 同口径对齐未验收，不把独立的 Fog Glow 说成 UE 核。 | [Epic Bloom 官方说明](https://dev.epicgames.com/documentation/unreal-engine/bloom-in-unreal-engine)、[Local Exposure／后处理](https://dev.epicgames.com/documentation/unreal-engine/post-process-effects-in-unreal-engine)、[本项目 Bloom](prototype/vulkan-native/BLOOM.md) |
| 多区块远景代理、自适应分级、球形大气与几何 | 实测：真实存档 16 区块合页，在 185.75 格有 RTX 命中；独立 Minecraft 种子粗地形另有 4K 约 210 km 的命中。后者不是庄园远景，不是实时加载、动态驻留或 200 km 性能达标。 | [Geometry Clipmaps 原项目](https://hhoppe.com/proj/geomclipmap/)、[Transvoxel 作者页](https://transvoxel.org/)、[NVIDIA Hit-based Streaming](https://github.com/nvpro-samples/vk_lod_clusters/blob/main/docs/hitbased_streaming.md) |
| GPU 粗地形／读取已有区块 | 5080 实测过 CUDA 粗噪声与已有区块方块索引解码；原版 26.3 密度子图已做离线数学对照与编译，整个区块生成未搬到 GPU。 | [CUDA Driver API](https://docs.nvidia.com/cuda/cuda-driver-api/)、[C2ME GPU 世界生成项目](https://github.com/RelativityMC/C2ME-fabric)（外部实现参考，不是项目依赖） |

## 原型、尚未验收或排队

| 技术 | 状态 | 原论文或作者资料 |
| --- | --- | --- |
| ReSTIR DI | 排队／有局部直接光候选，不能称为完整 ReSTIR DI。 | [Bitterli 等，2020](https://doi.org/10.1145/3386569.3392481) |
| **ReSTIR GI** | **未验证接入**，不等同于普通间接光、SHaRC 或 DLSS RR。 | [Ouyang 等，2021](https://doi.org/10.1111/cgf.14378)／[NVIDIA 页面](https://research.nvidia.com/publication/2021-06_restir-gi-path-resampling-real-time-path-tracing) |
| ReSTIR PT、PT Enhanced | 隔离重用、足迹和去重候选；Enhanced 整套未验收。 | [GRIS／ReSTIR PT](https://doi.org/10.1145/3528223.3530158)、[PT Enhanced](https://research.nvidia.com/labs/rtr/publication/lin2026restirptenhanced/)、[RTXDI 接入说明](https://github.com/NVIDIA-RTX/RTXDI/blob/main/Doc/RestirPT.md) |
| Volumetric ReSTIR | 体积散射验证和局部光重采样不等于完整时空复用。 | [Lin、Wyman、Yuksel，2021](https://doi.org/10.1145/3478513.3480499)、[作者项目页](https://graphics.cs.utah.edu/research/projects/volumetric-restir/) |
| ReGIR、GPU Light Tree | 排队／原型；现有局部光源概率格不是 ReGIR。 | [NVIDIA RTXDI ReGIR](https://github.com/NVIDIA-RTX/RTXDI/blob/main/Doc/Integration.md)、[Conty Estevez 与 Kulla 的 Light Tree](https://doi.org/10.1145/3084363.3085028) |
| NEE-AT、ReSTIR PG | 排队。 | [Temporal Sample Reuse for NEE and Path Guiding](https://diglib.eg.org/items/59693e52-e4ae-41af-b865-49377917a8cd)、[ReSTIR PG](https://research.nvidia.com/labs/rtr/publication/zeng2025restirpg/) |
| 三角立体角、乘积分布、环境贴图、Portal、发光纹理重要性 | 部分 CPU／隔离候选；环境天空雾 MIS 有真实 RTX 小样对照，但不能一并默认开启。 | [PBRT 三角形采样](https://pbr-book.org/4ed/Shapes/Triangle_Meshes)、[Projected Solid-Angle Sampling](https://doi.org/10.1111/cgf.14060)、[环境光采样](https://pbr-book.org/4ed/Light_Sources/Infinite_Area_Lights)、[Portal-Masked Sampling](https://doi.org/10.1111/cgf.12674) |
| EON 与 CLTC、ReSTIR SSS | EON/CLTC 为材质与采样候选，叶片透光不等于 ReSTIR SSS；后者排队。 | [EON／CLTC 原论文](https://www.jcgt.org/published/0014/01/06/)、[ReSTIR SSS 作者页](https://mircowerner.com/publications/restir-sss.html) |
| Robust Ray Origin Offset、Hashed Alpha、Ray Cone | 偏移与 Hashed Alpha 有 CPU 测试；Ray Cone 待接入。 | [NVIDIA 射线起点偏移](https://developer.nvidia.com/blog/solving-self-intersection-artifacts-in-directx-raytracing/)、[Hashed Alpha](https://research.nvidia.com/labs/rtr/publication/wyman2017hashed/)、[Ray Cones](https://research.nvidia.com/publication/2021-04_improved-shader-and-texture-level-detail-using-ray-cones) |
| 光谱／Hero Wavelength、V-Buffer、Sub-1 SPP | 隔离光谱与导引研究，防止把实验当生产默认。 | [Hero Wavelength Spectral Sampling](https://doi.org/10.1111/cgf.12419)、[Jakob–Hanika RGB 到光谱](https://rgl.epfl.ch/publications/Jakob2019Spectral)、[Visibility Buffer 原论文](https://jcgt.org/published/0002/02/04/) |
| MNEE、ReSTIR SMS、F2 VCM | 研究队列；隔离 Snell 折射不是这些算法的完整实现。 | [MNEE](https://doi.org/10.1111/cgf.12681)、[ReSTIR SMS 原论文](https://research.nvidia.com/labs/rtr/publication/hong2025partition/)、[VCM 作者项目](https://iliyan.com/publications/VertexMerging/) |
| Wavefront／路径压缩、子组队列、Ray Sorting、持久线程 | 隔离实验按依赖顺序做；不保证组合增益。 | [PBRT 4e：GPU Wavefront](https://pbr-book.org/4ed/Wavefront_Rendering_on_GPUs)、[NVIDIA Warp-aggregated Atomics](https://developer.nvidia.com/blog/cuda-pro-tip-optimized-filtering-warp-aggregated-atomics/) |
| 材质专用 Shader、SER Live State、混合精度、Reservoir 压缩 | 有编译／CPU 候选；先保证可见性和数值，再评估优化。 | [PBRT GPU 材质与队列](https://pbr-book.org/4ed/Wavefront_Rendering_on_GPUs)、[NVIDIA RTXDI PT](https://github.com/NVIDIA-RTX/RTXDI/blob/main/Doc/RestirPT.md) |
| 时域梯度、Area / Conditional ReSTIR、ReSTIR-MCMC | 时域梯度在候选验证；其余排队。 | [Schied 等的时域梯度](https://www.momentsingraphics.de/HPG2018.html)、[Area ReSTIR](https://research.nvidia.com/labs/rtr/publication/zhang2024area/)、[Conditional ReSTIR](https://research.nvidia.com/labs/rtr/publication/kettunen2023conditional/)、[ReSTIR-MCMC](https://doi.org/10.1145/3629166) |
| Two-Level Monte Carlo、世界空间持久 Reservoir、Collaborative Texture Filtering | 排队，不能把组合收益当成项目实测。 | [Neural Two-Level Monte Carlo](https://doi.org/10.1111/cgf.70050)、[World-Space Persistent Reservoirs](https://diglib.eg.org/items/b0687f13-c94b-4237-a3ce-f615607a22ac)、[Collaborative Texture Filtering](https://research.nvidia.com/labs/rtr/publication/akeninemoller2025collaborative/) |
| 3D Geo-MipMap、HLOD 分区、驻留、Hit-based Streaming、BLAS Compaction | 代理几何已通过有限的实机命中；相机移动时近区接替、驻留与实时冷加载未验。 | [Epic World Partition/HLOD](https://dev.epicgames.com/documentation/unreal-engine/world-partition---hierarchical-level-of-detail-in-unreal-engine)、[Epic Nanite](https://dev.epicgames.com/documentation/unreal-engine/nanite-virtualized-geometry-in-unreal-engine)、[Vulkan 加速结构规范](https://docs.vulkan.org/spec/latest/chapters/accelstructures.html) |
| DLSS SR/FG/MFG、Reflex、旋转异步重投影 | RR 已实测不等于上述功能全部完成；超扫裁切旋转是 CPU 参考。 | [NVIDIA Streamline 集成](https://developer.nvidia.com/rtx/streamline)、[NVIDIA Reflex](https://developer.nvidia.com/performance-rendering-tools/reflex)、[本项目重投影参考](prototype/late-warp/README.md) |

神经自适应稀疏采样仍是研究方向；没有选定并接入单一论文里的联合采样／降噪方案，不把 DLSS RR 当作其替代实现。
