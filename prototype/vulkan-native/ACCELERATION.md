# Optional Vulkan acceleration backends

The default remains the normal compute shader and the existing KHR BLAS/TLAS when supported. Optional launch properties:

- `-Dprism.rt.clustered=true`: cluster-built BLAS, with stable triangle ID remapping across clusters.
- `-Dprism.rt.partitioned=true`: partitioned TLAS; compatible with normal KHR BLAS and with cluster-built BLAS.
- `-Dprism.rt.dispatch=ser`: RayGen shader execution reordering on plain KHR BLAS/TLAS only.

The device must advertise the respective extension, feature and logical-device function pointers. Unavailable CLAS/PTLAS requests are reported and the available choices remain active. SER requested alongside either alternate AS, with a software backend, or without the required device/dispatch limits is reported as falling back to compute. The default does not request these extensions. No automatic performance preference is implied.

These modes build the captured native scene only. The older benchmark camera motion, dirty-edit replays, GPU timing witnesses, SHaRC, OMM and async scheduling are not included here. Window resizing recreates the primary shader pipeline and image/descriptor set without rebuilding the static acceleration structure. RayGen checks both device axes and invocation count on each recreation; a resize beyond hardware limits falls back to compute.

`test/RayGenShaderTest.java` compiles the software, standard KHR, CLAS (also used for CLAS+PTLAS), and SER shaders using the same shaderc specialization as production. It verifies the real SER SPIR-V opcode, combination policy, shader table alignment and resize-dispatch limit handling. Run after compiling with the named 26.3 fixture and the matching LWJGL version.

Async RR is independent and defaults off. If explicitly requested together with CLAS, PTLAS, or SER, async RR reports why it remains synchronous. CLAS+PTLAS Compute remains eligible. This preserves the validated admission boundary rather than silently changing requested acceleration modes.
