import SwiftUI
import UIKit

@main
struct RambleJourneyApp: App {
    @UIApplicationDelegateAdaptor(RecordingAppDelegate.self) private var appDelegate
    @StateObject private var library = RecordingLibrary.shared

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                .tint(RecordingAppearance.accent)
        }
    }
}

@MainActor
private final class RecordingAppDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        Task { await RecordingLibrary.shared.endRecordingActivityOnTermination() }
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sessions: Set<UISceneSession>) {
        guard application.applicationState == .background, application.openSessions.isSubset(of: sessions) else { return }
        Task { await RecordingLibrary.shared.stopRecording() }
    }
}

struct LibraryView: View {
    @EnvironmentObject private var library: RecordingLibrary
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var recordingToDelete: Recording?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("累计 AI 费用")
                                Text("按已返回的用量估算")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "chart.bar.xaxis")
                        }
                        Spacer()
                        Text(formattedSpend(micros: library.knownSpendMicros))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                    }
                }

                Section("录音") {
                    if library.recordings.isEmpty {
                        ContentUnavailableView("还没有录音", systemImage: "waveform", description: Text("录音可在锁屏后继续。"))
                    }
                    ForEach(library.recordings) { recording in
                        let status = recordingIndicator(for: recording)
                        NavigationLink {
                            RecordingView(id: recording.id)
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(status.color)
                                    .frame(width: 7, height: 7)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(recording.title).font(.headline).lineLimit(1)
                                    if let metadata = recordingMetadata(recording) {
                                        Text(metadata)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Text(durationLabel(recording.isCapturing ? library.elapsed : recording.duration))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                        .accessibilityValue(Text(status.label))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !recording.isCapturing {
                                Button(role: .destructive) { recordingToDelete = recording } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .refreshable { library.resumePending() }
            .navigationTitle("Ramble Journey")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("设置", systemImage: "slider.horizontal.3") { showSettings = true }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                capturePanel
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .background(.regularMaterial)
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .confirmationDialog("删除录音？", isPresented: Binding(
                get: { recordingToDelete != nil },
                set: { if !$0 { recordingToDelete = nil } }
            ), titleVisibility: .visible, presenting: recordingToDelete) { recording in
                Button("删除录音", role: .destructive) { library.deleteRecording(recording.id) }
            } message: { recording in
                Text("「\(recording.title)」的音频和文字稿将从这台手机移除。")
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            library.prefetchRecordingPlace()
            library.refreshRecordingActivity()
            library.resumePending()
        }
        .alert("Ramble Journey", isPresented: Binding(
            get: { library.error != nil },
            set: { if !$0 { library.error = nil } }
        )) {
            Button("好", role: .cancel) { library.error = nil }
        } message: {
            Text(library.error ?? "")
        }
    }

    private func recordingMetadata(_ recording: Recording) -> String? {
        if let place = recording.place, recording.title != place.name { return place.name }
        let timestamp = recording.createdAt.formatted(date: .abbreviated, time: .shortened)
        return recording.title == timestamp ? nil : timestamp
    }

    private func recordingIndicator(for recording: Recording) -> (color: Color, label: String) {
        let neutral = Color.secondary.opacity(0.55)
        if recording.isCapturing { return (neutral, library.isRecordingPaused ? "录音已暂停" : "录音中") }

        switch recording.latest?.status {
        case .ready: return (.green, "文稿已就绪")
        case .failed, .uploadFailed: return (.red, "处理失败")
        default: return (neutral, recording.latest?.status.label ?? "已保存在手机")
        }
    }

    private var capturePanel: some View {
        Group {
            if let recordingID = library.capturing {
                ActiveRecordingPanel(id: recordingID)
            } else {
                Button {
                    Task { await library.startRecording() }
                } label: {
                    Label("开始录音", systemImage: "mic.fill")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(RecordingAppearance.accent, in: .rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 8)
    }
}

private struct ActiveRecordingPanel: View {
    @EnvironmentObject private var library: RecordingLibrary
    @State private var confirmDiscard = false
    let id: UUID

    var body: some View {
        let paused = library.isRecordingPaused
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    RecordingStatusLabel(isPaused: paused).font(.subheadline.weight(.semibold))
                    if !paused, !library.inputName.isEmpty {
                        Text(library.inputName)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Text(durationLabel(library.elapsed))
                    .font(.system(.title2, design: .monospaced, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            LevelBars(levels: library.levels)
                .frame(height: 48)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.white.opacity(0.055), in: .rect(cornerRadius: 12))
            HStack(spacing: 10) {
                Button {
                    Task {
                        do { try await library.setRecordingPaused(!paused, id: id) }
                        catch { library.error = error.localizedDescription }
                    }
                } label: {
                    controlLabel(paused ? "继续" : "暂停", symbol: paused ? "play.fill" : "pause.fill",
                                 color: RecordingAppearance.mint)
                }
                Button {
                    Task { await library.stopRecording(id: id) }
                } label: {
                    controlLabel("完成", symbol: "stop.fill", color: RecordingAppearance.amber)
                }
                Button("取消") { confirmDiscard = true }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.white.opacity(0.12), in: .rect(cornerRadius: 12))
                    .accessibilityLabel("取消录音")
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(RecordingAppearance.panel, in: .rect(cornerRadius: 24))
        .confirmationDialog("丢弃这段录音？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("丢弃录音", role: .destructive) {
                Task { await library.stopRecording(id: id, discard: true) }
            }
            Button("保留录音", role: .cancel) {}
        }
    }

    private func controlLabel(_ title: LocalizedStringKey, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(RecordingAppearance.panel)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(color, in: .rect(cornerRadius: 12))
    }
}

private struct RecordingView: View {
    @EnvironmentObject private var library: RecordingLibrary
    @Environment(\.scenePhase) private var scenePhase
    @State private var showRaw = false
    @State private var title = ""
    @State private var syncedTitle = ""
    @FocusState private var editingTitle: Bool
    @State private var copied = false
    @State private var confirmUncertainRetry = false
    let id: UUID

    var body: some View {
        if let item = library.recordings.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("录音标题", text: $title, axis: .vertical)
                            .font(.largeTitle.bold())
                            .textFieldStyle(.plain)
                            .focused($editingTitle)
                            .submitLabel(.done)
                            .onSubmit { editingTitle = false }
                        if let place = item.place, let mapsURL = place.mapsURL {
                            let address = place.displayAddress
                            Link(destination: mapsURL) {
                                Label(address == item.title ? "在地图中查看" : address, systemImage: "arrow.up.right")
                                    .font(.subheadline)
                                    .multilineTextAlignment(.leading)
                                    .frame(minHeight: 44, alignment: .leading)
                            }
                            .accessibilityHint("在 Apple 地图中打开")
                        }
                    }
                    if item.isCapturing, library.capturing == id {
                        ActiveRecordingPanel(id: id)
                    } else if item.duration > 0 {
                        playback(item)
                        transcript(item)
                        spending(item)
                    } else {
                        Text("没有可播放的音频")
                            .foregroundStyle(.secondary)
                        if let error = item.latest?.displayError {
                            Text(error).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: 660, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if editingTitle {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("完成") { editingTitle = false }
                    }
                }
            }
            .onChange(of: item.title, initial: true) { _, savedTitle in
                if !editingTitle {
                    syncedTitle = savedTitle
                    title = savedTitle
                }
            }
            .onChange(of: editingTitle) { _, focused in
                if !focused { saveTitle() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { saveTitle() }
            }
            .confirmationDialog("确认重试", isPresented: $confirmUncertainRetry, titleVisibility: .visible) {
                Button("重试该步骤") { library.resumeProcessing(id, allowUncertainRetry: true) }
            } message: {
                Text("百炼可能已经接收了上次请求。重试可能产生额外费用。")
            }
            .onDisappear {
                saveTitle()
                if library.playing == id { library.stopPlayback() }
            }
        }
    }

    private func saveTitle() {
        let savedTitle = title == syncedTitle
            ? library.recordings.first(where: { $0.id == id })?.title
            : library.rename(id, title)
        if let savedTitle {
            syncedTitle = savedTitle
            title = savedTitle
        }
    }

    private func playback(_ item: Recording) -> some View {
        HStack(spacing: 15) {
            Button(library.playing == id ? "暂停" : "播放",
                   systemImage: library.playing == id ? "pause.fill" : "play.fill") {
                library.togglePlayback(id)
            }
            .buttonStyle(.borderedProminent)
            .labelStyle(.iconOnly)
            VStack(spacing: 4) {
                Slider(value: Binding(get: { library.playbackPosition(for: id) },
                                      set: { library.seek(id, seconds: $0) }), in: 0...item.duration)
                    .accessibilityLabel("播放进度")
                HStack {
                    Text(durationLabel(library.playbackPosition(for: id)))
                    Spacer()
                    Text(durationLabel(item.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func transcript(_ item: Recording) -> some View {
        let text = showRaw ? item.raw : item.refined ?? item.raw
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("文字稿").font(.title3.bold())
                Spacer()
                if let text {
                    Button(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "document.on.document") {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                    .buttonStyle(.bordered)
                }
            }
            if item.raw != nil && item.refined != nil {
                Picker("文字稿版本", selection: $showRaw) {
                    Text("精修稿").tag(false)
                    Text("原始稿").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: showRaw) { copied = false }
            }
            if let text {
                Text(text).lineSpacing(5).textSelection(.enabled)
            }
            if let run = item.latest, run.status.isPending {
                Label(run.status.label, systemImage: "clock").foregroundStyle(.secondary)
            }
            if let error = item.latest?.displayError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            }
            if let run = item.latest, run.status == .paused {
                if run.checkpoint?.paidRequest != nil {
                    Button("重试该步骤") { confirmUncertainRetry = true }
                } else {
                    Button("继续处理") { library.resumeProcessing(id) }
                }
            } else if item.latest?.status.isPending != true {
                if item.raw == nil {
                    Button(item.latest == nil ? "转成文字" : "重新转写") { library.beginProcessing(id) }
                } else if !library.settings.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(item.refined == nil ? "按 Prompt 精修" : "按当前 Prompt 重新精修") {
                        library.beginProcessing(id, refineOnly: true)
                    }
                }
            }
        }
    }

    private func spending(_ item: Recording) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("本录音 AI 费用估算").font(.subheadline.weight(.semibold))
            LabeledContent("Fun-ASR 转写", value: estimatedSpend(item.charges.filter { $0.model == DashScope.asrModel }))
            LabeledContent("Qwen 精修", value: estimatedSpend(item.charges.filter { $0.model == DashScope.editModel }))
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.top, 13)
    }
}

private struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(EditingPreferences.promptKey) private var prompt = EditingPreferences.defaultPrompt
    @AppStorage(EditingPreferences.glossaryKey) private var glossary = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $prompt)
                        .frame(minHeight: 130)
                        .accessibilityLabel("精修 Prompt")
                } header: {
                    Text("精修 Prompt")
                } footer: {
                    Text("修改自动保存，下次精修请求就会使用。留空时只转写。")
                }
                Section {
                    TextEditor(text: $glossary)
                        .frame(minHeight: 90)
                        .accessibilityLabel("个人词表")
                } header: {
                    Text("个人词表")
                } footer: {
                    Text("写下常用人名、可能的误识别写法和对应代词。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
