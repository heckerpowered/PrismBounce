// The 64 horizontal slices are laid out in an 8 by 8 atlas of 80 by 80 tiles.
const ivec3 VOXEL_SIZE = ivec3(80, 64, 80);
uniform vec3 cameraPosition;

vec3 gridCoordinate(vec3 playerPosition) {
    return playerPosition + fract(cameraPosition) + vec3(VOXEL_SIZE / 2);
}

bool insideGrid(ivec3 cell) {
    return all(greaterThanEqual(cell, ivec3(0))) && all(lessThan(cell, VOXEL_SIZE));
}

ivec2 voxelAddress(ivec3 cell) {
    return cell.xz + ivec2(cell.y % 8, cell.y / 8) * VOXEL_SIZE.xz;
}
