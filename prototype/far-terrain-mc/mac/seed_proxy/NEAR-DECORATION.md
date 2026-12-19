# Minecraft 26.3 雪林和方块面验证

本文记录早期的局部验证和独立包。当前的种子生成、固定视角对照和压缩测量见 [采样验证](SAMPLED-VIEW.md)。

此程序单独验证 26.3 的 trees_grove 候选树、树冠形状，以及原版可见模型面。run_grove.py 在固定机位将同批次生成的树冠、侧面、积雪和环带地表写入 candidate.pxm。世界种子和区块坐标在 GPU 上派生装饰随机流。资源包提供各方块状态的模型、UV 和相邻面遮挡表。

grove_placement.metal 的三个阶段分别选择树种、抽取大小和生成树冠。调用方在选择与大小之间执行地表谓词，在大小与树冠之间检查空间。分开这些阶段可以在种植失败时保留原版随机流的位置。模型验证覆盖直立云杉原木、云杉树叶和一至八层积雪。场景中的积雪放置、树木间的遮挡和顶点光照需要世界邻域数据。

## 在 macOS 上重测局部几何

使用 build_mac.sh 输出的 generated/surface.metal。验证输入目录包含 grove-probes.bin（每条为小端 int32 的区块 X、Z 和环境编号），models.be、sides.bin、grove-oracle/expected.bin 和 geometry-ref.be。前两张模型表只依赖当前资源包。后两个文件仅在最后由比较器打开。当前样本约定前三个环境依次为雪地净空、树干受阻、基底不合格。方块面核使用前 24 个样本覆盖八种雪层厚度。

从 seed_proxy 目录运行下列命令。DATA 指向上述独立远景测试输入目录。

```sh
xcrun clang++ -std=c++20 -O2 -fobjc-arc -fno-objc-msgsend-selector-stubs -mmacosx-version-min=15 -Imetal metal/near/grove_probe.mm -framework Foundation -framework Metal -o "$DATA/grove-probe"
python3 metal/near/prepare_models.py "$DATA"
"$DATA/grove-probe" metal/generated/surface.metal metal/near 123456789 9 47 "$DATA/grove-probes.bin" "$DATA/grove-final.bin" "$DATA" "$DATA/model-quads.bin"
python3 metal/near/verify_models.py "$DATA"
```

参考世界生成驱动通过 OrderedDecoration.prepare 对所有可能写入目标区块的 FEATURES 任务按 Z、X 排序，等待当前任务完成后请求下一个。原版 TERRAIN 依赖由游戏自己调度。最后请求 FULL 和照明。区块列表同时包括使用者需要的照明邻域；列表外侧的生成顺序并不等价于在无限平面上按坐标排序。


## 从空目录生成 256～1,536 格的同机位测试代理

run_grove.py 接受已编译的 26.3 噪声图、仅含原版 16 区块深度和相机参数的近段 view、相机区块坐标、原版绘制范围坐标、静态资源包模型表和快照标头。它用种子筛选雪林候选区，在 GPU 上依次求地表、群系、细雪与树木，把原版模型面输出到 Minecraft 原有图层。树木放置采用按 Z、X 排列的写入顺序。CPU 准备坐标、提交运行并整理输出文件。新目录中的 result.json 单列流程耗时，终点为写完这一段的快照。

```sh
python3 full_view_inputs.py "$NATIVE" "$ATLAS" "$VIEW" --radius-blocks 1536
python3 metal/near/run_grove.py --graph "$GRAPH" --view "$VIEW" --camera-chunks "$CAMERA_CHUNKS" --native-footprint "$FOOTPRINT" --models "$MODELS" --header "$HEADER" --output "$NEW_DIRECTORY"
```

实验固定在种子 123456789 的雪山机位、960×540 和原版 16 区块前景。群系采样按原版区块内 X、Y、Z 次序解决气候参数平局。细雪会提高世界表面高度，种树的水深过滤会在抽取树种前拒绝这一列。雪林地表暂缺一部分地表规则和邻区其他装饰。雪林外的中景仍用地形网格，当前模型着色采用简化天空光。候选区筛选、透明和切割几何、环境光遮蔽与顶点光照均需接受逐像素验证。结果中的树木和方块面数只对应本次候选区。

独立原版对照从空存档运行 OrderedDecoration，实际使用 SectionCompiler 烘焙材质和网格。SavedLights 只在原版对照烘焙时读取该参考存档的最终天空光和方块光。

原版对原版控制使用两个从零生成的新存档，在一个渲染帧中共享相同的相机、原版 16 区块前景和材质动画时间，分别绘制两份独立烘焙的远景。逐一比较中心和 4×4 子像素采样的 RGBA8 和 D32。

## 由全部可见群系生成同机位近段

`metal/near/run_region.py` 是独立实验入口，覆盖原版 16 区块前景之外至 1,536 格的相机范围。它使用新的输出目录。相机区块坐标扩展三圈，纳入邻区装饰写入和光照传播。GPU 对每列求地形与群系，在地表上下保留有限的方块状态，计算洞穴、矿物、植被和积雪，再传播天空光，依据相机和原版前景深度筛选模型面。按 X + 3Z 分批写入保证相互影响的装饰按 Z、X 顺序执行。CPU 生成坐标和索引，提交 Metal 任务，将生成的四边形按原版图层和区段写成 PXM。没有预生成的内圈代理作为输入。

独立包需要 macOS 15 或更高版本、Metal、Xcode 命令行工具及带 NumPy 的 Python 3。在解压后的 near-metal 目录执行以下命令，参数指定一个尚不存在的目录。

```sh
PYTHON=python3 bash generate.sh /tmp/near-candidate
```

包内 input/graph 存放噪声图和静态表，input/assets 存放 26.3 资源模型、遮挡、群系和装饰索引。视点固定在种子 123456789 的 (3072.5, 152, 512.5)，偏航 77°、俯仰 9°、垂直视场角 60°、960×540。input/view 包含相机、原版 16 区块前景的 17 份深度和图集坐标。改变种子或视点还需单独准备相应的原版前景、相机覆盖范围和深度。直接调用入口时可加 `--dump-columns` 保存诊断数据。

result.json 中的 seed_to_serialized_near_s 从准备坐标计至写完近段分页，包含运行时 Metal 编译和 CPU 归档，不含编译宿主程序、准备静态资源、原版参考生成或后续远段。simplified_tree_attempts 是走简化树形路径的尝试数。当前仍有树形、结构、流体、光照、地下材料和地表规则未完全还原。生成成功不代表通过验收，需与固定顺序独立生成的原版图在同一帧比较中心和 4×4 子像素采样的 RGBA8 与 D32，且检查整帧多出的遮挡。

### 将世界生成范围和绘制距离分开

在同一生成范围内，`--radius-blocks` 只选择水平圆盘可能触及的区块。相机到区块中心的距离不超过半径加半个区块对角线时纳入整块，原版前景仍按实际区块归属排除。所有距离共享相同的生成边界、装饰次序和光照邻域。两次独立运行都从种子开始。改变最大生成范围或换相机时需重新验收，三圈邻域没有覆盖任意长的跨区装饰依赖链。

```sh
bash generate.sh /tmp/near-512 --radius-blocks 512
bash generate.sh /tmp/near-512-full --radius-blocks 512 --unfiltered
```

独立包使用与原版参考一致的 camera-core.txt。直接调用 run_region.py 时可用 `--world-radius-blocks` 代替 `--camera-chunks`，由相机矩阵和世界高度范围在水平面求新的区块集合。视口可用 `--viewport WIDTH HEIGHT` 指定，须与原版深度、矩阵和相机一致。新生成域仍受单个区域缓冲和主机内存限制，不支持密集分配半径 200 万格的所有列。

### 按采样覆盖裁剪

先按原版模型、相邻方块和区段可见性确定候选。`--sample-bounds` 为每个相位保存独立的反向深度下界。只有采样锥在同一个射线参数处严格落在 4×4 列共有的不透明体积内部时，才可利用该体积遮挡。平局和数值不确定时保留候选。这里依赖产生遮挡的那批实心几何，删去其中一部分或改变镜头都需要重新计算。

区块内一个单位立方体的最大投影直径由投影导数界估计。该值仅决定筛选粒度。较大的实心面保留原有区段分组，以保护纹理导数。对亚像素尺度的面，用硬件报告的光栅网格与浮点误差扩大投影区间。背面剔除须证明两个三角形的有向面积在误差范围内保持背向。小面按两个三角形的边函数分别排除所有可能的采样。在这个保守范围内，再按更小的网格试算一次。如果较小范围没有命中，则加入待核对集合。该网格只用于选择候选。

深度或边框判定提出的候选面另存为 12 字节的模型索引记录。列号和高度的剩余位存放 17 位采样掩码。GPU 按批次复原原始坐标并给每个相位单独生成索引。只有已证明在覆盖范围之外的相位可以跳过，其余用 OpenGL 独立核对。测试使用本次的 17 层深度界、反向深度 GEQUAL，关闭深度写入与纹理丢弃，背面剔除和最终绘制一致。只要有片元通过，先恢复设备报告的光栅精度，用同一次生成的列重试。再次失败时关闭投影裁剪并重新输出。区段筛选、绕序与边函数的解析判定不属于这次硬件查询。

result.json 中的 coverage.proposed、removed、restored 只统计上述独立查询的面数、删除数和是否回退。`--unfiltered` 关闭投影筛选，保留原有模型与相邻面规则。`unhandled_vegetation_features` 列出三维群系与邻区第 9 步装饰表中未分派的条目。某项存在不意味着它出现在画面中。原版一致性需要独立同半径读回。

### 追踪有序生成的依赖

缩短绘制半径时，从绘制区块加上天空光和模型的读取邻域出发，按装饰写入顺序倒序检查生成范围内的区块。只要某个写入者的作用范围与当前需要的区块相交，就将它可能读取的邻域也加入待求集合。这样，跨越任意多个相邻写入者的影响可以沿原来的顺序传回来。最后补足矿脉起点、高度探测、群系混合的读取范围。向前生成时仍保持原装饰顺序。条件是单个写入者的所有读写均在自身和八邻区内。扩展结构或新增装饰时需要按其真实访问范围更新此条件。没有把新视距当成世界边界。

result.json 的 world_chunks、solved_chunks、draw_chunks 分别给出约定世界中的区块数、实际求解的区块数和允许绘制的区块数。以下命令在独立包中分别生成两次，逐区块比较所有重叠面的原始字节，检查空区块和绘制归属。不同的生成范围在未比对前不能互相替代。

```sh
bash generate.sh /tmp/short-view --radius-blocks 512
bash generate.sh /tmp/long-view --radius-blocks 1536
python3 mac/seed_proxy/metal/near/compare_region.py /tmp/short-view /tmp/long-view
```

重叠几何相同只证明两次运行内部一致。最终验收还要通过同机位同帧的独立原版绘制对照。已有配对读回时运行 `python3 mac/projected_faces.py certify /path/to/raw/canonical`，任何一个采样的颜色或深度不相等都会返回失败。生成包不含原版参考存档、模型页或测试客户端。
