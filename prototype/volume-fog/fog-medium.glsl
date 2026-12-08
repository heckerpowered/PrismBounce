// Fog density is constant at/below the base and falls exponentially above it.
layout(constant_id=20) const float nearGroundExtinction = .008;
layout(constant_id=21) const float fogScaleHeight = 35.;
layout(constant_id=22) const float fogBelowCloud = 130.;
layout(constant_id=23) const bool fogSceneVisibility = true;
const float fogFar = 1024.;
const float fogSingleScatterAlbedo = .86;

float expIntegralFactor(float x) {
    // (1 - exp(-x)) / x, for x >= 0, without cancellation at small x.
    return x < .01 ? 1. - x*(.5 - x*(1./6. - x/24.)) : (1. - exp(-x))/x;
}
float fogOpticalDepth(vec3 start, vec3 unitRay, float length) {
    if (length <= 0.) return 0.;
    float fogBase = cloudBase() - fogBelowCloud;
    float h0 = start.y - fogBase;
    float h1 = h0 + unitRay.y*length;
    float lo = min(h0,h1), hi = max(h0,h1);
    if (hi <= 0.) return length*nearGroundExtinction;
    float upperLength = lo >= 0. ? length : length*hi/(hi-lo);
    float upperSpan = (hi-max(lo,0.))/fogScaleHeight;
    float upperStartDensity = exp(-max(lo,0.)/fogScaleHeight);
    return nearGroundExtinction*(length-upperLength +
        upperLength*upperStartDensity*expIntegralFactor(upperSpan));
}
float airTransmittance(vec3 start, vec3 unitRay, float length) {
    return exp(-fogOpticalDepth(start,unitRay,length));
}
struct FogSegment { vec3 addedRadiance; float transmittance; };
FogSegment fogBetween(vec3 start, vec3 unitRay, float length) {
    float opticalDepth = fogOpticalDepth(start,unitRay,length);
    if (opticalDepth <= 0.) return FogSegment(vec3(0),1.);
    float transmittance = exp(-opticalDepth);
    // One representative source sample, biased toward the optically nearer portion
    // for thick rays; extinction is exact for the configured vertical profile.
    float probeLength = .5*length/(1.+.5*opticalDepth);
    vec3 probe = start + unitRay*probeLength;
    float sunVisibility = solarT(probe);
    float skyVisibility = 1.;
    if (fogSceneVisibility) {
        Hit blocker;
        if (trace(probe,lightDirection,180.,blocker)) sunVisibility = 0.;
        if (trace(probe,vec3(0,1,0),120.,blocker)) skyVisibility = .20;
    }
    float phase = phaseHG(dot(unitRay,lightDirection),.37);
    vec3 skyScatter = mix(vec3(.045,.055,.075),airSky(vec3(0,.22,0)),skyVisibility);
    vec3 sunScatter = vec3(1.52,1.34,1.08) * sunVisibility * phase *
        airTransmittance(probe,lightDirection,fogFar);
    // Use tau*factor(tau) rather than 1-exp(-tau) to preserve thin near-camera fog.
    float scatterWeight = opticalDepth*expIntegralFactor(opticalDepth);
    return FogSegment(fogSingleScatterAlbedo*scatterWeight*(skyScatter+sunScatter),transmittance);
}
