@preconcurrency import AVFoundation
import SwiftUI
import os.log

private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel",
    category: "AudioLevelMonitor"
)

enum AudioLevelScale {
    /// Quieter than this is treated as silence. Speech sits well above it,
    /// while room tone from a live microphone sits below.
    static let floorDecibels: Float = -60

    /// Maps AVCaptureAudioChannel's decibel reading onto 0...1 for a meter.
    static func normalized(decibels: Float) -> Float {
        guard decibels.isFinite else { return 0 }
        let clamped = min(0, max(floorDecibels, decibels))
        return (clamped - floorDecibels) / -floorDecibels
    }

    /// Maps all audio channels onto 0...1 using the loudest finite channel,
    /// so a microphone on channel 2 of a stereo interface still registers.
    static func normalized(channelDecibels: [Float]) -> Float {
        guard let loudest = channelDecibels.filter(\.isFinite).max() else { return 0 }
        return normalized(decibels: loudest)
    }

    /// True once the input is loud enough to be obviously working, used to
    /// decide whether the meter reads as live.
    static func isAudible(level: Float) -> Bool {
        level > 0.08
    }

    /// Grace window after monitoring starts (or after a mic drops to digital
    /// silence) before warning the user that no sound is arriving.
    static let silenceGracePeriod: TimeInterval = 2.0

    /// Threshold at or below which an already-verified mic is considered muted
    /// or disconnected rather than merely waiting between spoken phrases.
    static let mutedFloorLevel: Float = 0.001

    /// Evaluates whether the silent-microphone warning should be shown.
    static func isSilent(
        isRunning: Bool,
        hasError: Bool,
        level: Float,
        silentDuration: TimeInterval,
        hasHeardAudibleInput: Bool,
        gracePeriod: TimeInterval = silenceGracePeriod
    ) -> Bool {
        guard isRunning, !hasError else { return false }
        if isAudible(level: level) {
            return false
        }
        if hasHeardAudibleInput {
            return level <= mutedFloorLevel && silentDuration >= gracePeriod
        }
        return silentDuration >= gracePeriod
    }
}

/// Sample buffer delegate that does nothing. AVCaptureAudioDataOutput needs
/// one to run, but the level readings come from the connection's audio
/// channels rather than from the buffers.
private final class DiscardingAudioDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {}

/// Live input level for the selected microphone, so a muted or wrong input is
/// obvious before a take rather than after one.
@MainActor
final class AudioLevelMonitor: ObservableObject {
    @Published private(set) var level: Float = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var isRunning = false
    @Published private(set) var isSilent = false

    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var timer: Timer?
    private var startTask: Task<Void, Never>?
    private var generation = 0
    private var silenceStartedAt: Date?
    private var hasHeardAudibleInput = false
    private let delegate = DiscardingAudioDelegate()
    private let sessionQueue = DispatchQueue(label: "com.rselbach.reel.level-meter")

    /// Error message when metering failed, or the silent-input warning once
    /// the grace period expires with no sound detected.
    var statusMessage: String? {
        errorMessage ?? (isSilent ? AudioLevelText.silent : nil)
    }

    /// Polls fast enough to look continuous without being a busy loop.
    private static let refreshInterval: TimeInterval = 1.0 / 20

    isolated deinit {
        startTask?.cancel()
        timer?.invalidate()
        let session = self.session
        sessionQueue.async {
            session?.stopRunning()
        }
    }

    func start(device: AVCaptureDevice?) {
        stop()
        errorMessage = nil

        guard let device else {
            errorMessage = AudioLevelText.noInput
            return
        }

        let generation = self.generation
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == generation {
                    self.startTask = nil
                }
            }
            guard await self.ensureMicrophoneAccess(),
                !Task.isCancelled,
                self.generation == generation
            else {
                if !Task.isCancelled, self.generation == generation {
                    self.errorMessage = AudioLevelText.accessDenied
                }
                return
            }
            self.beginMetering(device: device, generation: generation)
        }
    }

    func stop() {
        generation &+= 1
        startTask?.cancel()
        startTask = nil
        timer?.invalidate()
        timer = nil

        let session = self.session
        self.session = nil
        output = nil
        sessionQueue.async {
            session?.stopRunning()
        }
        level = 0
        isRunning = false
        isSilent = false
        silenceStartedAt = nil
        hasHeardAudibleInput = false
    }

    private func ensureMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func beginMetering(device: AVCaptureDevice, generation: Int) {
        guard self.generation == generation else { return }
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(delegate, queue: sessionQueue)

        session.beginConfiguration()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                errorMessage = AudioLevelText.unavailable
                return
            }
            session.addInput(input)
            session.addOutput(output)
        } catch {
            session.commitConfiguration()
            logger.warning("Could not open \(device.localizedName) for metering: \(error.localizedDescription)")
            errorMessage = AudioLevelText.unavailable
            return
        }
        session.commitConfiguration()

        self.session = session
        self.output = output
        errorMessage = nil

        sessionQueue.async { [weak self] in
            session.startRunning()
            let isRunning = session.isRunning
            Task { @MainActor in
                self?.captureSessionDidStart(
                    session,
                    generation: generation,
                    isRunning: isRunning
                )
            }
        }
    }

    private func captureSessionDidStart(
        _ session: AVCaptureSession,
        generation: Int,
        isRunning: Bool
    ) {
        guard self.generation == generation, self.session === session else { return }
        guard isRunning else {
            self.session = nil
            output = nil
            errorMessage = AudioLevelText.unavailable
            return
        }

        self.isRunning = true
        self.isSilent = false
        self.hasHeardAudibleInput = false
        self.silenceStartedAt = Date()
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleLevel()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func sampleLevel() {
        let now = Date()
        let sampledLevel: Float
        if let channels = output?.connection(with: .audio)?.audioChannels, !channels.isEmpty {
            sampledLevel = AudioLevelScale.normalized(channelDecibels: channels.map(\.averagePowerLevel))
        } else {
            sampledLevel = 0
        }
        level = sampledLevel
        updateSilenceState(for: sampledLevel, at: now)
    }

    private func updateSilenceState(for sampledLevel: Float, at now: Date) {
        if AudioLevelScale.isAudible(level: sampledLevel) {
            hasHeardAudibleInput = true
            silenceStartedAt = nil
            isSilent = false
            return
        }

        if hasHeardAudibleInput, sampledLevel > AudioLevelScale.mutedFloorLevel {
            silenceStartedAt = nil
            isSilent = false
            return
        }

        if silenceStartedAt == nil {
            silenceStartedAt = now
        }
        let elapsed = silenceStartedAt.map { now.timeIntervalSince($0) } ?? 0
        isSilent = AudioLevelScale.isSilent(
            isRunning: isRunning,
            hasError: errorMessage != nil,
            level: sampledLevel,
            silentDuration: elapsed,
            hasHeardAudibleInput: hasHeardAudibleInput
        )
    }
}

enum AudioLevelText {
    static let label = "Input level"
    static let noInput = "No microphone available."
    static let accessDenied =
        "Microphone access denied. Enable it in System Settings → Privacy & Security → Microphone."
    static let unavailable = "Could not read the level for this input."
    static let silent = "No sound detected — check the input is not muted."
}

/// Horizontal level meter. Green while sound is arriving, so a silent input
/// reads as a problem rather than as an idle control.
struct AudioLevelMeter: View {
    let level: Float
    var isSilent = false

    private let height: CGFloat = 8

    var body: some View {
        let clamped = min(max(level, 0), 1)
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(nsColor: .separatorColor))
                    .overlay {
                        if isSilent {
                            Capsule()
                                .strokeBorder(Color.orange.opacity(0.8), lineWidth: 1)
                        }
                    }

                Capsule()
                    .fill(AudioLevelScale.isAudible(level: clamped) ? Color.green : Color.orange)
                    .frame(width: geometry.size.width * CGFloat(clamped))
            }
        }
        .frame(height: height)
        .accessibilityLabel(AudioLevelText.label)
        .accessibilityValue(
            isSilent
                ? AudioLevelText.silent
                : "\(Int((clamped * 100).rounded())) percent"
        )
    }
}

/// Reusable multi-line warning view for microphone errors or muted/silent input,
/// shared by RecordingDialog and SettingsView.
struct AudioLevelStatusView: View {
    let errorMessage: String?
    let isSilent: Bool

    init(monitor: AudioLevelMonitor) {
        self.errorMessage = monitor.errorMessage
        self.isSilent = monitor.isSilent
    }

    init(errorMessage: String?, isSilent: Bool) {
        self.errorMessage = errorMessage
        self.isSilent = isSilent
    }

    var body: some View {
        if let message = errorMessage ?? (isSilent ? AudioLevelText.silent : nil) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
