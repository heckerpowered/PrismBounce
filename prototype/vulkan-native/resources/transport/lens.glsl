vec3 cameraDirection(ivec2 pixel,vec2 sampleOffset){
    vec2 uv=2.*(vec2(pixel)+sampleOffset)/vec2(imageSize(outputImage))-1.;
    return normalize(camera.forwardAspect.xyz+camera.eyeFov.w*
        (uv.x*camera.forwardAspect.w*camera.right.xyz+uv.y*camera.up.xyz));
}
vec2 apertureOffset(vec2 lens){
    float radius=uintBitsToFloat(material[transportTable()+6u]);
    float phi=twoPi*lens.x;
    return radius*sqrt(lens.y)*vec2(cos(phi),sin(phi));
}
float focusDistance(){
    return uintBitsToFloat(material[transportTable()+7u]);
}
void lensSegment(ivec2 pixel,vec2 film,vec2 lens,out vec3 origin,out vec3 direction){
    vec2 aperture=apertureOffset(lens);
    vec3 offset=aperture.x*camera.right.xyz+aperture.y*camera.up.xyz;
    vec3 central=cameraDirection(pixel,film);
    vec3 target=central*(focusDistance()/max(.0001,dot(central,camera.forwardAspect.xyz)));
    origin=camera.eyeFov.xyz+offset;
    direction=normalize(target-offset);
}
CameraRay lensRay(ivec2 pixel,vec2 film,vec2 lens){
    vec3 origin,direction;
    lensSegment(pixel,film,lens,origin,direction);
    return cameraSegment(pixel,origin,direction);
}
