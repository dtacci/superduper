//
//  VoiceEnrollmentPanel.swift
//  SuperduperDictation
//
//  Created on 2026-12-07.
//

import SwiftUI

private struct VoiceEnrollmentControllerKey: EnvironmentKey {
    static let defaultValue: VoiceEnrollmentController? = nil
}

extension EnvironmentValues {
    /// Set by the settings window; nil in previews and tests, which hide the row.
    var voiceEnrollment: VoiceEnrollmentController? {
        get { self[VoiceEnrollmentControllerKey.self] }
        set { self[VoiceEnrollmentControllerKey.self] = newValue }
    }
}

/// Read-aloud passage plus the record → learn flow, shared by the onboarding step
/// and the Dictation settings sheet.
struct VoiceEnrollmentPanel: View {
    let controller: VoiceEnrollmentController
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 18) {
            Text(localized(Self.passage, locale: locale))
                .font(AppTypography.transcriptBody)
                .lineSpacing(5)
                .foregroundStyle(controller.phase == .recording ? AppColors.textPrimary : AppColors.textSecondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background(AppColors.contentBackground, in: .rect(cornerRadius: 12))
                .accessibilityIdentifier("voiceEnrollment.passage")

            status
                .frame(minHeight: 64)
        }
    }

    static let passage = "I'm recording a short sample so meeting transcripts can tell my voice apart from everyone else's. I'll read at my usual pace, the way I talk on calls. Some days are full of meetings and some are quiet, but either way it helps to know who said what."

    @ViewBuilder
    private var status: some View {
        switch controller.phase {
        case .idle:
            VStack(spacing: 10) {
                OnboardingPrimaryButton(title: localized("Start recording", locale: locale), icon: .mic) {
                    Task { await controller.start() }
                }
                .accessibilityIdentifier("voiceEnrollment.start")
                caption(localized("Read the passage above out loud. It takes about 20 seconds.", locale: locale))
            }

        case .preparing(let progress):
            VStack(spacing: 10) {
                if let progress {
                    progressBar(fraction: progress)
                } else {
                    ProgressView().controlSize(.small)
                }
                caption(localized("Getting voice recognition ready…", locale: locale))
            }

        case .recording:
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    IconView(icon: .mic, size: 14)
                        .foregroundStyle(AppColors.accent)
                    levelBar
                }
                progressBar(fraction: controller.elapsed / VoiceEnrollmentController.targetRecordingSeconds)
                HStack(spacing: 14) {
                    OnboardingPrimaryButton(title: localized("Done", locale: locale), icon: nil) {
                        Task { await controller.finish() }
                    }
                    .disabled(!controller.canFinish)
                    .opacity(controller.canFinish ? 1 : 0.5)
                    .accessibilityIdentifier("voiceEnrollment.done")
                    OnboardingGhostButton(title: localized("Cancel", locale: locale)) {
                        controller.cancel()
                    }
                }
            }

        case .learning:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                caption(localized("Learning your voice…", locale: locale))
            }

        case .enrolled:
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    IconView(icon: .circleCheck, size: 16)
                        .foregroundStyle(AppColors.success)
                    Text(localized("Got it. Meetings will label you as “Me”.", locale: locale))
                        .font(AppTypography.label)
                        .foregroundStyle(AppColors.textPrimary)
                }
                .accessibilityIdentifier("voiceEnrollment.enrolled")
                OnboardingGhostButton(title: localized("Record again", locale: locale)) {
                    Task { await controller.start() }
                }
            }

        case .failed(let message):
            VStack(spacing: 10) {
                Text(message)
                    .font(AppTypography.caption)
                    .foregroundStyle(AppColors.error)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                OnboardingPrimaryButton(title: localized("Try again", locale: locale), icon: nil) {
                    Task { await controller.start() }
                }
            }
        }
    }

    private var levelBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColors.border)
                Capsule()
                    .fill(AppColors.accent.opacity(0.6))
                    .frame(width: proxy.size.width * CGFloat(max(0.02, min(1, controller.level))))
            }
        }
        .frame(height: 6)
        .clipShape(.capsule)
        .appAnimation(.fast, value: controller.level)
        .accessibilityHidden(true)
    }

    private func progressBar(fraction: Double) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColors.border)
                Capsule()
                    .fill(AppColors.accent)
                    .frame(width: proxy.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 8)
        .clipShape(.capsule)
        .appAnimation(.normal, value: fraction)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(AppTypography.caption)
            .foregroundStyle(AppColors.textTertiary)
            .multilineTextAlignment(.center)
    }
}
