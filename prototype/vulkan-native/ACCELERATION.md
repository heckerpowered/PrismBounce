# Optional Vulkan acceleration backends

By default PrismBounce requests CLAS, PTLAS, SER, and a width-8 workgroup swizzle. Requests are not promises: the startup log prints requested and effective modes. Launch overrides:

- `-Dprism.rt.clustered=true`: cluster-built BLAS, with stable triangle ID remapping across clusters.
- `-Dprism.rt.partitioned=true`: partitioned TLAS; compatible with normal KHR BLAS and with cluster-built BLAS.
- `-Dprism.rt.dispatch=ser`: RayGen shader execution reordering on plain KHR BLAS/TLAS only.

The device must advertise the respective extension, feature and logical-device function pointers. Unavailable CLAS/PTLAS requests are reported and the available choices remain active. SER requested alongside either active alternate AS, with a software backend, or without the required device/dispatch limits is reported as falling back to compute. When at least one alternate acceleration structure is active, Compute takes priority over SER. Compatible hardware Compute uses the selected workgroup swizzle, including CLAS/PTLAS. If neither alternate is admitted, standard KHR can use SER when supported. SER and the software path do not use the compute workgroup mapping. Force all four off with `-Dprism.rt.clustered=false -Dprism.rt.partitioned=false -Dprism.rt.dispatch=compute -Dprism.swizzle.width=0`. No automatic performance preference is implied.

These modes build the captured native scene only. See [native transport](TRANSPORT.md) for optional SHaRC, OMM and compacted BLAS. The older benchmark camera motion and dirty-edit replays are separate. Window resizing recreates the primary shader pipeline and image/descriptor set without rebuilding the static acceleration structure. RayGen checks both device axes and invocation count on each recreation; a resize beyond hardware limits falls back to compute.

`test/RayGenShaderTest.java` compiles the software, standard KHR, CLAS (also used for CLAS+PTLAS), and SER shaders using the same shaderc specialization as production. It verifies the real SER SPIR-V opcode, combination policy, shader table alignment and resize-dispatch limit handling. Run after compiling with the named 26.3 fixture and the matching LWJGL version.

Async RR remains off by default. To opt in, also explicitly request standard KHR Compute (disable CLAS, PTLAS, and SER using the launch switches above); otherwise async RR reports why it remains synchronous. CLAS+PTLAS Compute remains eligible. This preserves the validated admission boundary rather than silently changing requested acceleration modes.
