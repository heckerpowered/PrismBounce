# 固定机位全范围远景测试

本文记录全程使用极坐标地表的早期基线。当前的种子生成、固定视角对照和压缩测量见 [采样验证](SAMPLED-VIEW.md)。

原版 16 区块边缘至水平半径 2,000,000 格。深度输入为同一台 Mac 上仅含原版近景的 17 个全帧 D32 平面。测试程序仅接受已锁定的 960 × 540 投影、默认 Overworld 路由和相机，几何表示为带图集纹理的极坐标地表。当前近中景会出现明显的颜色与深度差异。

原版边界来自稳定的 16 区块视距下 ChunkTrackingView 判定和实际已加载的区块。采样方位包含边界的拐角，各方向从实际边界向外生成到 512 格，之后进入对数间隔的距离带。每个距离带按完整画面和已有深度求最低可见高度，再由种子构造需要的密度、含水层、地表和群系。光栅化使用中心与 16 个子像素偏移，保留至少命中一次的三角形，将本带的深度用于后续距离带。整个过程的初始场景中只有原版 16 区块。

在 Apple Silicon Mac 上使用本模块的 build_mac.sh 编译。按下列命令运行，native 目录提供 native-camera.json、vanilla-footprint.txt 和按 OpenGL 原始行序保存的 native-opaque.f32、native-s0-opaque.f32 至 native-s15-opaque.f32。

```sh
python3 full_view_inputs.py native atlas.json view
metal/cold-metal metal/generated view metal 123456789 terrain.pbc
python3 full_view_archive.py terrain.pbc terrain.pxm resource-header.bin
```

PBC 保存新生成的各段顶点，以及区段原点、首顶点和顶点数。seed_to_drawable_s 从种子分派前的工作缓冲分配开始，到最终 OpenGL 绘制缓冲上传完成为止。测试包中的 Minecraft 计时另含现场采集原版深度、进程启动、归档桥接、客户端加载和上传。resource-header.bin 只包含原版资源配置指纹，供 Minecraft 回放阶段验证。
