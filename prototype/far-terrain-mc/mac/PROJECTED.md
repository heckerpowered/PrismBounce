# 固定机位的中远景代理

输入是 Minecraft Java 26.3 编译好的区段档案 PXM1，包括方块模型、树冠、贴图、顶点光照与水面。生成器按屏幕采样覆盖选择实际三角形。区段中心到相机的水平距离只决定从哪里允许优化。近处保留原几何，默认保留半透明层的完整原面与排序索引。

## 生成自己的机位

需要 Python 3.11+、NumPy、单人世界和 Minecraft 26.3 的 OpenGL 客户端。使用与档案匹配的种子和资源。可以用模组的 `prism.far.exportExact` 导出静止机位已编译的区段。导出范围由采集时可用的几何决定。

1. 为每个原版面分配编号，生成只用于采集的档案和材质包。模组核对着色器和档案指纹。
2. 加载编号档案，启用采集材质包，并在 JVM 参数设置反馈文件前缀。冻结世界，固定机位、实际帧缓冲分辨率与 FOV，等待区块稳定。在前缀所在目录创建对应的空 `.start` 文件。每次采集使用新的前缀。
3. 等日志出现 `PRISM_FEEDBACK captured all 17 phases`。中心采样和 4×4 个偏移分别记录最前方不透明或镂空三角形。烘焙程序核对快照 SHA-256 与全部机位参数。仅一半可见的方块面保存三个原顶点和原绕序。采集结束后，切回正常材质并加载输出代理。

```powershell
py -3 projected_faces.py tag native.pxm minecraft-client.jar tagged.pxi feedback.zip
# 在第一次启动的 JVM 参数中指定以下两项，feedback.zip 放在 resourcepacks 并启用
# -Dprism.far.exactScene=D:\PrismFar\tagged.pxi -Dprism.far.feedback=D:\PrismFar\captures\snow
New-Item -ItemType File D:\PrismFar\captures\snow.start
py -3 projected_faces.py bake native.pxm captures/snow proxy.pxv --minimum 640
# 从第二次启动的 JVM 参数加载 -Dprism.far.exactScene=D:\PrismFar\proxy.pxv
```

PXV1 的视图记录包含眼睛位置、朝向、投影、旋转矩阵和帧缓冲尺寸。镜头离开记录视图时，客户端把绘制交还原版。返回同一机位可以再次使用代理。存档编辑、叶片状态、光照、动画、图形后端和采样方式都可能改变结果。移动相机、阴影和反弹射线需要各自的可见性数据。

## 误差反馈

对同一帧的不透明层和透明合成结果分别读取 RGBA8 与 D32。远景隔离测试给两条路径同一份近景颜色与深度，然后分别绘制待对比的远景。验收程序需要原版和优化两套实际读回，逐位比较全部 17 个采样位置。任何一项有差异会返回非零退出码。范围是已经采样的视图。

```powershell
py -3 projected_faces.py certify captures/comparison
py -3 projected_faces.py preserve native.pxm captures/snow captures/comparison keep-sections.json
py -3 projected_faces.py bake native.pxm captures/snow refined.pxv --minimum 640 --preserve keep-sections.json
```

`preserve` 用发生差异的参考样本找到需要恢复的原版区段。用新档案重画并再次验收。若误差仍落在已恢复的区段，可用第二轮对照调用 `--previous keep-sections.json --neighbors 2` 恢复其相邻区段。未命中档案三角形的差异会列入 `unassigned_samples`，需要检查近景或透明层。单个编号缓冲最多可标识 16,777,215 个面。

对比读回文件的命名为 `<prefix>[-s0…-s15]-<OPAQUE|TRANSLUCENT>-<original|proxy>.<rgba|f32>`，其中偏移后缀使用 ASCII 连字符，中心采样没有后缀。每个采样还有同前缀的 `-camera.json`。RGBA 与深度均为逐行自底向上的四字节原始数据。生成编号及烘焙代理可直接使用上述客户端。采集同帧分层 A/B 帧缓冲需要相应的测试渲染入口。

## 超过一个顶点缓冲区的参考地形

每页是同一世界配置、采集顺序和投影距离下的 PXM1。每个区段的每种绘制层只出现一次。可将主输入传给 `prism.far.exactScene`，其余页按顺序传给 JVM 参数 `prism.far.exactScenePages`。Windows 用分号分隔路径，macOS 用冒号。客户端将各页的绘制按原来的区段距离排序；每页单独拥有顶点和索引缓冲。

`tag`、`bake` 和 `preserve` 接受重复的 `--additional-page`。编号贯穿所有页，整个视图的编号总数仍受 RGB24 限制。第一份标记档用指定的输出名，其余页依次加 `-1`、`-2` 后缀。读取标记档时将这些文件按相同顺序传入额外页参数。烘焙产物为单个固定机位 PXV1，显示时仅需该档案。

要筛选远处的透明面，采集时再启用 `-Dprism.far.feedbackDepth=true`，保留全部 17 组 `-opaque.f32`。下面示例在 256 格开始筛选不透明三角形，在 1536 格开始用原版不透明深度筛选透明面。安装 Numba 可加速离线投影；NumPy 路径也可用。保留名单涵盖需要回退的原版区段，替换为当前机位复测得到的文件。

```powershell
py -3 projected_faces.py bake anchor.pxm captures/snow output.pxv --additional-page outer-0.pxm --additional-page outer-1.pxm --minimum 256 --transparent-minimum 1536 --preserve preserved-sections.json
```

透明面筛选同时考虑几何投影范围和遮挡深度。候选筛选后仍要实际绘制透明层，核对颜色和 D32，再恢复超差位置及邻区的原始绘制。渲染目标、雾、透明排序及采样位置都属于这次验收条件。


## 按 GPU 采样命中筛选半透明面

`translucent_peel.py` 读取固定机位的 PXV1。输入须先用原版材质和统一前景通过 A/B。用这一步处理的距离带应包含全部待筛选的原始透明面。区段中心的水平距离决定筛选范围。固体及镂空层沿用输入几何。

使用远景 A/B 测试客户端的经典透明通道。每个源透明四边形获得一个编号，诊断材质在命中时以全不透明的编号色覆盖目标。其他地形继续参与深度测试。汇总中心和 4×4 偏移的结果，下一轮从诊断网格中移除已经观察到的面。这样同一采样后面的水层也有机会写出自己的编号。遇到一整轮没有新编号才结束。成品从源档案复制命中面的四个原顶点、贴图坐标、颜色、光照和排序索引。

1. 用 `translucent_peel.py pack feedback.zip peel-pack.zip` 从同版本的不透明三角形反馈材质包生成诊断材质包。
2. 运行 `translucent_peel.py tag base.pxv round0.pxm --minimum 256`。程序输出探针 SHA-256。每轮使用新的输出文件和采集前缀。
3. 在 A/B 测试实例中启用诊断材质包。设置 `prism.far.exactScene` 为本轮探针，`test.other` 可使用同一个探针。启用 `test.faceIds=true`、`test.band=true`、`test.bandBlocks=256`、`test.opaque=true`、`test.jitter=true`，将 `test.label` 设为本轮前缀，`test.source` 填写本轮探针 SHA-256。视图及图形设置与基础档案保持一致。
4. 运行 `translucent_peel.py collect base.pxv round0.npz --minimum 256 --capture captures/round0`。若 `complete` 为 false，下一轮的 `tag` 和 `collect` 都加上 `--previous round0.npz`，以后依次使用上一轮状态。每轮均核对探针摘要、视图及全部 17 次读回。
5. 使用最终状态运行 `translucent_peel.py bake base.pxv result.pxv --minimum 256 --previous final.npz --bench-output result.pxm`。关闭诊断材质包，对参考档和成品做原材质 A/B，再用 `projected_faces.py certify` 验收两层颜色和深度。

编号容量为每个距离带最多 8,388,607 个透明四边形。此流程测量指定视图的主光线采样。水面动画、资源、相机、分辨率或渲染后端变化后需要重新评估。生成所用的区段仍由原版编译器提供。
