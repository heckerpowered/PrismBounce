vec3 fromSrgb(vec3 color) {
    color = max(color, vec3(0.0));
    return mix(color / 12.92, pow((color + 0.055) / 1.055, vec3(2.4)),
               greaterThan(color, vec3(0.04045)));
}

vec3 toSrgb(vec3 color) {
    color = max(color, vec3(0.0));
    return mix(color * 12.92, 1.055 * pow(color, vec3(1.0 / 2.4)) - 0.055,
               greaterThan(color, vec3(0.0031308)));
}

vec2 octSign(vec2 value) {
    return mix(vec2(-1.0), vec2(1.0), greaterThanEqual(value, vec2(0.0)));
}

vec2 encodeNormal(vec3 normal) {
    normal /= dot(abs(normal), vec3(1.0));
    return normal.z >= 0.0 ? normal.xy : (1.0 - abs(normal.yx)) * octSign(normal.xy);
}

vec3 decodeNormal(vec2 encoded) {
    vec3 normal = vec3(encoded, 1.0 - abs(encoded.x) - abs(encoded.y));
    if (normal.z < 0.0) {
        normal.xy = (1.0 - abs(normal.yx)) * octSign(normal.xy);
    }
    return normalize(normal);
}
