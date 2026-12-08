# 原生区块网格接入

把游戏内区块编译的 capture.json 转成射线场景，不按方块名字分支。保留出界几何、模型 UV、材质层、贴图 ID、着色色调、方块状态和四边形发光值；不把游戏已经传播的亮度或原版 AO 混进材质。

运行：python3 -B section_mesh.py --output mesh.bin capture.json
验证：python3 -B -m unittest discover -v

PBM1 二进制使用小端：4 字节魔数、三个 uint（节点数、三角形数、材质数）。每个 BVH 节点 40 字节（包围盒的 6 个 float，左右子节点、首个三角形、数量各一个 int），每个三角形 64 字节（9 个位置 float、6 个 UV float、材质索引 uint）。贴图描述在独立 materials JSON。叶节点数量大于 0；分支节点的左右索引互不相同；根是第 0 号节点。

这里只是 CPU 数据桥接和查询结构构建：不包含游戏 capture 工具、贴图上传、GPU BVH 遍历或可运行的完整路径追踪接线。流体没有可还原的面属性时抛错，不用错模型冒充成功。

section_bvh.glsl 提供基于 PBM1 的 GPU BVH 遍历，透明度通过材质回调决定。试编译：glslc shader-compile-fixture.comp -o /tmp/prismbounce-bvh.spv。还没有连到游戏渲染回调实测。

MTL1 使用区块采集中的 SpriteContents 原始 RGBA8 数据和材质描述。首版取首帧，保留逐层透明标志，不把流体或玻璃混成不透明物体。尚未运行游戏里的材质传输。
