#version 330 compatibility
uniform sampler2D colortex0;
layout(location = 0) out vec4 finalColor;

void main() {
    finalColor = vec4(texelFetch(colortex0, ivec2(gl_FragCoord.xy), 0).rgb, 1.0);
}
