"""Link only the objects in SwiftPM's rootshellVNC dependency graph."""
import json
from pathlib import Path
import shutil
import subprocess
import sys

engine, stage = map(Path, sys.argv[1:])
output = stage / "Paneport.app/Contents"
build = engine / "scratch/arm64-apple-macosx/debug"
plan = json.loads((build / "description.json").read_text())
target = ["-target", "arm64-apple-macosx15.0", "-swift-version", "5", "-parse-as-library"]
modules = {"rootshellVNC", *plan["targetDependencyMap"]["rootshellVNC"]}
directories = {name + ".build" for name in modules}

# SwiftPM's library targets have no link file list of their own. The package
# test product has a complete list, including C objects built in subdirectories.
# Filter that manifest by the library graph, so stale objects and tests stay out.
manifest = build / "rootshellVNCPackageTests.product/Objects.LinkFileList"
objects = []
seen = set()
for entry in plan["writeCommands"][str(manifest)]["inputs"]:
    if entry["kind"] != "file":
        continue
    obj = Path(entry["name"])
    directory = obj.relative_to(build).parts[0]
    if directory not in directories:
        continue
    seen.add(directory)
    if obj.name != "resource_bundle_accessor.swift.o":
        objects.append(obj)
if seen != directories:
    sys.exit(f"Incomplete SwiftPM link plan. Missing {sorted(directories - seen)}")

# SwiftPM's generated Bundle.module for a command-line tool searches next to
# the executable and falls back to an absolute build path. Use app resources.
for module, name in [("rootshellVNC", "rootshellVNC_rootshellVNC.bundle"),
                     ("NIOPosix", "swift-nio_NIOPosix.bundle"),
                     ("NIOSSL", "swift-nio-ssl_NIOSSL.bundle")]:
    shutil.copytree(build / name, output / "Resources" / name)
    accessor = stage / f"{module}.swift"
    accessor.write_text(f'''import Foundation
extension Foundation.Bundle {{
    static let module = Bundle(url: Bundle.main.resourceURL!.appendingPathComponent("{name}"))!
}}
''')
    obj = accessor.with_suffix(".o")
    subprocess.run(["swiftc", *target, "-module-name", module, "-c", accessor, "-o", obj], check=True)
    objects.append(obj)

# Reuse the capture core. Exclude the standalone host UI and Unix listener.
bridge = stage / "Capture.h"
bridge.write_text("#include <stdint.h>\nvoid paneportCapture(int, uint32_t, int32_t, int);\n")
for name in ["Host", "Video"]:
    obj = stage / f"Capture{name}.o"
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fblocks", "-O2", "-DPANEPORT_EMBEDDED",
                    "-target", target[1], "-c", f"Host/{name}.m", "-o", obj], check=True)
    objects.append(obj)

filelist = stage / "Paneport.LinkFileList"
filelist.write_text("".join(f"{obj}\n" for obj in objects))
command = next(cmd for cmd in plan["swiftCommands"].values() if cmd["moduleName"] == "rootshellVNC")
flags = []
for arg in command["otherArguments"]:
    if arg.startswith("-fmodule-map-file="):
        flags.extend(["-Xcc", arg])

sources = sorted(Path("Sources/Paneport").glob("*.swift"))
subprocess.run(["swiftc", *target, "-O", "-module-name", "Paneport", "-I", build / "Modules",
                "-import-objc-header", bridge, "-framework", "ScreenCaptureKit",
                "-framework", "CoreMedia", "-framework", "CoreVideo", "-framework", "VideoToolbox",
                "-framework", "ImageIO",
                *flags, *sources, "-Xlinker", "-filelist", "-Xlinker", filelist,
                "-o", output / "MacOS/Paneport", "-lz", "-lc++"], check=True)
