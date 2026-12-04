# MIDI Sidecar

MIDI Sidecar is a native macOS MIDI router with a patch canvas and an independent RTP-MIDI transport. It discovers Core MIDI devices and compatible Bonjour sessions, routes signals one-to-many, and shows per-device activity and local forwarding latency.

## Build from source

You need macOS 14 or later and Xcode 16 or later with its command-line tools selected. The current release build has been exercised on Apple silicon.

```sh
git clone https://github.com/tsymyn/midi-sidecar.git
cd midi-sidecar
git switch --detach v0.2.11
./script/build_and_run.sh
```

The script builds the release executable, stages `dist/MIDI Sidecar.app`, and opens it. To compile without opening the app, run `swift build --configuration release`. To develop against the latest code, use `git switch main`.

## Route MIDI

- Drag from a device's right-side output handle to another device's left-side input handle. Add additional cables to fan out.
- Press **Shift-Z** to fit all nodes on the canvas.

- Choose **MIDI Router In** in a local sender such as Playback to route it through the canvas. The optional RTP-MIDI listener also publishes a local port for direct network sends.
- Wire a discovered RTP-MIDI peer on the right side of the canvas to initiate a connection. Use the **RTP-MIDI** controls to start a listener for incoming connections.
- Select a cable for channel remapping, note transposition, and timing or CC filters. Right-click the canvas to add a virtual device, disconnect all, or arrange cards.

## Remote diagnostics

Use **Diagnostics → Save Diagnostics…** to export a JSON snapshot without setting up SSH. To query a running instance remotely, enable **Diagnostics** in the instance you want to inspect. From another Mac, use the SSH account that runs MIDI Sidecar:

```sh
./script/sidecar-diagnostics user@production-mac.local
```

The remote Mac needs macOS Remote Login enabled for that account. The helper queries a private Unix socket over SSH. The report includes discovery and routing state, counters, latency, and recent connection status. It omits raw MIDI bytes. Diagnostics start disabled on every launch.

## Current scope

This is an early test build. The independent transport opens an independent IPv4 RTP-MIDI session for each wired Bonjour peer and supports short MIDI 1.0 messages. Network SysEx, RTP recovery journals, and Network MIDI 2.0 are outside the current implementation. Latency readings describe local forwarding work. Verify interoperability and timing on your own rig before relying on it in a live show.

## Development and releases

Create a branch from `main`, push the branch, and open a pull request back to `main`. The macOS build runs on pull requests and pushes to `main`.

```sh
git switch main
git pull --ff-only
git switch -c feature/your-change
```

`VERSION` drives the app bundle version. For a release, update it in a pull request and create a matching annotated `vMAJOR.MINOR.PATCH` tag on the merged commit.

## License

MIDI Sidecar is licensed under the [MIT License](LICENSE).
