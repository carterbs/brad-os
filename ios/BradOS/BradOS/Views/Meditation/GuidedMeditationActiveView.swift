import SwiftUI
import UIKit
import AVFoundation
import BradOSCore

struct GuidedMeditationActiveView: View {
    let script: GuidedMeditationScript
    let preparedSegments: [PreparedAudioSegment]
    let resolvedInterjections: [ResolvedInterjection]
    let onComplete: (MeditationSession) -> Void

    @Environment(\.scenePhase) var scenePhase

    @StateObject private var pipeline = GuidedMeditationPipeline()

    @State private var showEndConfirmation = false
    @State private var sessionStartTime = Date()
    @State private var isSessionCompleted = false

    private let impactGenerator = UIImpactFeedbackGenerator(style: .medium)
    private let notificationGenerator = UINotificationFeedbackGenerator()
    private let nowPlaying = NowPlayingManager.shared
    private let storage = MeditationStorage.shared

    private var totalDuration: TimeInterval {
        TimeInterval(script.durationSeconds)
    }

    private var remainingSeconds: Int {
        max(0, Int(totalDuration - pipeline.elapsedSeconds))
    }

    private var formattedTime: String {
        let minutes = remainingSeconds / 60
        let seconds = remainingSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// Display name for current phase
    private var phaseDisplayName: String {
        switch pipeline.currentPhase {
        case "opening": return "Opening"
        case "teachings": return "Teachings"
        case "closing": return "Closing"
        case "complete": return "Complete"
        default: return "Silence"
        }
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.space7) {
            Spacer()

            // Timer
            VStack(spacing: Theme.Spacing.space2) {
                Text(formattedTime)
                    .font(Theme.Font.timer)
                    .foregroundColor(Theme.textPrimary)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)

                Text("remaining")
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
            }

            // Phase indicator
            VStack(spacing: Theme.Spacing.space2) {
                Text(phaseDisplayName)
                    .font(Theme.Font.title2)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.meditation)

                if !pipeline.isPlaying {
                    Text("PAUSED")
                        .font(Theme.Font.headline)
                        .foregroundColor(Theme.warning)
                }
            }

            // Meditation title
            VStack(spacing: Theme.Spacing.space2) {
                Text(script.title)
                    .font(Theme.Font.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(Theme.textPrimary)
                Text(script.subtitle)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
            }
            .padding(.horizontal, Theme.Spacing.space4)
            .multilineTextAlignment(.center)

            // Progress bar
            ProgressView(value: pipeline.elapsedSeconds, total: totalDuration)
                .tint(Theme.meditation)
                .padding(.horizontal, Theme.Spacing.space8)

            Spacer()

            // Controls
            HStack(spacing: Theme.Spacing.space7) {
                // End button
                Button(action: { showEndConfirmation = true }, label: {
                    VStack {
                        Image(systemName: "stop.fill")
                            .font(.system(.title2))
                        Text("End")
                            .font(Theme.Font.caption)
                    }
                    .foregroundColor(Theme.textSecondary)
                })
                .buttonStyle(StereoCircleButtonStyle())

                // Pause/Resume button
                Button(action: togglePause) {
                    Image(systemName: pipeline.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(.title))
                        .foregroundColor(Theme.textOnAccent)
                }
                .buttonStyle(StereoPrimaryCircleButtonStyle(color: Theme.meditation))

                // Placeholder for symmetry
                Color.clear
                    .frame(width: Theme.Dimensions.circleButtonSM, height: Theme.Dimensions.circleButtonSM)
            }
        }
        .padding(Theme.Spacing.space4)
        .onAppear {
            impactGenerator.prepare()
            notificationGenerator.prepare()
            initializeSession()
        }
        .onDisappear {
            pipeline.stop()
            nowPlaying.clear()
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .alert("End Session?", isPresented: $showEndConfirmation) {
            Button("End Session", role: .destructive) {
                completeSession(fully: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to end this meditation session early?")
        }
    }

    // MARK: - Session Lifecycle

    private func initializeSession() {
        sessionStartTime = Date()

        do {
            try pipeline.buildTimeline(
                from: preparedSegments,
                interjections: resolvedInterjections,
                totalDuration: totalDuration
            )

            pipeline.onComplete = {
                completeSession(fully: true)
            }

            pipeline.play()

            // Setup lock screen controls
            nowPlaying.setupRemoteCommands(
                onPlay: { pipeline.resume() },
                onPause: { pipeline.pause() }
            )

            updateNowPlaying()

            // Save initial state for crash recovery
            saveSessionState()
        } catch {
            // If pipeline build fails, still allow manual end
            DebugLogger.error("Failed to build timeline: \(error)")
        }
    }

    private func togglePause() {
        impactGenerator.impactOccurred()

        if pipeline.isPlaying {
            pipeline.pause()
        } else {
            pipeline.resume()
        }

        updateNowPlaying()
        saveSessionState()
    }

    private func completeSession(fully: Bool) {
        guard !isSessionCompleted else { return }
        isSessionCompleted = true

        pipeline.stop()
        nowPlaying.clear()

        if fully {
            notificationGenerator.notificationOccurred(.success)
        } else {
            impactGenerator.impactOccurred()
        }

        let actualDuration = Int(pipeline.elapsedSeconds)
        let session = MeditationSession(
            id: UUID().uuidString,
            completedAt: Date(),
            sessionType: "reactivity-\(script.id)",
            plannedDurationSeconds: script.durationSeconds,
            actualDurationSeconds: actualDuration,
            completedFully: fully
        )
        onComplete(session)
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        switch newPhase {
        case .active:
            updateNowPlaying()
        case .background:
            saveSessionState()
        default:
            break
        }
    }

    private func updateNowPlaying() {
        nowPlaying.updateMetadata(
            title: script.title,
            phase: phaseDisplayName,
            duration: totalDuration,
            elapsedTime: pipeline.elapsedSeconds,
            isPlaying: pipeline.isPlaying
        )
    }

    // MARK: - State Persistence

    private func saveSessionState() {
        guard !isSessionCompleted else { return }

        let state = MeditationSessionPersisted(
            status: pipeline.isPlaying ? .active : .paused,
            durationMinutes: script.durationSeconds / 60,
            sessionStartedAt: sessionStartTime,
            pausedAt: pipeline.isPlaying ? nil : Date(),
            pausedElapsed: 0,  // Pipeline tracks its own elapsed time
            scheduledCues: [],  // Not used for guided sessions
            guidedScriptId: script.id
        )
        storage.saveMeditationState(state)
    }
}
