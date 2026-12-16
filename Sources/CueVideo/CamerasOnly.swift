import SwiftUI
import CueATEM

// Operate without a switcher: a church that only drives PTZ cameras (no ATEM address in
// Setup) still gets the joystick, zoom, focus and shots. There is no Next or Live, so the
// controls drive the camera picked here.

extension ConfigStore {
    /// No switcher is set up, so Operate drives the picked camera instead of the one on Next.
    var camerasOnly: Bool { config.atemHost.trimmingCharacters(in: .whitespaces).isEmpty }
}

extension PTZController {
    /// The camera picked to drive when there's no switcher, if it has an address.
    var picked: PTZCamera? { cameras.first { $0.id == selected && !$0.host.isEmpty } }

    /// Picks the first camera with an address when nothing usable is picked.
    func pickFirstIfNeeded() {
        if picked == nil, let c = cameras.first(where: { !$0.host.isEmpty }) { selected = c.id }
    }
}

/// Top half of Operate with no switcher: the picked camera's picture (or its name) and a
/// tile for each camera to pick which one the controls below drive.
struct CamerasOnlyMonitor: View {
    @EnvironmentObject var ptz: PTZController
    @EnvironmentObject var store: ConfigStore

    var cams: [PTZCamera] { ptz.cameras.filter { !$0.host.isEmpty } }

    var body: some View {
        VStack(spacing: T.s3) {
            ZStack(alignment: .topLeading) {
                if let c = ptz.picked, CameraPicture.of(c, store, role: .monitor) != nil {
                    CameraVideo(camera: c, role: .monitor).id(c.id)
                } else {
                    T.surfaceSunken
                    Text(ptz.picked?.name ?? "No camera picked")
                        .font(.sans(34, .bold)).foregroundStyle(T.inkMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Text("CAMERA").font(.sans(11, .bold)).tracking(1).foregroundStyle(T.onAction)
                    .padding(.horizontal, 6).frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: T.rSM).fill(T.preview))
                    .padding(T.s2)
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(Rectangle())
            .overlay(Rectangle().stroke(T.preview, lineWidth: 2))
            if cams.isEmpty {
                Text("No cameras set up yet. Add them in Setup (⌘,).").font(.sans(13)).foregroundStyle(T.inkMuted)
                    .frame(height: 96)
            } else {
                HStack(spacing: T.s2) { ForEach(cams) { c in CameraPickTile(camera: c) } }
                    .frame(height: 96)
            }
        }
        .onAppear { ptz.pickFirstIfNeeded() }
        .onChange(of: ptz.cameras.map(\.id)) { _, _ in ptz.pickFirstIfNeeded() }
    }
}

/// One camera to pick: its picture when it has one, its name, and whether it's answering.
struct CameraPickTile: View {
    let camera: PTZCamera
    @EnvironmentObject var ptz: PTZController
    @EnvironmentObject var store: ConfigStore

    var picked: Bool { ptz.selected == camera.id }

    var body: some View {
        Button { ptz.selected = camera.id } label: {
            ZStack(alignment: .bottomLeading) {
                if CameraPicture.of(camera, store, role: .tile) != nil {
                    CameraVideo(camera: camera).id(camera.id)
                } else {
                    T.surfaceRaised
                }
                HStack(spacing: 6) {
                    Circle().fill(ptz.online.contains(camera.id) ? T.success : T.lineStrong).frame(width: 8, height: 8)
                    Text(camera.name.isEmpty ? camera.host : camera.name).font(.sans(14, .semibold)).lineLimit(1)
                }
                .foregroundStyle(CameraPicture.of(camera, store, role: .tile) != nil ? .white : T.ink)
                .padding(.horizontal, 8).frame(height: 26)
                .padding(6)
            }
            .frame(maxWidth: 220, maxHeight: .infinity)
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(Rectangle())
            .overlay(Rectangle().stroke(picked ? T.preview : T.line, lineWidth: picked ? 3 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .help(ptz.online.contains(camera.id) ? "Drive \(camera.name)" : "Drive \(camera.name) (not answering)")
    }
}
