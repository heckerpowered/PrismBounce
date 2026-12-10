# PrismBounce

Minecraft 路径追踪实验项目。目标是用同一套光传输计算世界、光源和参与介质，只允许二维界面走光栅化。

- `shaderpacks/`：历史 Iris、世界空间与 RR 导引用的 shaderpack 源码，不是严格路径追踪的现用入口。
- `prototype/vulkan/`：Minecraft Java 26.3 Fabric 的隔离验证代码，含体素路径追踪、原版云图散射、DLSS RR 接口和独立 Compute 降噪。运行原型需要 Vulkan 环境、匹配的 Fabric / Minecraft、LWJGL、mc-dlss 与 NVIDIA 运行库。本仓库不包含第三方运行库，也不包含独立 Gradle 工程。
- `prototype/vulkan-native/`：单独构建、显式启用的原生区块网格与纹理面光源渲染器，读取外置场景，不改变体素版默认行为。 支持 [Compute Bloom 三档](prototype/vulkan-native/BLOOM.md)，默认关闭。
- `prototype/late-warp/`：旋转重投影参考和测试，尚未接入游戏送显。
- `prototype/emissive/`：自发光贴图与状态发光数据的 CPU 参考。
- `prototype/native-emission/`：从原生区块网格采样纹理面光源。Vulkan 隔离场景已验证屏外灯笼和遮挡；Vulkan 绑定与路径着色接线见该原型的 `vulkan/`；原有体素测试入口仍未替换。

生产目标：可用时优先 RR，否则走自研降噪；自动回退、实际插帧、完整材质与实时场景尚未验收。实时验收以画面和同帧 GPU 数据为准，不以配置显示为准。

## Windows 超远景实验

[Fabric 客户端测试和 CUDA 生成说明](prototype/far-terrain-mc/README.md)提供 10 万格固定机位、GPU 求交计时和整帧对照，同一份密度代理也可接入原生路径追踪器。

## 快速验证

在对应子目录运行 Python 的 `test_*.py`；可用 `glslc` 编译 `prototype/vulkan/resources/` 下的 `*.comp`。

发光模块的测试需要在 Python 环境安装 Pillow。
