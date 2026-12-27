# Third-party components

Paneport builds [rootshell-vnc v0.1.62](https://github.com/kitknox/rootshell-vnc/tree/3d960bc74ea3429cd0d536eddd0bdbd21dfd39e3) under its [MIT license](rootshell-vnc.LICENSE). The engine is downloaded into the build directory. [Package.resolved](Package.resolved) pins the Swift package dependencies. The build includes the engine license and each dependency's license and notice files in the app under `Contents/Resources/Licenses`.

The [Swift 6.1 patch](swift61.patch) splits one timestamp expression for the type checker, uses the pre-macOS 26 drawing APIs with Xcode 16 and assumes main-actor destruction for the optional clipboard synchronizer. The client does not enable that synchronizer.

The [credential store patch](no-keychain.patch) disables the engine's last-connection persistence. Paneport owns device identity and opt-in screen login storage. The native SwiftPM build is required by the object manifest reader. On installations lacking SwiftUI macro plug-ins, [state-compat.py](../Scripts/state-compat.py) selects the SwiftUI State property wrapper explicitly in the pinned engine's views.
