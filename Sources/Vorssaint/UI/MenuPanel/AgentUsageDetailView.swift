// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import SwiftUI

/// The AI menu bar metric opens a compact account overview using the same
/// limits already collected for the AI page.
struct AgentUsageDetailView: View {
    @ObservedObject private var usage = AgentUsageService.shared
    @ObservedObject private var l10n = L10n.shared

    private var text: NotchAgentStrings { FeatureStrings.notchAgents(l10n.language) }
    private var providers: [AgentProvider] {
        AgentProvider.allCases.filter { usage.snapshot.limits[$0] != nil }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            let now = max(timeline.date, usage.snapshot.now)
            VStack(alignment: .leading, spacing: 9) {
                Text(text.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if !usage.snapshot.loaded {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(text.loading).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else if providers.isEmpty {
                    Text(text.empty)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(providers) { provider in
                        providerCard(provider, now: now)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.locale, l10n.language.formattingLocale())
        .onAppear { AgentUsageService.shared.syncWithPreferences() }
    }

    private func providerCard(_ provider: AgentProvider, now: Date) -> some View {
        let limits = usage.snapshot.limits[provider]
        let windows = limits?.windows.filter { AgentLimitSupport.displayedReset($0, now: now) != nil } ?? []
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                NotchAgentMark(provider: provider, size: 13, tint: provider.tint)
                    .frame(width: 16, height: 16)
                Text(provider.displayName)
                    .font(.system(size: 12, weight: .semibold))
                if let plan = usage.snapshot.plans[provider]?.name {
                    Text(plan)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if windows.isEmpty {
                Text(text.readoutLimit)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(windows) { window in
                    limitRow(provider, window: window, now: now)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelCard()
    }

    private func limitRow(_ provider: AgentProvider, window: AgentLimitWindow, now: Date) -> some View {
        let label: String = {
            switch window.kind {
            case .weekly: return text.weekly
            case .session:
                return (window.minutes ?? 0) >= 1_440 ? text.today : text.session
            case .other:
                if let minutes = window.minutes {
                    return AgentFormat.duration(TimeInterval(minutes) * 60,
                                                locale: l10n.language.formattingLocale(), units: 1)
                }
                return window.scope ?? text.readoutLimit
            }
        }()
        let reset = AgentLimitSupport.displayedReset(window, now: now)
        let resetText = reset.map {
            "\(window.estimatedResetsAt == nil ? "" : "≈ ")" +
                $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)
                    .locale(l10n.language.formattingLocale()))
        } ?? "—"
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(Int(window.usedPercent.rounded()))%")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(resetText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            NotchAgentMeter(value: window.usedFraction,
                            tint: agentLimitTint(provider, usedFraction: window.usedFraction), height: 4)
        }
        .help("\(label) · \(resetText)")
    }
}
