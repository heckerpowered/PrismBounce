PrismBounce 0.2 · Minecraft Java 26.3 世界空间体素光影

安装
1. 给 Minecraft Java 26.3 安装 Fabric Loader、适配 26.3 的 Fabric API 和 Sodium。
2. 选择加载器。Vulkan 用 Vitrail 0.13.0-beta+mc26.3，参考搭配是 Sodium 0.9.2。
   OpenGL 用 Iris 1.11.7+26.3，参考搭配是 Sodium 0.9.2。
3. 将 PrismBounce-26.3.zip 原样放进当前实例的 shaderpacks 目录。
4. 在视频设置中把图形 API 设为和加载器匹配的 Vulkan 或 OpenGL，重启游戏。
   用 Vitrail 时按 I 打开光影选择界面。用 Iris 时从视频设置进入光影包菜单。

光路
以光栅化得到的可见地形表面为起点，在摄像机周围 80×64×80 格内沿世界坐标
逐格寻找交点。每条路径最多 1、2 或 3 段漫反射射线，均衡档使用 2 段。
它能从镜头外的不透明方块得到反射，并用体素遮挡检测阻断可见性。
参考 ReSTIR GI 进行时空储层复用，再做历史累积及按深度、法线加权的升采样。
“仅显示间接光”用于查看追踪部分，常规画面还叠加了 Minecraft 的基础光照贴图。

覆盖范围
体素来自加载器提交到阴影阶段的方块网格，靠近体积边缘时追踪光照会淡出。
每个占据的体素近似为一个方块，材质颜色来自方块贴图的代表性采样。
当前追踪通道覆盖实体方块和 block.properties 列出的整格发光方块。
水、玻璃和实体沿用基础渲染。细小、透明或复杂方块的精确交点超出这版的模型。
两种图形 API 都由着色器执行逐格求交。Vulkan 运行时使用普通着色器运算。
移动中可能看到噪点、短暂拖影或边缘变化。开启高档会增加着色成本。

加载器和算法
https://modrinth.com/project/oSIKhgz3/version/Q3nKuPKJ
https://modrinth.com/mod/iris/version/1.11.7%2B26.3-fabric
https://research.nvidia.com/publication/2021-06_restir-gi-path-resampling-real-time-path-tracing
