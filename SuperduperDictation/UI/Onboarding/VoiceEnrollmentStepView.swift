//
//  VoiceEnrollmentStepView.swift
//  SuperduperDictation
//
//  Created on 2026-12-07.
//

import SwiftUI

/// Onboarding step: record a short voice sample so meetings can label you "Me".
/// Optional; it can also be done later from Dictation settings.
struct VoiceEnrollmentStepView: View {
    let controller: VoiceEnrollmentController
    let onContinue: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            Text(localized("Record Your Voice", locale: locale))
                .font(OnboardingType.stepHeading)
                .tracking(-0.42)
                .foregroundStyle(AppColors.textPrimary)

            Text(localized("So meeting transcripts can tell you apart from everyone else. Your voice sample stays on this Mac.", locale: locale))
                .font(OnboardingType.stepSubtitle)
                .lineSpacing(3)
                .foregroundStyle(AppColors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 8)

            VoiceEnrollmentPanel(controller: controller)
                .frame(maxWidth: 520)
                .padding(.top, 24)

            HStack(spacing: 14) {
                if controller.phase == .enrolled {
                    OnboardingPrimaryButton(title: localized("Continue", locale: locale), icon: nil) {
                        onContinue()
                    }
                    .accessibilityIdentifier("onboarding.voice.continue")
                } else {
                    OnboardingGhostButton(title: localized("Skip for Now", locale: locale)) {
                        controller.cancel()
                        onContinue()
                    }
                    .accessibilityIdentifier("onboarding.voice.skip")
                }
            }
            .padding(.top, 18)
        }
        .onDisappear { controller.cancel() }
    }
}
