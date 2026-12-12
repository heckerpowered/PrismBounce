void main() {
    uint index = gl_GlobalInvocationID.x +
        gl_GlobalInvocationID.y * gl_NumWorkGroups.x * gl_WorkGroupSize.x;
    if (index >= sharcCache.capacity) return;
    SharcResolveEntry(index, prismSharcParameters(),
        SharcResolveParameters(camera.prevEyeFov.xyz, 8u, 1u, 24u, camera.seed));
}
