import SwiftUI
import CueATEM

/// One place a camera can be sent: a shot saved in CueVideo, or a preset stored on the camera.
enum DeckItem: Hashable {
    case shot(PTZShot)
    case preset(Int, String)

    var name: String {
        switch self {
        case .shot(let s): s.name
        case .preset(_, let n): n
        }
    }
    /// What the deck remembers as the camera's last-used place.
    var key: String {
        switch self {
        case .shot(let s): "shot:\(s.id)"
        case .preset(let n, _): "preset:\(n)"
        }
    }
    var isPreset: Bool { if case .preset = self { true } else { false } }
}

/// What the shot deck remembers between views and what the keyboard acts on: the page each
/// camera is showing, and the place each camera was last sent to.
final class ShotDeckState: ObservableObject {
    static let shared = ShotDeckState()
    static let perPage = 10, columns = 5

    @Published var page: [UUID: Int] = [:]
    @Published var lastUsed: [UUID: String] = [:]

    /// The keys on the tiles, laid out like the grid: the top row on Q W E R T, the bottom on
    /// A S D F G. (1 to 0 already pick sources.)
    static let letters = ["Q", "W", "E", "R", "T", "A", "S", "D", "F", "G"]
    static let keyCodes: [UInt16: Int] = [12: 0, 13: 1, 14: 2, 15: 3, 17: 4, 0: 5, 1: 6, 2: 7, 3: 8, 5: 9]

    /// The camera's places in button order: its saved shots, then its own presets.
    func items(_ c: PTZCamera, _ ptz: PTZController) -> [DeckItem] {
        let shots = c.shots.filter { $0.kind == .position }.map { DeckItem.shot($0) }
        let names = ptz.presetNames(c)
        return shots + Self.presets(c, ptz).map { .preset($0, names[$0] ?? "Preset \($0)") }
    }

    /// The camera's own presets in button order (exposure presets live in the exposure panel).
    /// A VISCA camera can't say which presets it holds, so it shows only the ones given a name.
    static func presets(_ c: PTZCamera, _ ptz: PTZController) -> [Int] {
        let place = Dictionary(c.presetOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return ptz.presetNames(c).keys.filter { !(ptz.exposurePresets[c.id]?.contains($0) ?? false) }
            .sorted { (place[$0] ?? Int.max, $0) < (place[$1] ?? Int.max, $1) }
    }

    /// Pages the camera needs: its places, plus room for the save tile.
    func pages(_ c: PTZCamera, _ ptz: PTZController) -> Int {
        let n = items(c, ptz).count + (ptz.canSaveShots(c) ? 1 : 0)
        return max(1, (n + Self.perPage - 1) / Self.perPage)
    }

    func page(of c: PTZCamera, _ ptz: PTZController) -> Int { min(page[c.id] ?? 0, pages(c, ptz) - 1) }

    func turn(_ c: PTZCamera, by d: Int, _ ptz: PTZController) {
        page[c.id] = max(0, min(pages(c, ptz) - 1, page(of: c, ptz) + d))
    }

    func go(_ item: DeckItem, camera c: PTZCamera, _ ptz: PTZController) {
        switch item {
        case .shot(let s): ptz.go(to: s, camera: c.id)
        case .preset(let n, _): ptz.recall(n, camera: c.id)
        }
        lastUsed[c.id] = item.key
    }

    /// A tile's key, pressed: sends the camera on Next to that tile on the page it's showing.
    func press(slot: Int, camera c: PTZCamera, _ ptz: PTZController) {
        let items = items(c, ptz), i = page(of: c, ptz) * Self.perPage + slot
        guard i < items.count else { return }
        go(items[i], camera: c, ptz)
    }
}

/// The saved shots: one camera at a time. Tabs across the top, one per camera; the shown camera
/// follows Next, and tapping a tab puts that camera on Next. Its shots fill a 5 by 2 grid of
/// big tiles, paged with the arrows (or [ and ]) instead of scrolling. Each tile has a key, Q to G.
/// The last tile saves where the camera is now. Right-click a shot to update, rename or delete it;
/// hold one, then drag it, to put it somewhere else on its page.
/// The Live camera's tab shows its shots, locked: a tap asks before it moves the camera on air.
struct ShotDeck: View {
    @EnvironmentObject var booth: Booth
    @EnvironmentObject var atem: ATEMClient
    @EnvironmentObject var ptz: PTZController
    @EnvironmentObject var store: ConfigStore
    @ObservedObject var deck = ShotDeckState.shared

    /// The Live camera, when its tab was tapped. Otherwise the deck shows the camera on Next.
    @State private var viewingLive: UUID?
    @State private var saving = false
    @State private var newName = ""
    @State private var renaming: (camera: UUID, shot: PTZShot)?
    @State private var deleting: (camera: UUID, shot: PTZShot)?
    @State private var deletingPreset: (camera: UUID, n: Int)?
    @State private var replacingPreset: (camera: UUID, n: Int)?
    /// For a camera that can't list its presets: which one "Save" writes to.
    @State private var presetSlot = ""
    /// For a camera that keeps only the presets it has: which one the new shot goes over,
    /// and the shot's name, carried to the confirm.
    @State private var pickedPreset: Int?
    @State private var replaceName = ""
    /// Said at the top of the save popover when it comes back after a save the camera didn't keep.
    @State private var saveNote: String?
    @State private var liveMove: (camera: UUID, run: () -> Void)?
    @State private var problem: String?
    @State private var drag: ShotDrag?

    static let gap: CGFloat = 6
    static let noReading = "The camera didn't report its settings, so the shot wasn't saved. Check that it's answering and try again."

    var cams: [PTZCamera] { ptz.cameras.filter { !$0.host.isEmpty } }
    // With no switcher there is no Live, and the picked camera stands in for Next.
    func onLive(_ c: PTZCamera) -> Bool { !store.camerasOnly && (c.atemInput.map { (atem.state.tally[$0] ?? 0) & 1 != 0 } ?? false) }
    func onNext(_ c: PTZCamera) -> Bool {
        store.camerasOnly ? c.id == ptz.selected : c.atemInput != nil && c.atemInput == atem.state.preview[booth.me]
    }

    var shown: PTZCamera? {
        if let id = viewingLive, let c = cams.first(where: { $0.id == id }), onLive(c) { return c }
        return cams.first(where: onNext)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.gap) {
            tabs
            if cams.isEmpty {
                note("No cameras set up yet. Add them in Setup (⌘,).")
            } else if let c = shown {
                if onLive(c) { liveBanner(c) }
                grid(c)
                pager(c)
            } else {
                note(store.camerasOnly ? "Pick a camera to see its shots. Tap a camera above." : "Put a camera on Next to see its shots. Tap a camera above.")
            }
        }
        .onChange(of: atem.state.preview[booth.me]) { _, _ in viewingLive = nil }
        .alert("Rename shot", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Pulpit", text: $newName)
            Button("Save") { rename() }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Delete \(deleting?.shot.name ?? "this shot")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let d = deleting, let i = ptz.cameras.firstIndex(where: { $0.id == d.camera }) {
                    ptz.cameras[i].shots.removeAll { $0.id == d.shot.id }
                }
                deleting = nil
            }
        }
        .confirmationDialog(presetQuestion, isPresented: Binding(get: { deletingPreset != nil }, set: { if !$0 { deletingPreset = nil } })) {
            Button("Delete from camera", role: .destructive) {
                if let d = deletingPreset {
                    ptz.deleteCameraPreset(d.n, camera: d.camera) { why in
                        if let why { problem = "Couldn't delete that preset. \(why)" }
                    }
                }
                deletingPreset = nil
            }
        } message: {
            Text("This removes it from the camera itself, for every controller that uses it. It can't be undone.")
        }
        .confirmationDialog(replaceQuestion, isPresented: Binding(get: { replacingPreset != nil }, set: { if !$0 { replacingPreset = nil } })) {
            Button("Replace on camera", role: .destructive) {
                if let r = replacingPreset {
                    ptz.replaceCameraPreset(r.n, name: replaceName, camera: r.camera) { why in
                        if let why { problem = "Couldn't replace that preset. \(why)" }
                    }
                }
                replacingPreset = nil
            }
        } message: {
            Text("The preset will point where the camera is now, for every controller that uses it. What it pointed at before can't be brought back.")
        }
        .confirmationDialog(liveQuestion, isPresented: Binding(get: { liveMove != nil }, set: { if !$0 { liveMove = nil } })) {
            Button("Move it on Live", role: .destructive) { liveMove?.run(); liveMove = nil }
        } message: {
            Text("Everyone watching will see the camera move.")
        }
        .alert(problem ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    func note(_ s: String) -> some View {
        Text(s).font(.sans(13)).foregroundStyle(T.inkSubtle)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: T.rMD).stroke(T.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
    }

    // MARK: Tabs

    var tabs: some View {
        HStack(spacing: Self.gap) {
            ForEach(cams) { c in tab(c) }
            Spacer(minLength: 0)
        }
        .frame(height: 30)
    }

    func tab(_ c: PTZCamera) -> some View {
        let live = onLive(c), next = onNext(c), open = shown?.id == c.id
        let count = deck.items(c, ptz).count
        return Button {
            if store.camerasOnly { ptz.selected = c.id }
            else if live { viewingLive = c.id }
            else if let i = c.atemInput { viewingLive = nil; atem.setPreview(i, me: booth.me) }
        } label: {
            HStack(spacing: 6) {
                Text(c.name).font(.sans(13, .bold)).lineLimit(1)
                if live || next {
                    Text(live ? "LIVE" : (store.camerasOnly ? "PICKED" : "NEXT")).font(.sans(9, .bold)).tracking(0.8).foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(height: 15)
                        .background(RoundedRectangle(cornerRadius: 3).fill(live ? T.program : T.preview))
                }
                Text("\(count)").font(.sans(11, .semibold)).monospacedDigit().foregroundStyle(T.inkSubtle)
            }
            .foregroundStyle(open ? T.ink : T.inkMuted)
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: T.rMD).fill(open ? T.surfaceRaised : T.surfaceSunken))
            .overlay(RoundedRectangle(cornerRadius: T.rMD)
                .stroke(live ? T.program : (next ? T.preview : T.line), lineWidth: open && (live || next) ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .help(store.camerasOnly ? "Drive \(c.name)" : live ? "\(c.name) is on Live. Show its shots (they ask before moving it)." : "Put \(c.name) on Next")
    }

    func liveBanner(_ c: PTZCamera) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("\(c.name) is on Live. A shot here moves it on air, so each one asks first.")
        }
        .font(.sans(11, .semibold)).foregroundStyle(T.program)
    }

    // MARK: Grid

    func grid(_ c: PTZCamera) -> some View {
        let items = deck.items(c, ptz)
        let page = deck.page(of: c, ptz), per = ShotDeckState.perPage, cols = ShotDeckState.columns
        let start = page * per
        let canSave = ptz.canSaveShots(c)
        let nShots = items.filter { !$0.isPreset }.count
        let live = onLive(c)
        return GeometryReader { g in
            let w = (g.size.width - Self.gap * CGFloat(cols - 1)) / CGFloat(cols)
            let h = (g.size.height - Self.gap) / 2
            let size = CGSize(width: w + Self.gap, height: h + Self.gap)
            ZStack(alignment: .topLeading) {
                ForEach(0..<per, id: \.self) { slot in
                    let i = start + slot
                    let at = CGPoint(x: CGFloat(slot % cols) * size.width, y: CGFloat(slot / cols) * size.height)
                    Group {
                        if i < items.count {
                            let item = items[i]
                            // Shots and the camera's presets each move within their own run on this page.
                            let run = item.isPreset ? (max(nShots, start) - start)...(min(items.count, start + per) - 1 - start)
                                                    : 0...(min(nShots, start + per) - 1 - start)
                            DeckTile(item: item, letter: ShotDeckState.letters[slot], used: deck.lastUsed[c.id] == item.key,
                                     live: live, canDrag: run.count > 1) {
                                go(c) { deck.go(item, camera: c, ptz) }
                            } onLift: {
                                drag = ShotDrag(camera: c.id, page: page, from: slot, range: run, cell: size)
                            } onDrag: { drag?.moved = $0 } onDrop: { drop(c) }
                            .contextMenu { menu(item, c) }
                            .modifier(ShotPlace(drag: drag, camera: c.id, page: page, slot: slot))
                        } else if i == items.count, canSave {
                            saveTile(c)
                        } else {
                            RoundedRectangle(cornerRadius: T.rMD).fill(T.surfaceSunken.opacity(0.5))
                        }
                    }
                    .frame(width: w, height: h)
                    .offset(x: at.x, y: at.y)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder func menu(_ item: DeckItem, _ c: PTZCamera) -> some View {
        switch item {
        case .shot(let s):
            Button("Update to where the camera is now") {
                ptz.saveShot("", camera: c.id, kind: s.kind, replacing: s.id) { if !$0 { problem = Self.noReading } }
            }
            Button("Rename…") { newName = s.name; renaming = (c.id, s) }
            Divider()
            Button("Delete…") { deleting = (c.id, s) }
        case .preset(let n, _):
            if ptz.canSaveShots(c) {
                Button("Replace with where the camera is now…") { replaceName = ""; replacingPreset = (c.id, n) }
                Button("Delete from camera…") { deletingPreset = (c.id, n) }
            }
        }
    }

    func saveTile(_ c: PTZCamera) -> some View {
        Button { newName = ""; saveNote = nil; pickedPreset = nil; saving = true } label: {
            VStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 16, weight: .bold))
                Text("Save where \(c.name) is").font(.sans(12, .semibold)).lineLimit(2).multilineTextAlignment(.center)
            }
            .foregroundStyle(T.accentStrong).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: T.rMD).stroke(T.lineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .help("Save where \(c.name) is pointing now as a new shot")
        .popover(isPresented: $saving, arrowEdge: .top) { savePopover(c) }
    }

    // MARK: Pager

    func pager(_ c: PTZCamera) -> some View {
        let pages = deck.pages(c, ptz), page = deck.page(of: c, ptz)
        return HStack(spacing: T.s2) {
            Button { deck.turn(c, by: -1, ptz) } label: { arrow("chevron.left", on: page > 0) }
                .buttonStyle(PressStyle()).disabled(page == 0).help("Previous page ([)")
            HStack(spacing: 5) {
                ForEach(0..<pages, id: \.self) { p in
                    Circle().fill(p == page ? T.accent : T.lineStrong).frame(width: 6, height: 6)
                        .onTapGesture { deck.page[c.id] = p }
                }
            }
            Button { deck.turn(c, by: 1, ptz) } label: { arrow("chevron.right", on: page < pages - 1) }
                .buttonStyle(PressStyle()).disabled(page >= pages - 1).help("Next page (])")
            Text("Page \(page + 1) of \(pages)").font(.sans(11, .semibold)).foregroundStyle(T.inkSubtle)
            Spacer()
            Text("Keys Q–G send \(c.name) to a shot").font(.sans(11)).foregroundStyle(T.inkSubtle)
        }
        .frame(height: 22)
        .opacity(pages > 1 ? 1 : 0.6)
    }

    func arrow(_ icon: String, on: Bool) -> some View {
        Image(systemName: icon).font(.system(size: 11, weight: .bold))
            .foregroundStyle(on ? T.ink : T.inkSubtle.opacity(0.5))
            .frame(width: 30, height: 22)
            .background(RoundedRectangle(cornerRadius: T.rSM).fill(T.surfaceRaised))
            .contentShape(Rectangle())
    }

    // MARK: Actions

    /// Moves a camera, asking first if it's on Live.
    func go(_ c: PTZCamera, _ run: @escaping () -> Void) {
        if onLive(c) { liveMove = (c.id, run) } else { run() }
    }

    /// Puts the dragged shot down where it was dropped, and saves the new order.
    func drop(_ c: PTZCamera) {
        defer { drag = nil }
        guard let d = drag, d.to != d.from, let ci = ptz.cameras.firstIndex(where: { $0.id == d.camera }) else { return }
        let items = deck.items(ptz.cameras[ci], ptz)
        let from = d.page * ShotDeckState.perPage + d.from, to = d.page * ShotDeckState.perPage + d.to
        guard from < items.count, to < items.count, items[from].isPreset == items[to].isPreset else { return }
        if items[from].isPreset {
            let nShots = items.filter { !$0.isPreset }.count
            var list = ShotDeckState.presets(ptz.cameras[ci], ptz)
            list.insert(list.remove(at: from - nShots), at: to - nShots)
            ptz.cameras[ci].presetOrder = list
        } else {
            // Exposure shots share the list: reorder the position shots within the places they hold.
            var all = ptz.cameras[ci].shots
            let slots = all.indices.filter { all[$0].kind == .position }
            var list = slots.map { all[$0] }
            list.insert(list.remove(at: from), at: to)
            for (k, i) in slots.enumerated() { all[i] = list[k] }
            ptz.cameras[ci].shots = all
        }
    }

    var liveQuestion: String {
        guard let id = liveMove?.camera, let c = ptz.cameras.first(where: { $0.id == id }) else { return "Move the live camera?" }
        return "\(c.name) is on Live. Move it anyway?"
    }

    var presetQuestion: String {
        guard let d = deletingPreset, let c = ptz.cameras.first(where: { $0.id == d.camera }) else { return "Delete this preset?" }
        return "Delete \"\(ptz.presetNames(c)[d.n] ?? "Preset \(d.n)")\" from \(c.name)?"
    }

    var replaceQuestion: String {
        guard let r = replacingPreset, let c = ptz.cameras.first(where: { $0.id == r.camera }) else { return "Replace this preset?" }
        let old = ptz.presetNames(c)[r.n] ?? "Preset \(r.n)"
        return replaceName.isEmpty ? "Replace \"\(old)\" on \(c.name) with where it's pointing now?"
            : "Replace \"\(old)\" on \(c.name) with where it's pointing now, as \"\(replaceName)\"?"
    }

    /// How a new shot on this camera is kept.
    enum SaveWay: Equatable {
        /// Pan, tilt and zoom, kept by CueVideo.
        case position
        /// A new preset on the camera, in a slot it isn't using (cameras that list their presets).
        case newPreset
        /// A preset number a person picks (cameras that can't list their presets).
        case chosenPreset
        /// Over one of the camera's own presets, picked by a person and confirmed (cameras that
        /// list their presets but don't keep new ones, like the Tenveo PTZCamera).
        case replacePreset
    }

    static func saveWay(_ c: PTZCamera, _ ptz: PTZController) -> SaveWay {
        saveWay(proto: c.proto, reportsPosition: ptz.reportsPosition(c), keepsNewPresets: ptz.keepsNewPresets(c))
    }

    static func saveWay(proto: VISCAProtocol, reportsPosition: Bool, keepsNewPresets: Bool) -> SaveWay {
        if reportsPosition { return .position }
        guard proto == .onvif else { return .chosenPreset }
        return keepsNewPresets ? .newPreset : .replacePreset
    }

    /// The camera's presets a shot can go over, in number order, with their names.
    static func replaceChoices(_ names: [Int: String]) -> [(n: Int, label: String)] {
        names.keys.sorted().map { n in
            let name = names[n] ?? ""
            return (n, name.isEmpty || name == "\(n)" ? "Preset \(n)" : "\(n) · \(name)")
        }
    }

    /// A preset number typed by a person: 1 to 255.
    static func slot(_ s: String) -> Int? {
        guard let n = Int(s.trimmingCharacters(in: .whitespaces)), (1...255).contains(n) else { return nil }
        return n
    }

    func savePopover(_ t: PTZCamera) -> some View {
        let way = Self.saveWay(t, ptz)
        return VStack(alignment: .leading, spacing: T.s3) {
            Text("Save a shot on \(t.name)").font(.sans(14, .bold))
            if let saveNote {
                Text(saveNote).font(.sans(12, .semibold)).foregroundStyle(T.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch way {
            case .position:
                Text("Pan, tilt and zoom, where the camera is pointing now.")
                    .font(.sans(12)).foregroundStyle(T.inkMuted)
            case .newPreset:
                Text("This camera doesn't say where it's pointing, so the shot is saved on the camera as a new preset, in a slot it isn't using.")
                    .font(.sans(12)).foregroundStyle(T.inkMuted).fixedSize(horizontal: false, vertical: true)
            case .chosenPreset:
                Text("This camera doesn't say where it's pointing or which presets it has, so the shot is saved on the camera as the preset you pick. Anything already saved in that preset is replaced.")
                    .font(.sans(12)).foregroundStyle(T.inkMuted).fixedSize(horizontal: false, vertical: true)
                TextField("Preset number", text: $presetSlot).textFieldStyle(.roundedBorder)
            case .replacePreset:
                Text("This camera only keeps the presets it already has, so the shot goes over one of them. Pick which; you'll be asked to confirm.")
                    .font(.sans(12)).foregroundStyle(T.inkMuted).fixedSize(horizontal: false, vertical: true)
                let choices = Self.replaceChoices(ptz.presetNames(t))
                if choices.isEmpty {
                    Text("It has no presets yet. Save one with its own controls first.")
                        .font(.sans(12)).foregroundStyle(T.inkMuted)
                } else {
                    Picker("Preset", selection: $pickedPreset) {
                        Text("Pick a preset").tag(Int?.none)
                        ForEach(choices, id: \.n) { c in Text(c.label).tag(Int?.some(c.n)) }
                    }
                }
            }
            TextField("Pulpit", text: $newName)
                .textFieldStyle(.roundedBorder).onSubmit { save(t) }
            HStack {
                Spacer()
                Button("Cancel") { saving = false }.keyboardShortcut(.cancelAction)
                Button(way == .chosenPreset ? "Save to preset" : way == .replacePreset ? "Replace…" : "Save") { save(t) }
                    .keyboardShortcut(.defaultAction)
                    .disabled((way == .chosenPreset && Self.slot(presetSlot) == nil) || (way == .replacePreset && pickedPreset == nil))
            }
        }
        .padding(T.s4)
        .frame(width: 300)
    }

    func save(_ t: PTZCamera) {
        let name = newName.trimmingCharacters(in: .whitespaces)
        switch Self.saveWay(t, ptz) {
        case .position:
            ptz.saveShot(name, camera: t.id, kind: .position) { ok in
                guard !ok else { return }
                problem = ptz.reportsPosition(t) ? Self.noReading
                    : "\(t.name) doesn't say where it's pointing, so the shot wasn't saved. Save again to keep it on the camera as a preset."
            }
        case .newPreset:
            ptz.saveCameraPreset(name, camera: t.id) { r in
                guard case .failure(let e) = r else { return }
                if e.notKept {
                    // Lead on to the way this camera does keep shots: over one of its presets.
                    newName = name
                    pickedPreset = nil
                    saveNote = "\(t.name) didn't keep a new preset. Pick one of its presets for this shot to go over."
                    saving = true
                } else {
                    problem = "The shot wasn't saved. \(e.description)"
                }
            }
        case .chosenPreset:
            guard let n = Self.slot(presetSlot) else { return }
            ptz.storeCameraPreset(n, name: name, camera: t.id)
        case .replacePreset:
            guard let n = pickedPreset else { return }
            replaceName = name
            saving = false
            // The popover closes first, then the confirm opens.
            DispatchQueue.main.async { replacingPreset = (t.id, n) }
            return
        }
        saving = false
    }

    func rename() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        if let r = renaming, !name.isEmpty,
           let i = ptz.cameras.firstIndex(where: { $0.id == r.camera }), let j = ptz.cameras[i].shots.firstIndex(where: { $0.id == r.shot.id }) {
            ptz.cameras[i].shots[j].name = name
        }
        renaming = nil
    }
}

/// A tile being dragged to a new place on its page: where it started, and how far it has been carried.
struct ShotDrag: Equatable {
    var camera: UUID
    var page: Int
    var from: Int
    /// The slots it may land on: its own run (saved shots, or the camera's presets) on this page.
    var range: ClosedRange<Int>
    /// A tile plus the gap to the next one, across and down.
    var cell: CGSize
    var moved: CGSize = .zero

    static let columns = ShotDeckState.columns

    /// The slot it would land in if dropped now.
    var to: Int {
        let col = min(Self.columns - 1, max(0, from % Self.columns + Int((moved.width / cell.width).rounded())))
        let row = min(1, max(0, from / Self.columns + Int((moved.height / cell.height).rounded())))
        return min(range.upperBound, max(range.lowerBound, row * Self.columns + col))
    }

    func spot(_ slot: Int) -> CGPoint {
        CGPoint(x: CGFloat(slot % Self.columns) * cell.width, y: CGFloat(slot / Self.columns) * cell.height)
    }

    /// How far the tile in `slot` sits from its usual place: the dragged one follows the mouse,
    /// the ones it passes step along to make room.
    func shift(_ slot: Int) -> CGSize {
        if slot == from { return moved }
        let dest = from < slot && slot <= to ? slot - 1 : (to <= slot && slot < from ? slot + 1 : slot)
        let a = spot(slot), b = spot(dest)
        return CGSize(width: b.x - a.x, height: b.y - a.y)
    }
}

/// Moves a tile while a drag on its page is under way.
struct ShotPlace: ViewModifier {
    let drag: ShotDrag?
    let camera: UUID
    let page: Int
    let slot: Int

    func body(content: Content) -> some View {
        let d = drag.flatMap { $0.camera == camera && $0.page == page && $0.range.contains(slot) ? $0 : nil }
        let mine = d?.from == slot
        content
            .offset(d?.shift(slot) ?? .zero)
            .zIndex(mine ? 1 : 0)
            .animation(mine || d == nil ? nil : .easeOut(duration: 0.15), value: d?.to)
    }
}

/// One shot in the deck: its key, its name, and whether it's where the camera was last sent.
/// A click sends the camera there. Held for a moment it lifts, and can be dragged to a new place.
struct DeckTile: View {
    let item: DeckItem
    let letter: String
    let used: Bool
    let live: Bool
    let canDrag: Bool
    let action: () -> Void
    let onLift: () -> Void
    let onDrag: (CGSize) -> Void
    let onDrop: () -> Void

    @State private var press: UUID?
    @State private var lifted = false
    @State private var strayed = false

    var body: some View {
        ZStack {
            Text(item.name).font(.sans(15, .bold)).lineLimit(2).minimumScaleFactor(0.7)
                .multilineTextAlignment(.center).padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            Text(letter).font(.sans(10, .bold)).monospaced()
                .foregroundStyle(used ? T.onAction : T.inkMuted)
                .frame(width: 18, height: 16)
                .background(RoundedRectangle(cornerRadius: 3).stroke(used ? T.onAction.opacity(0.5) : T.lineStrong))
                .padding(6)
        }
        .overlay(alignment: .topTrailing) {
            if used {
                Text("HERE").font(.sans(9, .bold)).tracking(0.8).foregroundStyle(T.onAction).padding(7)
            }
        }
        .overlay(alignment: .bottom) {
            if item.isPreset {
                Text("ON CAMERA").font(.sans(8, .bold)).tracking(0.6).opacity(0.6).padding(.bottom, 5)
            }
        }
        .foregroundStyle(used ? T.onAction : T.ink)
        .background(RoundedRectangle(cornerRadius: T.rMD).fill(used ? T.accent : T.surfaceRaised))
        .overlay(RoundedRectangle(cornerRadius: T.rMD).stroke(lifted || used ? T.accent : (live ? T.program.opacity(0.5) : T.line), lineWidth: lifted ? 2 : 1))
        .opacity(lifted ? 1 : (press != nil && !strayed ? 0.7 : (live && !used ? 0.75 : 1)))
        .scaleEffect(lifted ? 1.05 : 1)
        .shadow(color: .black.opacity(lifted ? 0.35 : 0), radius: 6, y: 2)
        .animation(.easeOut(duration: 0.12), value: lifted)
        .contentShape(Rectangle())
        // Measured against the window, since the tile itself moves under the mouse.
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { v in
                if press == nil {
                    let id = UUID()
                    press = id; strayed = false
                    guard canDrag else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        guard press == id, !strayed else { return }
                        lifted = true
                        onLift()
                    }
                }
                if lifted { onDrag(v.translation) }
                else if hypot(v.translation.width, v.translation.height) > 8 { strayed = true }
            }
            .onEnded { _ in
                if lifted { onDrop() } else if !strayed { action() }
                press = nil; lifted = false; strayed = false
            })
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
        .help(canDrag ? "Click (or press \(letter)) to go to this shot. Hold, then drag, to move it." : "Click (or press \(letter)) to go to this shot")
    }
}
