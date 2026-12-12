vec3 cameraDirection(ivec2 pixel,vec2 sampleOffset){
    vec2 uv=2.*(vec2(pixel)+sampleOffset)/vec2(imageSize(outputImage))-1.;
    return normalize(camera.forwardAspect.xyz+camera.eyeFov.w*
        (uv.x*camera.forwardAspect.w*camera.right.xyz+uv.y*camera.up.xyz));
}
CameraRay lensRay(ivec2 pixel,vec2 film,vec2 lens){
    vec3 direction=cameraDirection(pixel,film);
    float radius=uintBitsToFloat(material[transportTable()+6u]);
    float focus=uintBitsToFloat(material[transportTable()+7u]);
    float phi=twoPi*lens.x;
    vec3 offset=radius*sqrt(lens.y)*(cos(phi)*camera.right.xyz+sin(phi)*camera.up.xyz);
    vec3 target=direction*(focus/max(.0001,dot(direction,camera.forwardAspect.xyz)));
    return cameraSegment(pixel,camera.eyeFov.xyz+offset,normalize(target-offset));
}
