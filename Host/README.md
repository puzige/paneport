# Paneport Host

Build this component on the Mac running Google Chrome. It provides window video and PNG stills over the client's existing SSH connection. It does not handle keyboard input, store credentials or open a TCP or UDP port.

## Set up the remote Mac

Use an Apple silicon Mac with macOS 15 or later, the macOS SDK and Xcode command line tools. Stay signed into the graphical session with the same account used for Remote Login. Set up SSH, Screen Sharing and Chrome automation separately as described in the [client guide](../README.md).

From the repository root on the remote Mac, run these commands as that user.

```sh
bash Host/build.sh --install
cd "$HOME/Library/Application Support/LoomRetina"
open "./Paneport Host.app" --args --request
```

Allow **Paneport Host** to record the screen when macOS asks. If the app is already running, choose **Paneport Host → Request Screen Recording…** in the menu bar. You can also grant access in **System Settings → Privacy & Security → Screen & System Audio Recording**. Quit and reopen the app if macOS requests it.

In the same terminal, check the permission without capturing an image.

```sh
./capture permission
```

The expected output is `true`. If it remains `false`, check that you authorized the installed app and reopened it. Keep the host app in the installation directory beside both executables. The client uses this directory name for compatibility with earlier deployments.

## What access this grants

The macOS permission covers screen recording. The host code only accepts requests for on-screen, layer-zero Google Chrome windows. This includes private windows if Chrome exposes them. The app filters by window ID, and video requests also require a matching process ID. It captures one window per request, excludes child windows and the cursor, and writes no image files.

The app and helpers use a Unix socket in a directory accessible only to the installing user. Both check the peer's user ID. **Any process with access as that user can request Chrome window images**, including an SSH session for that account. Use this only with a trusted account. There is no separate per-window approval on the host.

The menu-bar app starts on demand and stays available until quit. Closing the SSH output pipe ends that video stream. Quit the client before quitting the host, since another helper request can reopen it. The installer creates no login item and requires no administrator access.

## Build and updates

To build without installing or launching anything, run `bash Host/build.sh`. Outputs are under `Host/.build/LoomRetina`. The script signs locally by default. Set `PANEPORT_SIGN_IDENTITY` to a valid signing identity to use it instead. macOS may ask for permission again after rebuilding.

Installation refuses to overwrite an existing directory. To replace a previous installation, disconnect the client, quit the old host apps, and move the previous directory aside in Finder before installing. To remove Paneport Host, quit it, remove its screen recording permission and remove the installation directory you created.

## Helper interface

Run the helpers from the installation directory. Diagnostics go to standard error. The two binary commands are intended for a pipe.

| Command | Standard output |
| --- | --- |
| `./capture permission` | Screen recording access as `true` or `false` |
| `./capture list` | JSON array with window ID, process ID, logical size and scale |
| `./capture frame WINDOW_ID` | One PNG at the window's native pixel size |
| `./stream WINDOW_ID PID` | Hardware H.264 access units in AVCC format |

Each access unit has a four-byte big-endian length followed by its payload. Each NAL unit has its own four-byte big-endian length. IDR frames include SPS and PPS. Video uses the native pixel size, with an upper target of 60 frames per second and no frame reordering. Unchanged frames are skipped. Hardware encoder limits apply. A covered or inactive page may suspend painting in Chrome.
