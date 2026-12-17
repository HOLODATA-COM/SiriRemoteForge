//
//  LayoutView.swift
//  HyperVibe (settings UI — Layout tab)
//
//  Read-only "what every button does" map, built from the live parsed Config. An app "Hub"
//  row (one chip per mode) selects the mode being viewed; the drawn RemoteView on the left and
//  a grouped input→mapping list on the right show, per key, the resolved action and whether it's
//  Custom (defined in this mode), Inherited (from an ancestor mode), or System (unbound → native).
//  Hovering a row lights the matching element on the remote.
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct LayoutView: View {
    let config: Config
    /// Persist an edited config (writes config.jsonc → hot-reloads). Nil = read-only (snapshots).
    var onSave: ((Config) -> Bool)? = nil

    @State private var selectedMode: String?
    @State private var highlightedKey: String?
    /// The input row currently open in the editor panel (nil = nothing selected).
    @State private var selectedKey: String?
    @Environment(\.colorScheme) private var scheme
    /// Editing scope: nil = base bindings; else a layer name — rows edit `"<layer>.<key>"` in the
    /// current mode, i.e. "what this layer does in this app" (per-app layers).
    @State private var editLayer: String? = nil
    // Keep the app and layer drafts separate while switching tabs in the sheet.
    @State private var showAdd = false
    @State private var addIsLayer = false
    @State private var addName = ""
    @State private var addLayerTitle = ""
    @State private var addLayerColor = ""
    @State private var addLayerIcon = ""
    @State private var addBundleID = ""
    @State private var addTargetMode: String?
    @State private var appPickerError = false

    // The mode currently being viewed (falls back to the default if the selection is gone
    // after a hot-reload).
    private var mode: String {
        if let m = selectedMode, config.modes[m] != nil { return m }
        return config.defaultModeName
    }

    /// The config key a row edits: base key, or `"<layer>.<key>"` when a layer scope is selected.
    private func keyFor(_ base: String) -> String {
        editLayer.map { "\($0).\(base)" } ?? base
    }

    private var layerNames: [String] { config.layerModeNames }

    private var modeTitle: String {
        chipTitle(mode, apps: config.appsByMode, isDefault: mode == config.defaultModeName)
    }

    private func layerTitle(_ id: String) -> String {
        if let index = config.settings.layers.firstIndex(where: { $0.id == id }) {
            let configured = config.settings.layers[index].name?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let configured = configured, !configured.isEmpty { return configured }
            return L("Layer %d", index + 1)
        }
        if id == "BASE" { return L("Layer 1") }
        return id
    }

    /// When false, the content is laid out without a ScrollView — needed for offscreen
    /// ImageRenderer snapshots (a ScrollView measures as empty when rendered headless).
    var scrolls: Bool = true

    init(config: Config, onSave: ((Config) -> Bool)? = nil, scrolls: Bool = true, initialSelected: String? = nil) {
        self.config = config
        self.onSave = onSave
        self.scrolls = scrolls
        _selectedKey = State(initialValue: initialSelected)
    }

    var body: some View {
        Group {
            if scrolls {
                // The editor is DOCKED below the scroll (not appended after the long list), so
                // selecting a row always shows its editor in the viewport instead of a screen below.
                VStack(spacing: 0) {
                    ScrollView { pageBody }
                    if selectedKey != nil, onSave != nil {
                        Divider()
                        editorPanel.background(.bar)
                    }
                }
            } else {
                pageBody   // snapshot mode (onSave == nil → no editor anyway)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var pageBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            head
            hub
            layerBar
            legend
            stage
            foot
        }
        .padding(.bottom, 8)
    }

    /// Scope-of-editing selector: base bindings, or "what a layer does in this app". Only shown once
    /// at least one `.layer` binding exists. Combined with the app hub above, this is the layer × app
    /// grid: pick an app, pick a layer, edit each input.
    @ViewBuilder private var layerBar: some View {
        if !layerNames.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 11)).foregroundStyle(editLayer == nil ? .secondary : Color.accentColor)
                Text(L("Editing")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Picker("", selection: $editLayer) {
                    Text(layerTitle("BASE")).tag(String?.none)
                    ForEach(layerNames, id: \.self) { id in
                        Text(layerTitle(id)).tag(String?.some(id))
                    }
                }
                .labelsHidden().fixedSize()
                Text(editLayer == nil
                     ? L("for %@", modeTitle)
                     : L("→ what %@ does in %@", layerTitle(editLayer!), modeTitle))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 26).padding(.vertical, 5)
            .background(editLayer == nil ? Color.clear : Color.accentColor.opacity(0.06))
        }
    }

    // MARK: - Head

    private var head: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L("LAYOUT"))
                .font(.system(size: 11, weight: .heavy)).tracking(1.4)
                .foregroundStyle(.secondary)
            Text(L("What every button does"))
                .font(.system(size: 22, weight: .bold))
            Text(L("Pick an app from the hub. Anything not set for that app falls back to Global, then to the remote's native behavior."))
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 26).padding(.top, 20).padding(.bottom, 4)
    }

    // MARK: - Hub (one chip per mode)

    private var hub: some View {
        let apps = config.appsByMode
        let def = config.defaultModeName
        let modes = config.appProfileModeNames.sorted { a, b in
            if a == def || b == def { return a == def && b != def }
            return chipTitle(a, apps: apps, isDefault: false) < chipTitle(b, apps: apps, isDefault: false)
        }
        let chips = HStack(spacing: 8) {
            ForEach(modes, id: \.self) { m in
                chip(mode: m,
                     title: chipTitle(m, apps: apps, isDefault: m == def),
                     icon: chipIcon(m, apps: apps, isDefault: m == def),
                     count: config.modes[m]?.bindings.count ?? 0)
                    .help(apps[m]?.joined(separator: "\n") ?? m)
                    .id(m)
            }
        }.fixedSize()
        return HStack(spacing: 8) {
            Text(L("APP"))
                .font(.system(size: 11, weight: .heavy)).tracking(1)
                .foregroundStyle(.secondary)
            if scrolls {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        chips.padding(.vertical, 6)
                    }
                    .onChange(of: mode) { proxy.scrollTo($0) }
                    .onChange(of: showAdd) { open in
                        if !open { proxy.scrollTo(mode) }
                    }
                }
            } else {
                chips
            }
            addChip
        }
        .padding(.horizontal, 26).padding(.top, 14).padding(.bottom, 6)
    }

    private func chip(mode m: String, title: String, icon: String, count: Int) -> some View {
        let on = m == mode
        return Button {
            selectedMode = m
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(on ? Color.white.opacity(0.22) : Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(on ? Color.clear : Color.secondary.opacity(0.25), lineWidth: 1))
                Text(title).font(.system(size: 13, weight: .medium))
                Text("\(count)").font(.system(size: 11, weight: .semibold))
                    .monospacedDigit().opacity(0.65)
            }
            .padding(.leading, 9).padding(.trailing, 13).padding(.vertical, 7)
            .foregroundStyle(on ? Color.white : Color.primary)
            .background(RoundedRectangle(cornerRadius: 11)
                .fill(on ? Color.accentColor : Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 11)
                .stroke(on ? Color.clear : Color.secondary.opacity(0.22), lineWidth: 1))
            .shadow(color: on ? Color.accentColor.opacity(0.3) : .clear, radius: 5, y: 2)
        }
        .buttonStyle(.plain)
    }

    private var addChip: some View {
        Button {
            addName = ""; addLayerTitle = ""; addLayerColor = ""; addLayerIcon = ""
            addBundleID = ""; addTargetMode = nil; appPickerError = false
            addIsLayer = false; showAdd = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 12))
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25), lineWidth: 1))
                Text(L("Add…")).font(.system(size: 13))
            }
            .padding(.leading, 9).padding(.trailing, 13).padding(.vertical, 7)
            .foregroundStyle(.secondary)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.secondary.opacity(0.22), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(onSave == nil)
        .sheet(isPresented: $showAdd) { addSheet }
    }

    private var addSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $addIsLayer) {
                Text(L("App profile")).tag(false)
                Text(L("Layer")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if addIsLayer {
                TextField(L("Internal id (e.g. L3)"), text: $addName).textFieldStyle(.roundedBorder)
                TextField(L("Display name (e.g. Editing)"), text: $addLayerTitle).textFieldStyle(.roundedBorder)
                TextField(L("Colour (e.g. orange or #FF9500)"), text: $addLayerColor)
                    .textFieldStyle(.roundedBorder)
                TextField(L("SF Symbol (e.g. square.stack.3d.up.fill)"),
                          text: $addLayerIcon)
                    .textFieldStyle(.roundedBorder)
                Text(L("Added to the end of settings.layers and inherited from Global. %d/10 layers used.", config.settings.layers.count))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 6) {
                    TextField(L("App bundle id (e.g. com.apple.Notes)"), text: Binding(
                        get: { addBundleID },
                        set: { addBundleID = $0; appPickerError = false }
                    )).textFieldStyle(.roundedBorder)
                    Button(L("Choose app…")) { chooseApp() }
                        .help(L("Choose an app — its bundle id is filled in automatically"))
                }
                if appPickerError {
                    Text(L("This app has no bundle identifier. Choose another app."))
                        .font(.caption).foregroundStyle(.red)
                }
                Picker(L("Shortcuts"), selection: $addTargetMode) {
                    Text(L("Independent profile")).tag(String?.none)
                    Divider()
                    ForEach(config.appProfileModeNames, id: \.self) { m in
                        let name = chipTitle(m, apps: config.appsByMode, isDefault: m == config.defaultModeName)
                        Text(L("Share with %@", name)).tag(String?.some(m))
                    }
                }
                Text(addTargetMode == nil
                     ? L("Edits apply only to this app. New profiles inherit Global shortcuts.")
                     : L("Edits apply to every app using this profile."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { showAdd = false }
                    .keyboardShortcut(.cancelAction)
                Button(addButtonTitle) { createAdd() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreateAdd)
            }
        }
        .padding(20).frame(width: 420)
    }

    private var appEdit: (config: Config, mode: String)? {
        config.addingAppProfile(bundleID: addBundleID, sharing: addTargetMode)
    }

    private var addButtonTitle: String {
        if addIsLayer { return L("Create") }
        if appEdit?.config == config { return L("Open profile") }
        return addTargetMode == nil ? L("Create") : L("Share profile")
    }

    /// Keep the sheet alive while the system picker has focus.
    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = L("Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty else {
            addBundleID = ""
            appPickerError = true
            return
        }
        addBundleID = id
        appPickerError = false
    }

    private func createAdd() {
        guard canCreateAdd, let onSave = onSave else { return }
        if addIsLayer {
            let name = addName.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = addLayerTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let color = addLayerColor.trimmingCharacters(in: .whitespacesAndNewlines)
            let icon = addLayerIcon.trimmingCharacters(in: .whitespacesAndNewlines)
            let next = config.addLayer(id: name,
                                       name: title.isEmpty ? nil : title,
                                       color: color.isEmpty ? nil : color,
                                       icon: icon.isEmpty ? nil : icon,
                                       inherits: config.defaultModeName)
            guard onSave(next) else { return }
            selectedMode = config.defaultModeName
            editLayer = name
        } else {
            guard let edit = appEdit, edit.config == config || onSave(edit.config) else { return }
            selectedMode = edit.mode
            editLayer = nil
        }
        selectedKey = nil
        showAdd = false
    }

    private var canCreateAdd: Bool {
        if !addIsLayer { return appEdit != nil }
        let name = addName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != "BASE", config.settings.layers.count < 10,
              name != config.settings.defaultMode, !config.appProfiles.values.contains(name) else { return false }
        return !config.settings.layers.contains {
            $0.id.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    // MARK: - Legend

    private var legend: some View {
        HStack(spacing: 16) {
            legendItem(.accentColor, L("Custom in this app"))
            legendItem(.secondary, L("Global / Inherited"))
            legendItem(Color.secondary.opacity(0.55), L("System / native"))
        }
        .font(.system(size: 11.5)).foregroundStyle(.secondary)
        .padding(.horizontal, 26).padding(.vertical, 6)
    }

    private func legendItem(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text)
        }
    }

    // MARK: - Stage: remote + list

    private var stage: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(spacing: 13) {
                // The remote reflects the SELECTED input persistently (so it doesn't desync when
                // the mouse moves toward the editor); it follows hover only when nothing is
                // selected. `editBase` maps the selected row (e.g. ring.up.hold) to its element.
                RemoteView(highlightedKey: .constant(selectedKey != nil ? editBase : highlightedKey),
                           onSelect: onSave == nil ? nil : { key in
                    selectedKey = key       // click a remote button → open its editor row + keep it lit
                    highlightedKey = key
                })
                Text(L("Aluminum Siri Remote (3rd gen). Click an input to edit it."))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 200)
            }
            .padding(.horizontal, 8).padding(.top, 6)

            VStack(spacing: 16) {
                ForEach(Self.groups, id: \.name) { group in
                    groupCard(group)
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 8).padding(.bottom, 16)
    }

    private func groupCard(_ group: InputGroup) -> some View {
        VStack(spacing: 0) {
            Text(L(group.name).uppercased())
                .font(.system(size: 11, weight: .heavy)).tracking(1)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.secondary.opacity(0.06))
            ForEach(Array(group.rows.enumerated()), id: \.element.key) { idx, row in
                if idx > 0 { Divider() }
                mappingRow(row)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
    }

    private func mappingRow(_ row: InputRow) -> some View {
        let r = resolve(keyFor(row.key))
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(row.name)).font(.system(size: 13.5, weight: .medium))
                Text(row.key).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 150, alignment: .leading)
            Spacer(minLength: 8)
            Image(nsImage: r.image)
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .foregroundStyle(r.kind == .system ? Color.secondary : Color.primary)
            Text(r.label)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(r.kind == .system ? .secondary : .primary)
                .multilineTextAlignment(.trailing)
            tag(r)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .background(rowBackground(row))
        .onHover { hovering in
            if hovering { highlightedKey = row.hotspot }
            else if highlightedKey == row.hotspot { highlightedKey = nil }
        }
        .onTapGesture {
            guard onSave != nil else { return }
            selectedKey = (selectedKey == row.key) ? nil : row.key
            highlightedKey = row.hotspot
        }
    }

    private func rowBackground(_ row: InputRow) -> Color {
        if selectedKey == row.key { return Color.accentColor.opacity(0.16) }
        if highlightedKey == row.hotspot { return Color.accentColor.opacity(0.07) }
        return Color.clear
    }

    private func tag(_ r: Resolved) -> some View {
        let dark = scheme == .dark
        // Readable text (clears WCAG AA ~4.5:1 on the light pill): darken the accent toward black in
        // light mode / lighten toward white in dark mode; use near-primary greys for the rest.
        let accentText = Color(nsColor: NSColor.controlAccentColor
            .blended(withFraction: dark ? 0.5 : 0.5, of: dark ? .white : .black) ?? .controlAccentColor)
        let (bg, fg): (Color, Color)
        switch r.kind {
        case .custom:    bg = Color.accentColor.opacity(dark ? 0.30 : 0.18); fg = accentText
        case .inherited: bg = Color.secondary.opacity(dark ? 0.30 : 0.20);  fg = .primary.opacity(0.85)
        case .system:    bg = Color.secondary.opacity(dark ? 0.22 : 0.14);  fg = .primary.opacity(0.62)
        }
        return Text(r.tag)
            .font(.system(size: 10.5, weight: .bold)).tracking(0.3)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(bg))
            .foregroundStyle(fg)
    }

    // MARK: - Foot

    private var foot: some View {
        Text(L("Click any input to edit its Tap / Double-tap / Hold actions — changes auto-save to config.jsonc and apply live."))
            .font(.system(size: 11.5)).foregroundStyle(.secondary)
            .padding(.horizontal, 26).padding(.top, 6).padding(.bottom, 18)
    }

    // MARK: - Resolution

    private enum Kind { case custom, inherited, system }
    private struct Resolved {
        let label: String
        let image: NSImage
        let kind: Kind
        let tag: String
    }

    private func resolve(_ key: String) -> Resolved {
        if let res = config.resolveBinding(key, in: mode) {
            let presentation = MappingEngine(config: config).resolvePresentation(key, in: mode)
            let visual = ActionVisual.resolve(res.action, presentation)
            let image = visual.image ?? Self.fallbackIcon("command")
            if res.sourceMode == mode {
                return Resolved(label: visual.label, image: image,
                                kind: .custom, tag: L("Custom"))
            }
            let tag = res.sourceMode == config.defaultModeName ? L("Global") : L("Inherited")
            return Resolved(label: visual.label, image: image,
                            kind: .inherited, tag: tag)
        }
        return Resolved(label: Self.nativeLabel(key), image: Self.nativeIcon(key),
                        kind: .system, tag: L("System"))
    }

    private static func nativeIcon(_ key: String) -> NSImage {
        let bare = key.split(separator: ".").suffix(2).joined(separator: ".")
        let name: String
        if key.contains("ring.up") || key.hasSuffix("swipe.up") { name = "arrow.up" }
        else if key.contains("ring.down") || key.hasSuffix("swipe.down") { name = "arrow.down" }
        else if key.contains("ring.left") || key.hasSuffix("swipe.left") { name = "arrow.left" }
        else if key.contains("ring.right") || key.hasSuffix("swipe.right") { name = "arrow.right" }
        else {
            switch bare {
            case "button.siri": name = "mic.fill"
            case "button.power": name = "power"
            case "button.playPause": name = "playpause.fill"
            case "button.volumeUp": name = "speaker.plus.fill"
            case "button.volumeDown": name = "speaker.minus.fill"
            case "button.mute": name = "speaker.slash.fill"
            case "button.tv": name = "tv.fill"
            case "button.menu": name = "chevron.backward"
            case "select", "button.select": name = "cursorarrow.click"
            case "touch": name = "hand.draw.fill"
            case "tap.two": name = "cursorarrow.click.2"
            default: name = "command"
            }
        }
        return fallbackIcon(name)
    }

    private static func fallbackIcon(_ requested: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        return (NSImage(systemSymbolName: requested, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "command", accessibilityDescription: nil)
                ?? NSImage(size: NSSize(width: 16, height: 16)))
            .withSymbolConfiguration(configuration) ?? NSImage(size: NSSize(width: 16, height: 16))
    }

    // MARK: - Static tables

    private struct InputRow {
        let key: String
        let name: String
        /// `.hold` variants light the base ring element (ring.up.hold → ring.up).
        var hotspot: String { key.hasSuffix(".hold") ? String(key.dropLast(5)) : key }
    }
    private struct InputGroup { let name: String; let rows: [InputRow] }

    private static let groups: [InputGroup] = [
        InputGroup(name: "Clickpad", rows: [
            InputRow(key: "ring.up",      name: "Ring ↑"),
            InputRow(key: "ring.up.hold", name: "Ring ↑ · hold"),
            InputRow(key: "ring.down",    name: "Ring ↓"),
            InputRow(key: "ring.left",    name: "Ring ←"),
            InputRow(key: "ring.right",   name: "Ring →"),
            InputRow(key: "select",       name: "Center click"),
            InputRow(key: "touch",        name: "Touch surface"),
        ]),
        InputGroup(name: "Buttons", rows: [
            InputRow(key: "button.siri",       name: "Siri / voice"),
            InputRow(key: "button.playPause",  name: "Play / Pause"),
            InputRow(key: "button.mute",       name: "Mute"),
            InputRow(key: "button.volumeUp",   name: "Volume +"),
            InputRow(key: "button.volumeDown", name: "Volume −"),
            InputRow(key: "button.tv",         name: "TV"),
            // The physical Back button (‹) reports HID usage 0x86 → config key `button.menu`.
            InputRow(key: "button.menu",       name: "Back"),
            InputRow(key: "button.power",      name: "Power"),
        ]),
        InputGroup(name: "Gestures", rows: [
            InputRow(key: "swipe.up",    name: "Swipe ↑"),
            InputRow(key: "swipe.down",  name: "Swipe ↓"),
            InputRow(key: "swipe.left",  name: "Swipe ←"),
            InputRow(key: "swipe.right", name: "Swipe →"),
            InputRow(key: "tap.two",     name: "Two-finger tap"),
        ]),
    ]

    /// The remote's native behavior text for an unbound key.
    private static func nativeLabel(_ key: String) -> String {
        switch key {
        case "select":            return L("Click")
        case "touch":             return L("Move · Scroll · Swipe")
        case "button.siri":       return L("Siri")
        case "button.playPause":  return L("Play / Pause")
        case "button.mute":       return L("Mute")
        case "button.volumeUp":   return L("Volume +")
        case "button.volumeDown": return L("Volume −")
        case "button.tv":         return L("Control Center")
        case "button.menu":       return L("Back")
        case "button.power":      return L("Sleep / Wake")
        default:                  return "—"   // ring directions (incl. .hold), swipes, tap.two
        }
    }

    // MARK: - Chip labels

    private func chipTitle(_ m: String, apps: [String: [String]], isDefault: Bool) -> String {
        if isDefault { return L("Global") }
        if let ids = apps[m], let first = ids.first {
            return Self.friendlyApp(first) + (ids.count > 1 ? " +\(ids.count - 1)" : "")
        }
        return m.prefix(1).uppercased() + m.dropFirst()
    }

    private func chipIcon(_ m: String, apps: [String: [String]], isDefault: Bool) -> String {
        if isDefault { return "globe" }
        if let first = apps[m]?.first { return Self.appIcon(first) }
        return "app.dashed"
    }

    private static func friendlyApp(_ id: String) -> String {
        let known: [String: String] = [
            "com.apple.Music": "Apple Music",
            "com.apple.Safari": "Safari",
            "com.apple.TV": "Apple TV",
            "com.apple.finder": "Finder",
            "com.apple.mail": "Mail",
            "com.microsoft.VSCode": "VS Code",
            "com.google.Chrome": "Chrome",
            "com.apple.iWork.Keynote": "Keynote",
            "com.apple.Preview": "Preview",
            "com.apple.systempreferences": "System Settings",
        ]
        if let n = known[id] { return n }
        let last = id.split(separator: ".").last.map(String.init) ?? id
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    private static func appIcon(_ id: String) -> String {
        switch id {
        case "com.apple.Music":       return "music.note"
        case "com.apple.Safari":      return "safari"
        case "com.apple.TV":          return "tv"
        case "com.microsoft.VSCode":  return "chevron.left.forwardslash.chevron.right"
        case "com.google.Chrome":     return "globe"
        case "com.apple.finder":      return "folder"
        case "com.apple.mail":        return "envelope"
        default:                      return "app.dashed"
        }
    }

    // MARK: - Editor panel (edit the selected input's slots, per mode)

    /// Base input key for the editor: strip a `.hold*`/`.double` suffix so selecting any row of an
    /// input shows ALL its slots.
    private var editBase: String {
        guard let k = selectedKey else { return "" }
        for suffix in [".hold3", ".hold2", ".hold", ".double", ".triple"] where k.hasSuffix(suffix) {
            return String(k.dropLast(suffix.count))
        }
        return k
    }

    private var sortedModeNames: [String] { config.modes.keys.sorted() }

    private struct Slot { let slotKey: String; let label: String }
    private func slots(for base: String) -> [Slot] {
        if base.hasPrefix("ring.") || base.hasPrefix("button.") {
            return [
                Slot(slotKey: base,             label: L("Tap")),
                Slot(slotKey: base + ".double", label: L("Double-tap")),
                // Binding this delays THIS key's double-tap by one doubleTapWindow — the double can
                // no longer fire on its own press, because a third tap may still be coming. Nothing
                // else is affected, and the plain tap is never delayed by either.
                Slot(slotKey: base + ".triple", label: L("Triple-tap")),
                Slot(slotKey: base + ".hold",   label: L("Hold")),
                Slot(slotKey: base + ".hold2",  label: L("Hold ··")),
                Slot(slotKey: base + ".hold3",  label: L("Hold ···")),
            ]
        }
        // Swipes / two-finger tap are one-shot gesture events — a single action, no hold/double.
        if base.hasPrefix("swipe.") || base == "tap.two" {
            return [Slot(slotKey: base, label: L("Action"))]
        }
        return []
    }

    private func saveSlot(_ slotKey: String, _ action: Action?) {
        _ = onSave?(config.setBinding(keyFor(slotKey), to: action, inMode: mode))
    }

    static func inputName(_ key: String) -> String {
        for g in groups { for r in g.rows where r.key == key { return r.name } }
        switch key {
        case "ring.up": return "Ring ↑"; case "ring.down": return "Ring ↓"
        case "ring.left": return "Ring ←"; case "ring.right": return "Ring →"
        default: return key
        }
    }

    private var editorPanel: some View {
        let base = editBase
        let theSlots = slots(for: base)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(L("EDIT")).font(.system(size: 11, weight: .heavy)).tracking(1).foregroundStyle(.secondary)
                Text(L(Self.inputName(base))).font(.system(size: 13, weight: .semibold))
                if let layer = editLayer {
                    Text(L("· layer %@", layer)).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Text(L("in %@", modeTitle))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Button { selectedKey = nil } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(Color.secondary.opacity(0.06))

            if theSlots.isEmpty {
                Text(L("This input is handled natively and isn't remappable here."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(16)
            } else {
                ForEach(Array(theSlots.enumerated()), id: \.element.slotKey) { idx, slot in
                    if idx > 0 { Divider() }
                    HStack(spacing: 12) {
                        Text(slot.label).font(.system(size: 13, weight: .medium))
                            .frame(width: 92, alignment: .leading)
                        ActionSlotEditor(
                            action: config.modes[mode]?.bindings[keyFor(slot.slotKey)],
                            modeNames: sortedModeNames,
                            onChange: { saveSlot(slot.slotKey, $0) }
                        )
                        .id("\(mode)/\(editLayer ?? "-")/\(slot.slotKey)")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 9)
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor.opacity(0.4), lineWidth: 1))
        .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 10)
    }
}

/// Per-slot action editor: pick an action type + its params; commits via `onChange`.
private struct ActionSlotEditor: View {
    let action: Action?
    let modeNames: [String]
    let onChange: (Action?) -> Void

    enum Kind: String, CaseIterable, Identifiable {
        case none = "None", keystroke = "Keystroke", pushToTalk = "Push to talk",
             media = "Media", mouse = "Mouse",
             launchApp = "Launch app", openURL = "Open URL", shell = "Shell",
             applescript = "AppleScript", space = "Switch space", brightness = "Brightness",
             brightnessStep = "Brightness step",
             layer = "Layer", layerCycle = "Layer cycle", mode = "Mode", repeatKey = "Repeat key",
             fullscreen = "Full screen", minimize = "Minimise", chatGPTDictation = "ChatGPT Dictation",
             closeWindow = "Close window", appWheel = "App wheel"
        var id: String { rawValue }
    }

    @State private var kind: Kind = .none
    @State private var text: String = ""
    @State private var pick: String = ""
    @State private var value: Double = 0
    // Preserved so editing one field of a multi-field action doesn't reset the others (#8):
    @State private var repDelay: Double = 0.3       // repeatKey timing, kept from the loaded action
    @State private var repInterval: Double = 0.045
    @State private var altLaunch: String = ""       // the launch field NOT being edited (url ↔ app)
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            // Computed binding: `set` runs only on a USER pick, so `load()` (which sets @State
            // directly) never triggers a save → no reload loop. On a type change we RESET the params
            // so a leftover value from the old type can't be written as the new type (e.g. keystroke
            // "up" → shell "up", which would then EXECUTE `up`).
            Picker("", selection: Binding(get: { kind }, set: { newKind in
                kind = newKind
                resetParamsForKind()
                // Persist immediately only for kinds that are already complete (None = remove, or a
                // picker/brightness default). Text kinds start EMPTY — committing now would write a
                // destructive removal; wait for the user to type (commit on submit / focus-loss).
                if newKind == .none || build() != nil { commit() }
            })) {
                Text(L(Kind.none.rawValue)).tag(Kind.none)
                Section(L("Keys & media")) {
                    Text(L(Kind.keystroke.rawValue)).tag(Kind.keystroke)
                    Text(L(Kind.pushToTalk.rawValue)).tag(Kind.pushToTalk)
                    Text(L(Kind.chatGPTDictation.rawValue)).tag(Kind.chatGPTDictation)
                    Text(L(Kind.repeatKey.rawValue)).tag(Kind.repeatKey)
                    Text(L(Kind.media.rawValue)).tag(Kind.media)
                    Text(L(Kind.mouse.rawValue)).tag(Kind.mouse)
                    Text(L(Kind.brightness.rawValue)).tag(Kind.brightness)
                    Text(L(Kind.brightnessStep.rawValue)).tag(Kind.brightnessStep)
                }
                Section(L("Apps & web")) {
                    Text(L(Kind.launchApp.rawValue)).tag(Kind.launchApp)
                    Text(L(Kind.openURL.rawValue)).tag(Kind.openURL)
                }
                Section(L("Scripting")) {
                    Text(L(Kind.shell.rawValue)).tag(Kind.shell)
                    Text(L(Kind.applescript.rawValue)).tag(Kind.applescript)
                }
                Section(L("Modes & layers")) {
                    Text(L(Kind.mode.rawValue)).tag(Kind.mode)
                    Text(L(Kind.layer.rawValue)).tag(Kind.layer)
                    Text(L(Kind.layerCycle.rawValue)).tag(Kind.layerCycle)
                    Text(L(Kind.space.rawValue)).tag(Kind.space)
                }
            }
            .labelsHidden().frame(width: 128)
            param
        }
        .onAppear(perform: load)
        // Commit text fields when focus LEAVES (not only on Enter) — otherwise typing a value then
        // clicking another row (which changes this editor's `.id` and discards its @State) loses it.
        .onChange(of: focused) { isFocused in if !isFocused { commit() } }
    }

    @ViewBuilder private var param: some View {
        switch kind {
        case .none:
            Text(L("does nothing")).foregroundStyle(.secondary).font(.system(size: 12))
        case .fullscreen:
            Text(L("toggles the frontmost window")).foregroundStyle(.secondary).font(.system(size: 12))
        case .minimize:
            Text(L("minimises the frontmost window")).foregroundStyle(.secondary).font(.system(size: 12))
        case .closeWindow:
            Text(L("presses the window's red close button")).foregroundStyle(.secondary).font(.system(size: 12))
        case .appWheel:
            Text(L("opens the radial launcher (settings.appWheel)")).foregroundStyle(.secondary).font(.system(size: 12))
        case .keystroke, .repeatKey:
            ShortcutRecorderField(value: text, onCommit: commitShortcut)
        case .pushToTalk:
            HStack(spacing: 8) {
                ShortcutRecorderField(value: text, onCommit: commitShortcut)
                Text(L("fires on press AND on release"))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        case .chatGPTDictation:
            Text(L("Hold to start ChatGPT dictation; release to stop. Uses the Siri tap shortcut.")).foregroundStyle(.secondary).font(.system(size: 11))
        case .shell:
            TextField(L("shell command"), text: $text).textFieldStyle(.roundedBorder).frame(width: 240)
                .focused($focused).onSubmit(commit)
        case .applescript:
            TextField(L("AppleScript source"), text: $text).textFieldStyle(.roundedBorder).frame(width: 240)
                .focused($focused).onSubmit(commit)
        case .launchApp:
            TextField(L("App name (e.g. Safari)"), text: $text).textFieldStyle(.roundedBorder).frame(width: 200)
                .focused($focused).onSubmit(commit)
        case .openURL:
            TextField("https://…", text: $text).textFieldStyle(.roundedBorder).frame(width: 220)
                .focused($focused).onSubmit(commit)
        case .media:  enumPicker(["playpause","next","previous","volup","voldown","mute"])
        case .mouse:  enumPicker(["click","rightclick","scroll","move"])
        case .space:  enumPicker(["left","right"])
        case .mode:   enumPicker(modeNames.isEmpty ? ["global"] : modeNames)
        case .layer:
            HStack(spacing: 8) {
                enumPicker(modeNames.isEmpty ? ["global"] : modeNames)
                Text(L("tap = toggle · hold = momentary"))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        case .layerCycle:
            Text(L("cycles settings.layers in order"))
                .font(.system(size: 10)).foregroundStyle(.secondary)
        case .brightness:
            HStack(spacing: 6) {
                // Commit only when the drag ends (onEditingChanged → false), not on every tick —
                // each commit is a file write + engine reload.
                Slider(value: $value, in: 0...1, onEditingChanged: { editing in if !editing { commit() } })
                    .frame(width: 130)
                Text("\(Int(value*100))%").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            }
        case .brightnessStep:
            enumPicker(["down", "up"])
        }
    }

    private func enumPicker(_ options: [String]) -> some View {
        Picker("", selection: Binding(get: { pick }, set: { pick = $0; commit() })) {
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden().frame(width: 130)
    }

    private func load() {
        guard let a = action else { kind = .none; return }
        switch a {
        case .keystroke(let k):       kind = .keystroke; text = k
        case .pushToTalk(let k):      kind = .pushToTalk; text = k
        case .chatGPTDictation:      kind = .chatGPTDictation
        case .media(let k):           kind = .media; pick = k
        case .mouse(let op):          kind = .mouse; pick = op
        case .launch(let app, let url):
            if let app = app { kind = .launchApp; text = app; altLaunch = url ?? "" }
            else { kind = .openURL; text = url ?? ""; altLaunch = "" }
        case .shell(let c):           kind = .shell; text = c
        case .applescript(let s):     kind = .applescript; text = s
        case .mode(let to):           kind = .mode; pick = to
        case .layer(let n):           kind = .layer; pick = n
        case .layerCycle:             kind = .layerCycle
        case .space(let d):           kind = .space; pick = d < 0 ? "left" : "right"
        case .fullscreen:             kind = .fullscreen
        case .minimize:               kind = .minimize
        case .closeWindow:            kind = .closeWindow
        case .appWheel:               kind = .appWheel
        case .repeatKey(let k, let d, let i): kind = .repeatKey; text = k; repDelay = d; repInterval = i
        case .brightness(let v):      kind = .brightness; value = v
        case .brightnessStep(let d):  kind = .brightnessStep; pick = d < 0 ? "down" : "up"
        }
    }

    /// On a type change, clear params so a leftover value from the previous type is never written as
    /// the new type; seed sensible defaults for the picker-based types.
    private func resetParamsForKind() {
        text = ""; altLaunch = ""; repDelay = 0.3; repInterval = 0.045; value = 0
        switch kind {
        case .media:        pick = "playpause"
        case .mouse:        pick = "click"
        case .space:        pick = "left"
        case .brightnessStep: pick = "up"
        case .layer, .mode: pick = modeNames.first ?? "global"
        default:            pick = ""
        }
    }

    private func commit() { onChange(build()) }

    /// Recorder commits are already normalized by ShortcutCodec. Build directly from the captured
    /// value instead of waiting for a SwiftUI @State render pass, otherwise a fast recording could
    /// save the previous text even though the field visibly showed the new chord.
    private func commitShortcut(_ shortcut: String) {
        text = shortcut
        switch kind {
        case .keystroke:
            onChange(shortcut.isEmpty ? nil : .keystroke(keys: shortcut))
        case .pushToTalk:
            onChange(shortcut.isEmpty ? nil : .pushToTalk(keys: shortcut))
        case .repeatKey:
            onChange(shortcut.isEmpty
                     ? nil
                     : .repeatKey(keys: shortcut, delay: repDelay, interval: repInterval))
        default:
            break
        }
    }

    private func build() -> Action? {
        switch kind {
        case .none:        return nil
        case .keystroke:   return text.isEmpty ? nil : .keystroke(keys: text)
        case .pushToTalk:  return text.isEmpty ? nil : .pushToTalk(keys: text)
        case .chatGPTDictation: return .chatGPTDictation
        case .repeatKey:   return text.isEmpty ? nil : .repeatKey(keys: text, delay: repDelay, interval: repInterval)
        case .media:       return .media(key: pick.isEmpty ? "playpause" : pick)
        case .mouse:       return .mouse(op: pick.isEmpty ? "click" : pick)
        case .launchApp:   return text.isEmpty ? nil : .launch(app: text, url: altLaunch.isEmpty ? nil : altLaunch)
        case .openURL:     return text.isEmpty ? nil : .launch(app: altLaunch.isEmpty ? nil : altLaunch, url: text)
        case .shell:       return text.isEmpty ? nil : .shell(command: text)
        case .applescript: return text.isEmpty ? nil : .applescript(script: text)
        case .space:       return .space(direction: pick == "left" ? -1 : 1)
        case .fullscreen:  return .fullscreen
        case .minimize:    return .minimize
        case .closeWindow: return .closeWindow
        case .appWheel:    return .appWheel
        case .layer:       return pick.isEmpty ? nil : .layer(pick)
        case .layerCycle:  return .layerCycle
        case .mode:        return pick.isEmpty ? nil : .mode(to: pick)
        case .brightness:  return .brightness(value)
        case .brightnessStep: return .brightnessStep(direction: pick == "down" ? -1 : 1)
        }
    }
}

/// Headless renderer for the Layout tab — used by `HyperVibe --snapshot-layout <path>` so the UI
/// can be captured without a visible window or any UI-scripting permissions. macOS 13+ ImageRenderer.
@MainActor
enum LayoutSnapshot {
    static func renderAndExit(to path: String) {
        let config = ConfigStore.loadConfig()
        let renderer = ImageRenderer(
            content: LayoutView(config: config, scrolls: false)   // read-only render (Pickers don't draw offscreen)
                .frame(width: 900)
                .background(Color(nsColor: .windowBackgroundColor))
        )
        renderer.scale = 2.0
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write(Data("snapshot: render failed\n".utf8))
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("📸 wrote layout snapshot → \(path)")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("snapshot: write failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
