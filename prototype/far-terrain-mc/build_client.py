"""Build the named Minecraft 26.3 Fabric client jar from an existing classpath."""
import argparse
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from zipfile import ZipFile, ZIP_DEFLATED

here = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--classpath", default=os.environ.get("PRISM_CLASSPATH"),
                    help="26.3 client, its libraries, Fabric Loader and Mixin; uses the host path separator")
parser.add_argument("--out", type=Path, default=here / "build/prism-ultrafar.jar")
args = parser.parse_args()
if not args.classpath:
    parser.error("supply --classpath or PRISM_CLASSPATH")
javac = Path(os.environ["JAVA_HOME"]) / "bin/javac" if "JAVA_HOME" in os.environ else "javac"
with TemporaryDirectory() as tmp:
    root = Path(tmp)
    classes = root / "classes"
    classes.mkdir()
    # An argument file also fits large Windows game classpaths. javac reads slash paths on Windows.
    entries = []
    for entry in args.classpath.split(os.pathsep):
        if Path(entry).name == "*":
            entries.extend(str(path) for path in sorted(Path(entry).parent.glob("*.jar")))
        else:
            entries.append(entry)
    flag = root / "classpath.args"
    flag.write_text('-classpath\n"' + os.pathsep.join(entries).replace('\\', '/').replace('"', '\\"') + '"\n', encoding="utf-8")
    subprocess.run([str(javac), "--release", "25", "-proc:none", "@"+str(flag), "-d", str(classes),
                    *map(str, sorted((here / "src/main/java").rglob("*.java")))], check=True)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with ZipFile(args.out, "w", ZIP_DEFLATED) as jar:
        for base in (classes, here / "src/main/resources"):
            for source in sorted(base.rglob("*")):
                if source.is_file():
                    jar.write(source, source.relative_to(base).as_posix())
    print(args.out)
