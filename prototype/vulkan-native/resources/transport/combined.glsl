vec3 combinedLighting(CameraRay ray, uint stream) {
    PathWeight weight = initialWeight(stream);
    float distanceToSurface = ray.hit ? distance(ray.origin, ray.surface.point) : sceneRayLimit(ray.origin);
    uint fogRng = hash(stream ^ 0xf23006cdu);
#ifdef PRISM_VOLUME
    const bool reuseFog = true;
#else
    const bool reuseFog = false;
#endif
    FogSegment fog = fogBetween(FogViewSegment(ray.origin, ray.direction, distanceToSurface), ray.frontierTau,
                                ray.pixel, reuseFog, fogRng);
    if (!ray.hit)
        return fog.addedRadiance +
               fog.transmittance * escapedLight(weight, ray.origin, ray.direction, 0., true);

    vec3 transmission;
    vec3 atmosphereLight = aerialPerspective(ray.origin, ray.direction, distanceToSurface, transmission);

    Hit hit = ray.surface;
    vec3 rayOrigin = surfaceOrigin(hit);
    RayCone cone = cameraCone();
    advanceCone(cone, distanceToSurface);
    SurfaceBsdf bsdf = surfaceBsdf(hit, ray.direction, cone);

    vec3 emission = vec3(0);
    if (hit.triangle < PRISM_MESH_WORD(2u) && dot(hit.geometricNormal, -ray.direction) > 0.)
        emission = contribution(weight, prismEmittedRadiance(hit.id, hit.uv));

    ivec2 sourceTilePair = sourceTiles(ray);
#ifdef PRISM_SMS
    vec3 surfaceLight = resampleDistantSurface(ray, bsdf, weight, sourceTilePair, stream);
#else
    uint diskRng = hash(stream ^ 0x7732a91u), skyRng = hash(stream ^ 0xb34379u);
    vec3 direction = sampleCelestialDisk(diskRng), incidentDirection;
    vec3 diskLight = distantLight(rayOrigin, direction, true, diskRng, incidentDirection);
    vec3 surfaceLight = illuminate(weight, bsdf, incidentDirection, diskLight);
    surfaceLight += skyEstimate(weight, rayOrigin, bsdf, true, skyRng);
#endif
    surfaceLight += resampledLighting(ray, bsdf, sourceTilePair, stream);
#ifdef PRISM_SSS
    float radius = scatterRadius(hit.id);
    if (radius > 0.) {
        float amount = scatterFraction(hit.id);
        vec3 diffuse = resampleSubsurface(ray, sourceTilePair, hash(stream ^ 0xb5d80d45u), radius);
        surfaceLight = mix(surfaceLight, diffuse, amount);
    }
#endif
    return fog.addedRadiance +
           fog.transmittance * (atmosphereLight + transmission * (emission + surfaceLight));
}

vec3 renderCombined(CameraRay pinhole, uint pixelSeed, uint samples) {
#ifdef PRISM_NEE_AT
    recordLight(pinhole.pixel, 0u, 0.);
#endif
#ifdef PRISM_WAVE
    Budget budget = waveBudget(pinhole);
#else
    Budget budget = pixelBudget(pinhole);
#endif

    // A skipped pixel keeps its reprojected value but still advances history below.
    vec3 radiance = budget.previous;
    if (budget.shade) {
        uint firstSampleIndex = (camera.seed - 1u) * samples;
        uint primaryStreamSeed = hash(pixelSeed ^ hash(firstSampleIndex));
        float cameraWeight;
#ifdef PRISM_WAVE
        CameraRay selected = waveCamera(pinhole, cameraWeight);
#else
        uvec2 coordinates;
        CameraRay selected =
            resampleCamera(pinhole, hash(primaryStreamSeed ^ 0x6f323b4u), cameraWeight, coordinates);
#endif
        radiance = combinedLighting(selected, primaryStreamSeed) * cameraWeight;

        // Only the first sample uses the selected camera path and its reuse weight.
        for (uint i = 1u; i < samples; i++) {
            uint stream = hash(pixelSeed ^ hash(firstSampleIndex + i));
            vec2 film = sobol(firstSampleIndex + i, pixelSeed ^ 0x31bc729du).xy;
#ifdef PRISM_AREA
            CameraRay extra =
                lensRay(pinhole.pixel, film, sobol(firstSampleIndex + i, pixelSeed ^ 0xd34579aau).xy);
#else
            CameraRay extra = cameraSegment(pinhole.pixel, cameraDirection(pinhole.pixel, film));
#endif
            radiance += independentCameraSample(extra, stream, firstSampleIndex + i, pixelSeed);
        }
        radiance /= float(samples);
    }

    storeColor(pinhole, budget, radiance);
    return radiance;
}
