import SwiftUI

/// The still editor window: the styled preview to draw marks on, and the controls beside it.
public struct StillEditorView: View {
    @Bindable var model: StillEditorModel
    @FocusState private var field: MarkField?

    /// The selected mark's fields, which take typing.
    enum MarkField: Hashable {
        case text
        case note
    }

    /// Command-C and Command-Z belong to a field while one is being typed in, so they copy and undo words there.
    private func unlessTyping(_ key: KeyEquivalent) -> KeyboardShortcut? {
        field == nil ? KeyboardShortcut(key, modifiers: .command) : nil
    }

    public init(model: StillEditorModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 0) {
            preview
                .frame(minWidth: 480, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
                .padding(20)
            Divider()
            controls
                .frame(width: 300)
        }
        .frame(minWidth: 820, minHeight: 560)
        .onDeleteCommand { model.deleteSelected() }
        .alert("Lucid", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.dismissFailure() } }))
        {
            Button("OK") { model.dismissFailure() }
        } message: {
            Text(model.failure ?? "")
        }
    }

    private var preview: some View {
        GeometryReader { geometry in
            if let still = model.rendered {
                let canvas = CGSize(width: still.layout.canvas.width, height: still.layout.canvas.height)
                let fit = min(geometry.size.width / canvas.width, geometry.size.height / canvas.height)
                let size = CGSize(width: canvas.width * fit, height: canvas.height * fit)
                ZStack(alignment: .topLeading) {
                    Image(decorative: still.image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .background {
                            if model.style.background == .transparent { Checkerboard() }
                        }
                        .accessibilityElement()
                        .accessibilityLabel(
                            "Styled preview, \(still.layout.canvas.description) pixels, \(model.marks.count) marks"
                        )
                        .accessibilityIdentifier("editor-preview")
                    MarksOverlay(model: model, viewScale: fit)
                }
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .gesture(drawing(viewScale: fit))
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            } else if model.canRender {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "Cannot Open Screenshot", systemImage: "photo.badge.exclamationmark",
                    description: Text(model.item.url.lastPathComponent)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Drags and clicks on the preview, turned into screenshot points.
    private func drawing(viewScale: CGFloat) -> some Gesture {
        let point = { (location: CGPoint) in
            model.normalized(forCanvas: CGPoint(x: location.x / viewScale, y: location.y / viewScale))
        }
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard let current = point(value.location) else { return }
                if !model.isDragging, let start = point(value.startLocation) { model.beginDrag(at: start) }
                model.continueDrag(to: current)
            }
            .onEnded { value in
                guard let end = point(value.location) else { return }
                model.endDrag(at: end)
            }
    }

    private var controls: some View {
        Form {
            marksSection
            if let mark = model.selectedMark { selectionSection(mark) }
            Section("Background") {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 8), count: 5), spacing: 8) {
                    ForEach(StillBackground.presets, id: \.self) { background in
                        BackgroundSwatch(background: background, selected: model.style.background == background) {
                            model.style.background = background
                        }
                    }
                }
                .padding(.vertical, 4)
                if model.style.background == .wallpaper, !model.hasWallpaper {
                    Text("No desktop picture to blur; using a gradient.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Canvas") {
                Picker("Size", selection: $model.style.aspect) {
                    ForEach(AspectPreset.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("aspect-picker")
                Toggle("Balance composition", isOn: $model.style.balance)
                    .help("Trims empty borders and centres the content with even margins.")
                    .accessibilityIdentifier("balance-toggle")
            }
            Section("Card") {
                LabeledContent("Corners") {
                    Slider(value: $model.style.cornerRadius, in: StillStyle.cornerRadiusRange)
                        .accessibilityIdentifier("corner-radius")
                }
                LabeledContent("Shadow") {
                    Slider(value: $model.style.shadow, in: StillStyle.shadowRange)
                        .accessibilityIdentifier("shadow")
                }
            }
            Section {
                if let still = model.rendered {
                    LabeledContent("Output", value: "\(still.layout.canvas.description) px")
                        .accessibilityIdentifier("output-size")
                }
                HStack {
                    Button("Copy") { Task { await model.copy() } }
                        .keyboardShortcut(unlessTyping("c"))
                        .accessibilityIdentifier("editor-copy")
                    Spacer()
                    Button("Export PNG") { Task { await model.export() } }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("editor-export")
                }
                .disabled(model.rendered == nil || !model.canMark)
                if let status = model.status {
                    Text(status).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("editor-status")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var marksSection: some View {
        Section("Marks") {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 8), count: 5), spacing: 8) {
                ForEach(MarkTool.allCases) { tool in
                    Button {
                        model.tool = tool
                    } label: {
                        Image(systemName: tool.systemImage)
                            .font(.system(size: 16))
                            .frame(width: 44, height: 36)
                            .background(
                                RoundedRectangle(cornerRadius: 8).fill(
                                    model.tool == tool ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8).strokeBorder(
                                    model.tool == tool ? Color.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(tool.title)
                    .accessibilityLabel(tool.title)
                    .accessibilityAddTraits(model.tool == tool ? .isSelected : [])
                    .accessibilityIdentifier("tool-\(tool.rawValue)")
                }
            }
            .padding(.vertical, 4)
            HStack(spacing: 8) {
                ForEach(Array(MarkPalette.colors.enumerated()), id: \.offset) { index, color in
                    Button {
                        model.choose(color)
                    } label: {
                        Circle()
                            .fill(Color(cgColor: color.cgColor))
                            .frame(width: 22, height: 22)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
                            .padding(3)
                            .overlay(
                                Circle().strokeBorder(model.color == color ? Color.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(MarkPalette.names[index])
                    .accessibilityLabel(MarkPalette.names[index])
                    .accessibilityAddTraits(model.color == color ? .isSelected : [])
                    .accessibilityIdentifier("color-\(MarkPalette.names[index].lowercased())")
                }
            }
            HStack {
                Text(model.marks.count == 1 ? "1 mark" : "\(model.marks.count) marks")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mark-count")
                Spacer()
                Button("Undo") { model.undo() }
                    .keyboardShortcut(unlessTyping("z"))
                    .disabled(!model.canUndo)
                    .accessibilityIdentifier("marks-undo")
            }
            if let problem = model.marksProblem {
                Text(problem).font(.caption).foregroundStyle(.red).accessibilityIdentifier("marks-problem")
            }
        }
        .disabled(!model.canMark)
    }

    private func selectionSection(_ mark: StillMark) -> some View {
        Section("Selected \(MarkTool.title(for: mark))") {
            if mark.kind == .text {
                TextField(
                    "Text",
                    text: Binding(
                        get: { mark.text ?? "" },
                        set: { text in
                            model.editSelected { if case .text(let box, _) = $0.shape { $0.shape = .text(box, text) } }
                        })
                )
                .focused($field, equals: .text)
                .accessibilityIdentifier("mark-text")
            }
            TextField(
                "Note (not drawn)",
                text: Binding(
                    get: { mark.note ?? "" },
                    set: { note in model.editSelected { $0.note = note.isEmpty ? nil : note } }), axis: .vertical
            )
            .lineLimit(1...3)
            .focused($field, equals: .note)
            .accessibilityIdentifier("mark-note")
            Button("Delete Mark", role: .destructive) { model.deleteSelected() }
                .accessibilityIdentifier("mark-delete")
        }
        .onAppear { if mark.kind == .text { field = .text } }
    }
}

struct BackgroundSwatch: View {
    let background: StillBackground
    let selected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            ZStack {
                switch background {
                case .gradient(let preset):
                    LinearGradient(
                        colors: [
                            Color(cgColor: preset.colors.start.cgColor), Color(cgColor: preset.colors.end.cgColor),
                        ], startPoint: .topLeading, endPoint: .bottomTrailing)
                case .solid(let color):
                    Color(cgColor: color.cgColor)
                case .wallpaper:
                    Color.gray.opacity(0.3).overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                case .transparent:
                    Checkerboard()
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8).strokeBorder(
                    selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 3 : 1))
        }
        .buttonStyle(.plain)
        // The selection outline marks the chosen background; a focus ring on the last one clicked would look like a second choice.
        .focusEffectDisabled()
        .help(background.title)
        .accessibilityLabel(background.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("background-\(background.key)")
    }
}

/// The usual grey squares that show where an image is transparent.
struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let square: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(white: 0.92))
            for row in 0..<Int((size.height / square).rounded(.up)) {
                for column in 0..<Int((size.width / square).rounded(.up)) where (row + column).isMultiple(of: 2) {
                    context.fill(
                        Path(
                            CGRect(x: CGFloat(column) * square, y: CGFloat(row) * square, width: square, height: square)
                        ), with: .color(white: 0.78))
                }
            }
        }
    }
}
