package prism.primary;

/** Connected components of the scattering faces in a static PBM1 mesh.
 * A shared edge must match at both ends, irrespective of vertex order or UV
 * seams. Coincident corners alone do not couple neighboring objects. */
final class SubsurfaceGroups {
    private final int[] scene;
    private final int triangles;
    private final int[] parent;

    private SubsurfaceGroups(int[] scene) {
        this.scene = scene;
        triangles = 6 + 10*scene[3];
        parent = new int[scene[4]];
    }

    static int append(TransportTables table, int[] scene, boolean[] scattering) {
        return new SubsurfaceGroups(scene).index(table, scattering);
    }

    private int index(TransportTables table, boolean[] scattering) {
        int count = 0;
        for (int i = 0; i < parent.length; i++) {
            if (scattering[scene[triangles+16*i+15]]) {
                parent[i] = -1;
                count++;
            }
        }
        if (count == 0) return 0;
        // Use references into PBM1 for the edge keys. Three edges per face,
        // with load factor bounded by 3/4 even on a completely open mesh.
        int capacity = Math.multiplyExact(2, Integer.highestOneBit(Math.multiplyExact(count, 4)-1));
        int[] edges = new int[capacity];
        for (int i = 0; i < parent.length; i++) {
            if (!scattering[scene[triangles+16*i+15]]) continue;
            for (int k = 0; k < 3; k++) addEdge(edges, i, k);
        }
        int base = table.reserve(parent.length);
        for (int i = 0; i < parent.length; i++) {
            if (scattering[scene[triangles+16*i+15]]) table.put(base+i, root(i)+1);
        }
        return base;
    }

    private int coordinate(int address) {
        int bits = scene[address];
        return bits == Integer.MIN_VALUE ? 0 : bits; // -0 and +0 denote the same vertex.
    }

    private boolean sameVertex(int a, int b) {
        return coordinate(a) == coordinate(b) && coordinate(a+1) == coordinate(b+1)
            && coordinate(a+2) == coordinate(b+2);
    }

    private int vertexHash(int address) {
        int key = coordinate(address) ^ Integer.rotateLeft(coordinate(address+1), 11)
            ^ Integer.rotateLeft(coordinate(address+2), 22);
        key = (key ^ (key >>> 16)) * 0x7feb352d;
        return key ^ (key >>> 15);
    }

    private void addEdge(int[] edges, int triangle, int k) {
        int at = triangles + 16*triangle, material = scene[at+15];
        int a = at + 3*k, b = at + 3*((k+1)%3);
        if (sameVertex(a,b)) return;
        int key = (vertexHash(a) + vertexHash(b) + material) * 0x846ca68b;
        int mask = edges.length-1;
        int slot = (key ^ (key >>> 16)) & mask;
        while (edges[slot] != 0) {
            int saved = edges[slot]-1, other = saved/3;
            int first = triangles + 16*other;
            if (scene[first+15] == material) {
                int c = first + 3*(saved%3), d = first + 3*((saved+1)%3);
                if ((sameVertex(a,c) && sameVertex(b,d)) || (sameVertex(a,d) && sameVertex(b,c))) {
                    join(triangle,other);
                    return;
                }
            }
            slot = (slot+1) & mask;
        }
        edges[slot] = 3*triangle + k + 1;
    }

    // Roots store the negative size of their component.
    private int root(int i) {
        int r = i;
        while (parent[r] >= 0) r = parent[r];
        while (i != r) {
            int next = parent[i];
            parent[i] = r;
            i = next;
        }
        return r;
    }

    private void join(int a, int b) {
        int x = root(a), y = root(b);
        if (x == y) return;
        if (parent[x] > parent[y]) {
            int swap = x;
            x = y;
            y = swap;
        }
        parent[x] += parent[y];
        parent[y] = x;
    }
}
