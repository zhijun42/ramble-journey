import SwiftUI
import UIKit

@main
struct RambleJourneyApp: App {
    @StateObject private var library = RecordingLibrary.shared

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                .tint(Color(red: 0.07, green: 0.46, blue: 0.41))
        }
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
                        NavigationLink {
                            RecordingView(id: recording.id)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(recording.title).font(.headline).lineLimit(1)
                                    Text(recording.isCapturing ? "录音中" : recording.latest?.statusLabel ?? "已保存在手机")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(durationLabel(recording.isCapturing ? library.elapsed : recording.duration))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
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

    private var capturePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if library.capturing != nil {
                HStack(alignment: .firstTextBaseline) {
                    Text(durationLabel(library.elapsed))
                        .font(.system(.title2, design: .monospaced, weight: .semibold))
                    Spacer()
                    if !library.inputName.isEmpty {
                        Label(library.inputName, systemImage: "mic.fill")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                LevelBars(levels: library.levels, color: .orange, spacing: 2)
                    .frame(height: 63)
            }
            Button {
                if library.capturing == nil {
                    Task { await library.startRecording() }
                } else {
                    library.stopRecording()
                }
            } label: {
                Label(library.capturing == nil ? "开始录音" : "结束并保存",
                      systemImage: library.capturing == nil ? "mic.fill" : "stop.fill")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(library.capturing == nil ? Color(red: 0.07, green: 0.46, blue: 0.41) : Color(red: 0.76, green: 0.31, blue: 0.12))
        }
        .foregroundStyle(.white)
        .padding(library.capturing == nil ? 5 : 16)
        .background {
            if library.capturing != nil {
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color(red: 0.11, green: 0.17, blue: 0.17))
            }
        }
    }
}

private struct RecordingView: View {
    @EnvironmentObject private var library: RecordingLibrary
    @State private var showRaw = false
    @State private var askForTitle = false
    @State private var title = ""
    @State private var copied = false
    @State private var confirmUncertainRetry = false
    let id: UUID

    var body: some View {
        if let item = library.recordings.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(item.title).font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    if item.duration > 0 {
                        playback(item)
                        transcript(item)
                        spending(item)
                    } else {
                        Text(item.isCapturing ? "录音中" : "没有可播放的音频")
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
                Button("修改标题", systemImage: "square.and.pencil") { title = item.title; askForTitle = true }
            }
            .alert("修改标题", isPresented: $askForTitle) {
                TextField("录音标题", text: $title)
                Button("取消", role: .cancel) {}
                Button("保存") { library.rename(id, title) }
            }
            .confirmationDialog("确认重试", isPresented: $confirmUncertainRetry, titleVisibility: .visible) {
                Button("重试该步骤") { library.resumeProcessing(id, allowUncertainRetry: true) }
            } message: {
                Text("百炼可能已经接收了上次请求。重试可能产生额外费用。")
            }
            .onDisappear { if library.playing == id { library.stopPlayback() } }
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
