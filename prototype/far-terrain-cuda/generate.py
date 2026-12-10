"""Generate the upstream point-of-use evaluators and a range evaluator for final density."""
import json
from pathlib import Path
import sys


def density_bounds(graph, generator, float_literal):
    # Use the same channel numbering as eval_corners/eval_block in the generated router.
    channels = {node_id: index for index, node_id in enumerate(generator.chans)}
    lines = []
    emitted = {}

    def emit(node_id):
        if node_id in emitted:
            return emitted[node_id]
        node = graph.nodes[node_id]
        kind = node["t"]
        if node_id in channels:
            expr = f"channel[{channels[node_id]}]"
        elif kind == "constant":
            expr = f"point({float_literal(node['v'])})"
        elif kind in ("cache", "blend_density"):
            expr = emit(node["in"])
        elif kind == "simple" and node["kind"] in ("beardifier", "blend_offset", "blend_alpha"):
            expr = "point(1.0f)" if node["kind"] == "blend_alpha" else "point(0.0f)"
        elif kind == "binary" and node["op"] in ("add", "mul", "min", "max"):
            expr = f"bounds_{node['op']}({emit(node['l'])}, {emit(node['r'])})"
        elif kind == "unary" and node["op"] in ("abs", "squeeze"):
            expr = f"bounds_{node['op']}({emit(node['in'])})"
        elif kind == "range_choice":
            expr = (f"bounds_choice({emit(node['in'])}, {float_literal(node['min_inclusive'])}, "
                    f"{float_literal(node['max_exclusive'])}, {emit(node['when_in'])}, {emit(node['when_out'])})")
        else:
            # The scalar upstream evaluator remains authoritative for unsupported expressions.
            expr = "unknown_bounds()"
        name = f"n{node_id}"
        lines.append(f"    const Bounds {name} = {expr};")
        emitted[node_id] = name
        return name

    root = emit(graph.roots["final_density"])
    return ("__device__ inline Bounds density_bounds(const Bounds* channel) {\n"
            + "\n".join(lines) + f"\n    return {root};\n}}\n")


if __name__ == "__main__":
    codegen, ir_path, material_path, router_path, bounds_path = sys.argv[1:]
    sys.path.insert(0, codegen)
    from gen_router import Gen, flit
    from ir import IR

    graph = IR(ir_path)
    with open(material_path, encoding="utf-8") as source:
        generator = Gen(graph, json.load(source))
    Path(router_path).write_text(generator.generate(), encoding="utf-8")
    Path(bounds_path).write_text(density_bounds(graph, generator, flit), encoding="utf-8")
