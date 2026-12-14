import SwiftUI
import KulakCore

struct MenuBarView: View {
    @EnvironmentObject var state: AppState
    @State private var showSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Header()
            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    PermissionNotices()
                    if state.installedModels.isEmpty {
                        NoModelNotice()
                    }
                    HealthNoticesView()
                    TranscriptFeed()
                    if showSettings { SettingsPanel() }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .frame(maxHeight: 420)

            Divider().opacity(0.5)
            Footer(showSettings: $showSettings)
        }
        .frame(width: 400)
        .onAppear {
            state.refreshPermissions()
            state.refreshModels()
            state.testSystemAudio()
        }
    }
}

// MARK: - Header

private struct Header: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text(subtitleText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                // Kept ticking through the whole stop sequence, not just while
                // .recording: a clock that keeps climbing during "Stopping…" is
                // what would have shown the 2026-09-03 runaway in real time.
                if state.isRecording || state.isBusy {
                    Text(state.elapsedText)
                        .font(.system(size: 30, weight: .light, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
            }

            if state.isRecording {
                HStack(spacing: 14) {
                    if state.captureMicrophone {
                        LevelMeter(label: state.speakerName.isEmpty ? "Me" : state.speakerName,
                                   level: state.localLevel)
                    }
                    if state.captureSystemAudio {
                        LevelMeter(label: "Meeting", level: state.remoteLevel)
                    }
                }
            }

            if let line = state.captureMismatchLine {
                Text(line)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
            }

            if case .finalising(let stage, let progress) = state.phase {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(stage).font(.system(size: 11)).foregroundStyle(.secondary)
                        if let eta = state.etaText {
                            Spacer()
                            Text(eta).font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                    }
                    ProgressView(value: max(0.02, progress))
                        .progressViewStyle(.linear)
                    if state.stopTakingLong {
                        Text("Audio device is not responding. Your recording is safe on disk.")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            PrimaryButton()
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 14)
    }

    private var titleText: String {
        switch state.phase {
        case .recording: return "Recording"
        case .finalising(let stage, _): return stage == "Stopping…" ? "Stopping…" : "Transcribing"
        case .armed: return "Meeting detected"
        case .done: return "Saved"
        case .error: return "Something went wrong"
        case .idle: return "Kulak"
        }
    }

    private var subtitleText: String {
        switch state.phase {
        case .error(let message): return message
        case .done: return state.statusMessage
        case .recording, .armed:
            return state.detectedMeeting?.displayTitle ?? state.statusMessage
        default:
            return "Local transcription. Turkish, English, German."
        }
    }
}

private struct PrimaryButton: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        HStack(spacing: 10) {
            switch state.phase {
            case .recording:
                Button { state.stop() } label: {
                    Label("Stop and transcribe", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(.red)

                Button { state.cancel() } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.large)
                .help("Discard this recording")

            case .finalising(let stage, _):
                if state.stopTakingLong {
                    // Whatever is stuck stopping, the draft is already safe on disk;
                    // this is the one useful thing left to offer.
                    Button { state.skipAccuratePass() } label: {
                        Label("Keep the draft and finish later", systemImage: "tray.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                } else if stage == "Stopping…" {
                    Button { } label: {
                        Label("Stopping…", systemImage: "hourglass").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .disabled(true)
                } else {
                    // From "Draft saved" onward the draft exists on disk, so cancelling
                    // the accurate pass always has something safe to fall back to.
                    Button { state.skipAccuratePass() } label: {
                        Label("Keep the draft, skip the accurate pass", systemImage: "tray.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                }

            default:
                Button { state.start() } label: {
                    Label(state.phase == .armed ? "Record this meeting" : "Start recording",
                          systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(state.installedModels.isEmpty)

                if case .done = state.phase {
                    Button { state.revealLastTranscript() } label: {
                        Image(systemName: "folder")
                    }
                    .controlSize(.large)
                    .help("Show the transcript in Finder")
                }
            }
        }
    }
}

private struct LevelMeter: View {
    let label: String
    let level: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(level > 0.9 ? Color.orange : Color.accentColor)
                        .frame(width: geo.size.width * CGFloat(min(1, sqrt(level) * 1.4)))
                        .animation(.linear(duration: 0.12), value: level)
                }
            }
            .frame(height: 5)
        }
    }
}

// MARK: - Notices

private struct PermissionNotices: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let reason = state.micLostReason {
                Notice(icon: "mic.slash.circle",
                       title: "Microphone lost",
                       message: reason,
                       actionTitle: "Retry microphone") { state.restartMicrophone() }
            }
            if let message = state.silenceNotice {
                Notice(icon: "waveform.slash",
                       title: "Quiet meeting",
                       message: message,
                       actionTitle: "Stop") { state.stop() }
            }
            if state.meetingEndedNotice {
                Notice(icon: "person.crop.circle.badge.xmark",
                       title: "Meeting ended",
                       message: "The meeting seems to have ended.",
                       actionTitle: "Stop") { state.stop() }
            }
            if state.captureMicrophone && !state.microphoneGranted {
                Notice(icon: "mic.slash",
                       title: "Microphone not allowed",
                       message: "Your own voice will be missing from the transcript. Everyone else still records.",
                       actionTitle: "Allow") { state.requestMicrophone() }
            }
            if state.captureSystemAudio && !state.systemAudioWorks {
                Notice(icon: "speaker.slash",
                       title: "Meeting audio not allowed",
                       message: "Turn on Kulak under System Audio Recording, then quit and reopen. Your microphone still records without it.",
                       actionTitle: "Open Settings") {
                    state.openPrivacySettings("Privacy_ScreenCapture")
                }
            }
            // Not an error, just a fact worth knowing before pressing record.
            if state.captureSystemAudio && state.systemAudioWorks && !state.meetingHostRunning {
                Notice(icon: "safari",
                       title: "No browser open",
                       message: "Kulak captures the meeting from your browser. Open the Meet tab before recording.",
                       actionTitle: "Recheck") { state.testSystemAudio() }
            }
        }
    }
}

/// A small, low-key rolling log of everything SessionHealth and the guards have
/// said: rate recalibrations, a stall, a drift ratio, an approaching-max-duration
/// warning, the runaway-speed message. Nothing here needs a button — the notices
/// above with actions (micLost, silence, meeting ended) already cover those — this
/// is just so nothing that happened to the recording is invisible after the fact.
private struct HealthNoticesView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if !state.healthNotices.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(state.healthNotices.enumerated()), id: \.offset) { _, notice in
                    Text(notice)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct NoModelNotice: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Download a model to begin")
                .font(.system(size: 13, weight: .semibold))
            Text("Kulak runs entirely on this Mac using open-source Whisper. Nothing is uploaded.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(ModelCatalog.transcribers, id: \.id) { model in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.displayName).font(.system(size: 12, weight: .medium))
                        Text(model.blurb)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let progress = state.downloadProgress[model.id] {
                        ProgressView(value: progress).frame(width: 70)
                    } else {
                        Button("\(model.gigabytes.fixed(1)) GB") { state.download(model) }
                            .font(.system(size: 11))
                    }
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct Notice: View {
    let icon: String
    let title: String
    let message: String
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(.orange)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button(actionTitle, action: action).font(.system(size: 11))
        }
        .padding(12)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Transcript

private struct TranscriptFeed: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if state.liveSegments.isEmpty {
            if state.isRecording {
                Text("Listening. Text appears here a few seconds behind the conversation.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Live")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("draft, refined when you stop")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                ForEach(state.liveSegments.suffix(14)) { segment in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(segment.speaker)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(segment.channel == .local ? Color.accentColor : .secondary)
                            Text(TranscriptExporter.humanTimestamp(segment.start))
                                .font(.system(size: 9))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                            if let lang = segment.language {
                                Text(lang.uppercased())
                                    .font(.system(size: 8, weight: .medium))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(segment.text)
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

// MARK: - Settings

private struct SettingsPanel: View {
    @EnvironmentObject var state: AppState

    private let languages = [("auto", "Detect automatically"), ("tr", "Türkçe"), ("en", "English"), ("de", "Deutsch")]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)

            Picker("Language", selection: $state.languageMode) {
                ForEach(languages, id: \.0) { Text($0.1).tag($0.0) }
            }
            .disabled(state.isBusy)

            if state.installedModels.count > 1 {
                Picker("Model", selection: $state.modelID) {
                    ForEach(state.installedModels, id: \.id) { Text($0.displayName).tag($0.id) }
                }
                .disabled(state.isBusy)
            }

            TextField("Your name in the transcript", text: $state.speakerName)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 3) {
                TextField("Names and jargon, comma separated", text: $state.vocabulary, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
                Text("Helps it spell people and product names consistently.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            Divider().opacity(0.4)

            Toggle("Start recording automatically when a meeting begins", isOn: $state.autoStart)
            Toggle("Record my microphone", isOn: $state.captureMicrophone).disabled(state.isBusy)
            Toggle("Record the meeting audio", isOn: $state.captureSystemAudio).disabled(state.isBusy)
            Toggle("Show a live draft while recording", isOn: $state.liveTranscription).disabled(state.isBusy)

            VStack(alignment: .leading, spacing: 3) {
                Toggle("Re-transcribe accurately when I stop", isOn: $state.finalPass).disabled(state.isBusy)
                Text("Slower to finish, noticeably more accurate. Worth leaving on.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Toggle("Separate the other speakers", isOn: $state.diarizeRemote).disabled(state.isBusy)
                Text("Best effort. Reliable with two clearly different voices, less so with five.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            Toggle("Delete the audio once transcribed", isOn: $state.deleteAudioWhenDone)

            HStack {
                Text("Saving to")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(state.outputDirectory.lastPathComponent) {
                    chooseFolder()
                }
                .font(.system(size: 11))
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .font(.system(size: 12))
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = state.outputDirectory
        if panel.runModal() == .OK, let url = panel.url {
            state.outputPath = url.path
        }
    }
}

// MARK: - Footer

private struct Footer: View {
    @EnvironmentObject var state: AppState
    @Binding var showSettings: Bool

    var body: some View {
        HStack(spacing: 14) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showSettings.toggle() }
            } label: {
                Image(systemName: showSettings ? "gearshape.fill" : "gearshape")
            }
            .buttonStyle(.plain)
            .help("Settings")

            Button {
                NSWorkspace.shared.open(state.outputDirectory)
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.plain)
            .help("Open the transcripts folder")

            Spacer()

            Text(state.statusMessage)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)

            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }
}
