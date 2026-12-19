# PrismBounce Windows hardware QA handoff

## Start here

The baseline is `codex/unified-path-tracing` at delivery commit `a298d3e7ef01cb6377a8a7086f01c06565cc4800`.
The Windows runs used an RTX 5080, NVIDIA driver 621.40, Minecraft 26.3, Fabric, and Java 25.
Use an isolated test instance and a copy of the save. Leave the player's regular instance and original save untouched.

**Handoff snapshot, 2026-12-12 at 22:54 Beijing time.** The diagnostic Windows instance (PID `41928`) was still running and the window was responding again. At that point, another cold start was unnecessary. Check the existing FastCompile instance before proceeding and avoid launching a second instance concurrently.

`fast.stdout.log` reported the following for the estate scene.

- PBR matching returned `matched=610 materials=610 fallback=0`.
- Light tree pipeline creation took `0.3 ms`.
- Main `prism-primary.comp` pipeline creation took `432284.0 ms` (7 minutes 12 seconds).
- A subsequent log entry confirmed `backend=hardware dispatch=Compute`.

The driver eventually returned from compilation and the hardware pipeline was created. No screenshot or image quality check was available. Wavefront, SER, Combined mode, and playability remained unverified.

## Prepared files

All folders below are relative to `%USERPROFILE%\Documents\Codex\2026-12-01\n-b\work` on Windows.

| Folder | Argument file | Configuration and evidence |
| --- | --- | --- |
| `qa-prism-unified-a298d3e-windows` | `java.args` | Original delivery JAR with Wavefront + Combined, SER requested, and no new PBR library. `combined-ser.stdout.log` recorded world entry, 2,383 BLAS, 2,531,676 triangles, 540 wavefront rows, 518,400 slots, and the GPU light tree. The thread stack showed compilation of the general wavefront pipeline. The run stopped for the switch to PBR before SER use or frame output could be confirmed. |
| `qa-prism-unified-a298d3e-pbr-26.3` | `java.args` / `pbr-smoke.args` | Both include the new PBR loader. The first uses Unified + Combined + Compute. The second is a control with independent sampling and SSS disabled. See `pbr-unified.stdout.log` and `pbr-smoke2.stdout.log` respectively, plus the corresponding stderr logs. Both runs matched 610/610 materials and stopped during driver compilation of the main shader. |
| `qa-prism-unified-a298d3e-pbr-fastcompile` | `fast.args` | **Start here.** Same PBR data, scene, camera, and 960×540 resolution. Uses Unified + Independent + Compute, SSS off, and standard KHR acceleration structures. The diagnostic build only adds a request to disable optional pipeline optimizations and timing for each pipeline. See `fast.stdout.log` and `fast.stderr.log`. Use this build for diagnostics only. |

### Runtime and scene

- The root contains `mc263-runtime` (dependencies, Fabric client, and assets) and `jdk25-portable-ab-ef791671\jdk-25.0.5.1+2\bin\java.exe`. Use the argument file in each instance to preserve the verified classpath. This local offline QA launch requires no player account.
- All three instances use the same static estate capture and starting camera. Each has `scene\scene.properties`, `geometry.pbm`, `materials.mtl`, `emission.pbe`, optics and traversal data, and its own `saves\Prism26Lab`, `natives`, and `options.txt`. The capture excludes live world updates.
- In the two PBR instances, `scene\materials.pbr.zip` is an unchanged copy of the vanilla 26.3 library. The Mac repository has the original at `build/PrismBounce-PBR-26.3.zip` (3,962 materials and 11,886 maps) and the catalog at `build/PrismBounce-PBR-26.3.tsv`. See [PBR.md](../native-section/PBR.md) for the format. The original `build/PrismBounce-a298d3e-standalone.jar` lacks the loaders and cannot use the ZIP on its own.
- The PBR QA JAR starts from the delivery JAR, replaces `TransportTables`, adds `PbrMaterials`, and updates the matching `prism-primary.comp`, `transport/`, and `sharc/` shader resources. FastCompile also changes compute pipeline creation flags and logging in `PrimaryCompute` while keeping the same PBR library. The material archive changed without repacking `emission.pbe`, so these runs provide no evidence that sampling used the new emission masks.

### SHA-256 checksums

Use `Get-FileHash -Algorithm SHA256` on Windows to check these files.

| File | SHA-256 |
| --- | --- |
| `PrismBounce-a298d3e-standalone.jar` | `b4c7f81569fa5f323a0d534c40ff289934a22bb0f22e913e3d0e881f5876f3d4` |
| `PrismBounce-a298d3e-PBR-QA.jar` | `21d40de689a624a79f564bbd1891d6c2f0198907a26dc7d3e2ddf0276b4e5905` |
| `PrismBounce-PBR-QA-FastCompile.jar` | `7a117b1ef02f5244ea084d874f4332f1b5ae0ee56dc4b0b8df2de8d190ddb901` |
| `materials.pbr.zip` (originally `PrismBounce-PBR-26.3.zip`) | `40b86b8f9afd21f17a9e1161e485fa548fd0d8fe259f412af3ebdcb7bf1d933c` |

## Resume or rerun on Windows

Inspect the current processes and logs first without changing anything. If the instance is running, leave `session.lock` in place and do not launch it again. The PID above belongs to the handoff snapshot. Identify the current instance by its command line, JDK, and logs.

```powershell
$root = Join-Path $env:USERPROFILE 'Documents\Codex\2026-12-01\n-b\work'
$qa = Join-Path $root 'qa-prism-unified-a298d3e-pbr-fastcompile'
$jdk = Join-Path $root 'jdk25-portable-ab-ef791671\jdk-25.0.5.1+2\bin'
Get-CimInstance Win32_Process -Filter "Name='java.exe' OR Name='javaw.exe'" |
    Where-Object CommandLine -Match '@fast\.args|@pbr-smoke\.args'
Get-Content -LiteralPath (Join-Path $qa 'fast.stdout.log') -Tail 30
```

Rerun only after confirming that neither this instance nor another instance using the same save copy is running. Reuse this copy for a single check. For side-by-side comparisons, duplicate the instance into a new directory and update every instance path in the argument file, including `--gameDir`, `prism.native.scene`, and the natives path. Keep just one native renderer JAR in `mods`. Preserve the existing logs.

```powershell
Push-Location -LiteralPath $qa
try {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    & (Join-Path $jdk 'java.exe') '@fast.args' `
        1> "rerun-$stamp.stdout.log" 2> "rerun-$stamp.stderr.log"
    "Java exit: $LASTEXITCODE"
} finally {
    Pop-Location
}
```

Once the first image appears, confirm the camera position, hardware output, and image quality. The standard F2 key can trigger a separate VCM pipeline, so an F2 capture alone cannot verify real-time rendering. For a real-time comparison, run separately with `-Dprism.f2Vcm=false`.
The standalone build lacks DLSS RR, frame generation, and bloom. Use it for diagnostics and keep its output separate from final RR captures. `PRISM_PBR matched` confirms only material binding. You still need evidence of frame output.

If the bottleneck is **submission or GPU memory** after compilation, try `-Dprism.waveMiB=8` in a separate Wavefront + Combined instance at the same output resolution.
The log should report fewer `PRISM_WAVEFRONT rows`. At 960 pixels wide with 116 bytes of state per slot, expect 64 rows per batch for this scene.
The engine processes strips of one camera view internally. Full-frame history and other buffers remain allocated, so memory pressure may persist.
GPU frame output with this batching scheme remains unverified. Batching still requires `vkCreateComputePipelines`.

## Release blocker — cold startup

Record the time at each milestone, from world entry through acceleration structure readiness, the return of each Vulkan pipeline creation call, the first frame, and the point when the player can interact.

If the window remains unresponsive, use `jcmd <verified-QA-PID> Thread.print` from the same local JDK to distinguish a stall in `vkCreateComputePipelines` from a submission or fence wait.
Keep single-core compile time separate from GPU frame time. An earlier standalone configuration accumulated 5.00 seconds of CPU time in 5.01 seconds of elapsed time. On 24 logical cores, roughly 4.2% overall utilization is consistent with one busy core.

The proposed next steps are to separate basic native path tracing from the full main shader, begin asynchronous precompilation once the basic path responds to input, and parallelize independent stages.
Persist an application pipeline cache for compatible device, driver, and shader versions. Measure first cold startup, background switching, and warm startup separately. Leave the player's global driver cache intact.

The proposed target is an interactive basic native path tracer within about 10 seconds of a cold start. A 3D raster fallback would not meet that target.
The 7-minute 12-second measurement covers one driver call in a diagnostic build. It establishes neither a speedup from disabling optimization nor a real-time rendering rate.

See [WINDOWS.md](WINDOWS.md) and [TRANSPORT.md](TRANSPORT.md) for general build instructions and settings. This guide omits private save contents, dependency binaries, and driver settings. No changes to the original save are required.
