# Windows 上测试 Minecraft 超远景

测试包内的 `prism-ultrafar.jar` 可以直接放进 Minecraft Java 26.3 的 Fabric 客户端。原版负责近景，模组在天空之后、原版地形之前，对一个远景地块投射射线。随包地块已经生成，第一次测试只需游戏和 Fabric。CUDA 用于从种子生成自己的地块。

## 逐像素对照使用的区段代理

在 Minecraft 26.3 中，给同一份单人主世界存档和材质配置使用 `-Dprism.far.exactScene=/absolute/path/snow.pxm`。游戏中可以将视距调到 8 区块。PXM 保存烘焙后的区段面、UV、顶点色、光照和绘制层。原版绘制就绪的区段优先，其他可见区段从档案提交到同一地形深度缓冲。树叶使用原版裁切材质，透明方块随相机重新排序。雾和投影使用档案记录的视距与客户端视距中的较大值。严格对照模式只显示有实际区段几何覆盖的远景。原有种子和高度场演示使用下节参数。

制作档案时可在单独一次启动中传 `-Dprism.far.exportExact=/absolute/path/snow.pxm`。先将存档保存在目标机位，设好采集视距。地形编译完成且机位和可见区段数稳定三秒后，客户端将当时可见的区段写到该路径，同名档案会被替换。这是单次视图的世界空间网格快照，世界编辑、光照烘焙或资源变化后应重新采集。记录里包含世界种子、模型与材质资源指纹和图集尺寸。它可独立于远处区块的加载与模拟使用。

本次雪山机位为 960×540、垂直 FOV 60°。在 Mac 上先用原版视距 32 取得原图，随后在同一冻结世界降到 8，仅用原版已提交的近景和档案绘制。用 `mac/compare_exact.py` 比较原图、原版复测以及代理的 D32 深度。脚本检查原分辨率的深度和每像素 4×4 个独立偏移样本，并在每个首交深度裁面上取双向最近距离的最大值，单位为成图像素。

### 按固定机位的像素覆盖生成三角形代理

通过 GPU 反馈在原版面中筛选实际参与投影的三角形，可以从中景开始简化。区段代理保留原版 UV、树叶裁切、顶点光照和完整透明层。生成、逐采样验收和回退步骤见 [中远景代理说明](mac/PROJECTED.md)。

### 合并共面的不透明方块面

用 Python 3 和 NumPy 从 PXM1 烘焙合并网格。输入为上述档案和本机 26.3 客户端 JAR，两个输出路径须为新文件。

```powershell
py -3 merge_faces.py snow.pxm minecraft-client.jar snow-merged.pxm face-repeat.zip
```

把 `face-repeat.zip` 放入客户端 `resourcepacks` 并启用，再将 `prism.far.exactScene` 指向 `snow-merged.pxm`。PXM2 记录配套地形着色器的指纹，加载失败时客户端日志中的 `PRISM_EXACT` 会给出原因。

每个区段独立合并同一平面上朝向、图集区域、UV 方向、对角线、顶点颜色和光照一致的完整单位面。当前支持 16×16 纹素的方形区域，按原方块周期重复采样。叶片裁切、水面、模型的小面和自定义索引绘制保留原网格。大矩形改变 GPU 的三角形设置和深度插值，共面本身不能保证像素级等价。

校准固定机位时，先捕获原版与全量合并版的中心和 4×4 偏移帧，包括不透明深度。以下命令读取捕获前缀，列出投影范围与超差样本重叠的矩形，再从原档生成保留这些单位面的版本。

```powershell
py -3 mac/select_face_merges.py captures/stock captures/merged snow-merged.pxm keep-split.json
py -3 merge_faces.py snow.pxm minecraft-client.jar snow-view.pxm view-pack.zip --keep-split keep-split.json
```

换用新档案和配套资源包，独立复测后用 `mac/compare_exact.py` 验收。筛选依赖机位、投影、分辨率和实测深度。移动相机后同一网格仍可绘制，新视图的误差需要重新测量。

## 雪山与超远景连续覆盖测试

使用 Minecraft Java 26.3 默认主世界，种子 123456789。将本次包内的 JAR 放入客户端 mods，四个数据文件放在同一目录。假设解压到 `D:\PrismFar`，把下列参数加入启动器 JVM 参数，重新启动实例。

```text
"-Dprism.far.field=D:\PrismFar\continuous10km.pft" "-Dprism.far.surface=D:\PrismFar\scene.pfs" "-Dprism.far.landscape=D:\PrismFar\mid-apron.pfl" "-Dprism.far.distantLandscape=D:\PrismFar\far.pfl"
```

用旁观模式，在晴天正午执行 `/tp @s 3072.5 152 512.5 77 9`。Mac 对照使用垂直视场 60°、960×540。每像素默认发射 2×2 条主射线，使用 `-Dprism.far.samples=1` 可测单采样性能。从十万格外朝同一地块的机位是 `/tp @s -112288 350 0 -90 0.12`。

| 数据 | 画面来源和范围 |
| --- | --- |
| scene.pfs | 512×512 格的三维已生成存档，保留方块状态和空气，用客户端方块模型的面纹理、雪层高度、植被透明度与群系染色。特殊模型部分简化。 |
| mid-apron.pfl | 1792×1024 格真实存档，每一格记录地面与树冠，中心高度之间以三角形连接。与三维数据重叠的列使用同一份存档。实测区外增加64格带，加载时将带内估计高度平滑接到远景，原版采样高度保持原值。 |
| far.pfl | 32,768×32,768 格范围，每 32 格一个中心样本。GPU 密度地形和原版群系决定输入，地表材质、海水和冠层颜色根据观测与规则估算。筛选后的纹理平均值用于亚像素覆盖。 |
| continuous10km.pft | 原 CUDA 密度格式。单独使用时保留原有多段垂直占据求交；启用 far.pfl 后最外层采用连续地表，对洞口、建筑、独立树木和世界改动均有局限。 |

原版当前已绘制和已知全空气的 16³ 区段保留所有权。其余位置优先使用已知三维数据、再依次使用中景和超远景。代理颜色来自烘焙时选择的客户端资源，切换材质包需要重新烘焙数据才能反映贴图变化。精确和中景数据由离线原版生成器或已有存档提供，最外层的气候抽样在 CPU 执行。当前客户端读取固定数据文件。

独立 Mac 渲染与误差检查见 [复现说明](mac/ORACLE.md)。完整游戏和原生 Vulkan 路径追踪器有各自的着色器与性能统计。

## 第一次进游戏

1. 准备 Minecraft Java **26.3**、**Fabric Loader 0.19.5 或更高**及 Java 25 或更高，先用只有这个模组的客户端实例。将 `prism-ultrafar.jar` 放进该实例的 `mods`。
2. 建一个默认世界类型的主世界，种子填 **123456789**，启用命令。内置地块占 X 从 8192 至 12287、Z 从 −2048 至 2047，共 4096×4096 格，水平步长 16 格。模组根据实际单人世界种子启用，模型是天然地形密度实体。选平坦、自定义生成或修改过该区域的存档会与模型不同。
3. 按顺序输入下面三条命令。第三条把相机移到地块以西约八千格、朝向中心。东面地平线附近应该出现着色地形。可关闭原版云减少遮挡，按 F1 隐藏界面，再用 F2 截图。

```mcfunction
/gamemode spectator
/time set noon
/tp @s 0 400 0 -90 1.7
```

将相机移到距地块西缘**恰好十万格**的位置，朝正东、略微俯视。镜头中的地形只占地平线上的一小段，实际像素数由分辨率和 FOV 决定。

```mcfunction
/tp @s -91808 400 0 -90 0.17
```

默认持续启用分层模式。日志 `logs/latest.log` 可搜索 `PRISM_ULTRAFAR active=true`，以及种子、原点、采样间距。多人客户端需另传 `-Dprism.far.serverSeed=实际种子`。此参数只用于客户端核对代理，服务器本身无需安装模组。

## 同一机位测性能

在启动器的 **JVM 参数**加上 `-Dprism.far.mode=compare`，重新进入上述固定机位。锁定 FOV、分辨率和原版视距，关闭垂直同步、帧率限制和插帧，等近景区块稳定后保持相机不动至少 **2160 个渲染帧**。测试模式按 off → flat → hierarchy 循环，每档 360 帧，舍弃开头 60 帧。off 阶段地形暂时消失是预期现象。退出游戏后，从实例的 `prism-ultrafar/ultrafar-*.csv` 读取结果。若切了机位，汇总程序按视图和分辨率分开计算。

```powershell
py -3 .\summarize.py 'D:\Minecraft\instance\prism-ultrafar\ultrafar-实际文件名.csv'
```

| 指标 | 读法 |
| --- | --- |
| `frame_interval_ms` | 两次连续天空渲染入口之间的墙钟时间，包含游戏工作、等待及性能记录开销。用 off 和 hierarchy 的同机位中位数、P95 看整帧代价。 |
| `far_pass_gpu_ms` | GPU 时间戳覆盖远景绘制命令，含采样与着色。用 flat 和 hierarchy 比较遍历成本。无绘制、时间戳不可用或读取未完成时留空。 |
| `submit_cpu_ms` | 当帧准备相机、裁剪、上传常量及提交绘制的 CPU 时间；首次上传地形也计入。 |
| `measured` / `drawn` | 已过预热 / 发出了绘制命令。汇总跳过预热和视野外的绘制；可见性被近景遮挡时仍可产生 GPU 成本。 |

固定模式可用 `off`、`flat`、`hierarchy`，单档记录另加 `-Dprism.far.profile=true`。两种求交使用相同几何、采样和着色。`-Dprism.far.samples=2` 表示每像素 2×2 条主射线，可选 1 至 4。`-Dprism.far.shadow=true` 使远景表面额外向太阳追踪遮挡；比较时固定时间和天气。日志 `hierarchy_load_cpu_ms` 包含读盘和构建层级的耗时。

## Windows 用 CUDA 生成地块

源代码随测试包内的 Git bundle 提供。在解压目录打开 PowerShell，已安装 Git 时执行以下命令。

```powershell
git clone -b codex/mc-ultrafar .\PrismBounce-ultrafar.bundle PrismBounce
git clone https://github.com/bonquifo/minecraft-terrain-cuda.git minecraft-terrain-cuda
git -C minecraft-terrain-cuda checkout bde7134d2883b4ff482c9a6019ca74408c26dea0
```

需要支持 C++20 的 NVIDIA CUDA Toolkit、匹配的 NVIDIA 驱动、Visual Studio 2022 C++ 桌面开发和 CUDA 的 VS 集成、CMake 3.24+、Python 3/NumPy。首次导出原版 26.3 生成图还需 JDK 25 并设置 `JAVA_HOME`。在 VS 2022 开发者 PowerShell 中从上面的解压目录执行，输出选择新文件名。

```powershell
powershell -ExecutionPolicy Bypass -File .\PrismBounce\prototype\far-terrain-cuda\Generate-Field.ps1 -Upstream .\minecraft-terrain-cuda -OutFile .\custom.pft -Seed 123456789 -X 8192 -Z -2048 -Span 4096 -Pitch 16
```

程序在 GPU 上按种子评估稀疏噪声格点和密度带，批量输出占据位。CPU 准备种子表、收集结果并写文件。一次运行打印 `cuda_classify_ms`（每批 GPU 事件时间之和，包含格点和分类）及 `generation_wall_ms`（含初始化、传输及文件输出）。构建后改参数可直接重复运行，例如：

```powershell
.\PrismBounce\prototype\far-terrain-cuda\build\Release\prism_proxy.exe --field 123456789 8192 -2048 4096 16 another.pft
Get-FileHash .\another.pft, .\demo.pft
```

同种子、同原点、同跨度、同步长时可用两份文件的 SHA-256 比较 Windows CUDA 结果和随包 Mac 参考。游戏的 JVM 参数增加 `"-Dprism.far.field=D:\terrain\custom.pft"`，重启并打开匹配种子的世界。每边列数须为 2 的幂且至多 1024，原点对齐步长。固定 16 格的演示档用于超远景，近距离检查单方块几何可单独生成小范围、步长 1 的地块。

## 几何与路径追踪

每列保存 Y 从 −64 到 319 的 384 个占据位，允许多个地表、悬挑和洞。运行时从叶节点逐层汇总占据高度的上下界并上传一次。每条射线先裁剪到地块盒，再跳过与高度范围分离的节点，进入可能命中的列才查占据位。四叉树界限对所存代理是保守的。粗格取中心列，缺少树木、结构、水、地表材质与玩家改动，无法保证对整幅原版画面的次像素误差。测试版只加载一个固定地块，尚无随相机移动的生成调度或按访问频率转换网格的逻辑。

测试 JAR 使用世界空间求交绘制主射线和可选的地块自阴影。连续地形测试的数据和材质来源见下节。单独加载 PFT 密度地块时使用客户端资源包中的石头贴图。远景未写入原版深度缓冲，原版实体没有来自此地块的投影。需要测多次反弹时，用分支的 [原生路径追踪模块](../vulkan-native/README.md) 单独构建原生测试 JAR，沿用其 mc-dlss、Streamline 和外置近景配置，并额外传 `"-Dprism.native.farField=D:\terrain\demo.pft"`。该入口将远景与近景的最近命中合并，给主射线、漫反射反弹和阴影求交共用。原生入口另有既有的雾和 RR 深度范围，十万格的 RR 表现仍需目标机验证。两个测试入口分别启动。

自行重建便携 JAR 时，设置 `PRISM_CLASSPATH` 为已有的 Minecraft 26.3 客户端及库、Fabric Loader 和 Sponge Mixin classpath，运行 `py -3 prototype/far-terrain-mc/build_client.py`。Windows 的 classpath 条目用分号分隔。

## 已测范围

Apple M3 上用 MoltenVK 执行共享求交着色器，在 8192 和 100000 格各测两个角度，共 131072 条射线。逐列和分层的命中、命中距离及面法线逐条一致。十万格正视机位的 32768 条射线，叶列查询由 3760059 次降至 18513 次。两档各交替运行 15 次，略去前三次后，带访问计数的 GPU dispatch 中位数分别为 0.782 和 0.098 ms。逐机位数值见包内 `mac-gpu-reference.json`。这是独立 GPU 测量；Windows 客户端帧时间与 CUDA 生成时间由目标机记录。
