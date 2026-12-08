#version 430
// This pass separates shadow vertex image writes from the readers in deferred.
layout(local_size_x = 1) in;
const ivec3 workGroups = ivec3(1, 1, 1);
void main() {}
