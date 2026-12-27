"""Select SwiftUI's State wrapper explicitly on CLT SDKs without StateMacro."""
import re
import sys
from pathlib import Path

views = Path(sys.argv[1]) / "Sources/rootshellVNC/Views"
for name in ["ConnectionView", "RemoteScreenView", "RemoteDesktopView", "VNCFileTransferViews"]:
    path = views / (name + ".swift")
    old = path.read_text()
    new, count = re.subn(r"@State\b", "@PaneportViewState", old)
    if count:
        path.write_text(new + "\nimport SwiftUI\nprivate typealias PaneportViewState<T> = SwiftUI.State<T>\n")
