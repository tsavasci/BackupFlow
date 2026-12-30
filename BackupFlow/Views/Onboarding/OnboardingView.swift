import Charts
import SwiftUI

struct OnboardingView: View {
    static let currentOnboardingVersion = "7.0"

    private static var displayVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? currentOnboardingVersion
    }

    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentPage = 0

    private struct Slide: Identifiable {
        let id: Int
        let badge: String
        let title: String
        let subtitle: String
        let kind: SlideKind
    }

    private enum SlideKind {
        case homeDashboard
        case smartRestore
        case directBrowser
        case securityAndBackground
        case s3AndPowerTools
    }

    private var slides: [Slide] {
        [
            Slide(
                id: 0,
                badge: "onboarding.slide1.badge".localized,
                title: "onboarding.slide1.title".localized,
                subtitle: "onboarding.slide1.subtitle".localized,
                kind: .homeDashboard
            ),
            Slide(
                id: 1,
                badge: "onboarding.slide2.badge".localized,
                title: "onboarding.slide2.title".localized,
                subtitle: "onboarding.slide2.subtitle".localized,
                kind: .smartRestore
            ),
            Slide(
                id: 2,
                badge: "onboarding.slide3.badge".localized,
                title: "onboarding.slide3.title".localized,
                subtitle: "onboarding.slide3.subtitle".localized,
                kind: .directBrowser
            ),
            Slide(
                id: 3,
                badge: "onboarding.slide4.badge".localized,
                title: "onboarding.slide4.title".localized,
                subtitle: "onboarding.slide4.subtitle".localized,
                kind: .securityAndBackground
            ),
            Slide(
                id: 4,
                badge: "onboarding.slide5.badge".localized,
                title: "onboarding.slide5.title".localized,
                subtitle: "onboarding.slide5.subtitle".localized,
                kind: .s3AndPowerTools
            )
        ]
    }

    private static let sampleChartDays: [DayTotal] = {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let values: [Double] = [0.4, 1.1, 0.0, 0.8, 1.9, 0.6, 2.4, 1.3, 0.5, 2.8, 1.6, 0.9, 3.1, 2.2]
        return values.enumerated().compactMap { index, gb in
            guard let day = cal.date(byAdding: .day, value: index - 13, to: today) else { return nil }
            return DayTotal(day: day, gb: gb)
        }
    }()

    private static let sampleTasks: [TaskItem] = [
        TaskItem(
            id: UUID(),
            name: "Photos → NAS",
            proto: "SFTP",
            host: "nas.local:22",
            lastRun: "02:00",
            summary: "142 · 1.8 GB · 24s",
            state: .running(progress: 0.68, file: "IMG_4821.MOV", speed: "42 MB/s", eta: "12s")
        ),
        TaskItem(
            id: UUID(),
            name: "Documents",
            proto: "WebDAV",
            host: "cloud.local",
            lastRun: "14:20",
            summary: "38 · 410 MB · 6s",
            state: .ok
        )
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: Version label + Skip button
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(BF.ok)
                        .frame(width: 6, height: 6)

                    Text("BackupFlow v\(Self.displayVersion)")
                        .font(BF.monoSmall)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(BF.surface, in: RoundedRectangle(cornerRadius: BF.radius))
                .overlay(RoundedRectangle(cornerRadius: BF.radius).stroke(BF.line))

                Spacer()

                if currentPage < slides.count - 1 {
                    Button {
                        completeOnboarding()
                    } label: {
                        Text("onboarding.skip".localized)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("onboarding.skip")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)

            // Paged slides
            TabView(selection: $currentPage) {
                ForEach(slides) { slide in
                    slideView(for: slide)
                        .tag(slide.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            // Bottom dock: Page indicators + Native primary button
            VStack(spacing: 16) {
                HStack(spacing: 8) {
                    ForEach(slides) { slide in
                        let isSelected = slide.id == currentPage
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                currentPage = slide.id
                            }
                        } label: {
                            Capsule()
                                .fill(isSelected ? BF.accent : Color.white.opacity(0.18))
                                .frame(width: isSelected ? 22 : 7, height: 7)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: currentPage)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(slide.title)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }

                Button {
                    if currentPage < slides.count - 1 {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            currentPage += 1
                        }
                    } else {
                        completeOnboarding()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(
                            currentPage < slides.count - 1
                                ? "onboarding.next".localized
                                : "onboarding.get_started".localized
                        )
                        .font(.body.weight(.semibold))

                        Image(systemName: currentPage < slides.count - 1 ? "arrow.right" : "checkmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(BF.accent, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding.primary_button")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .background(BF.bg.ignoresSafeArea())
        .tint(BF.accent)
        .preferredColorScheme(.dark)
        .sensoryFeedback(.selection, trigger: currentPage)
    }

    private func completeOnboarding() {
        onFinish()
    }

    // MARK: - Slide Layout

    private func slideView(for slide: Slide) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 22) {
                Spacer(minLength: 6)

                slideIllustration(for: slide)
                    .padding(.horizontal, 20)

                VStack(spacing: 10) {
                    Text(slide.badge)
                        .font(BF.monoSmall)
                        .foregroundStyle(BF.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(BF.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(BF.line))

                    Text(slide.title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 20)

                    Text(slide.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .padding(.horizontal, 24)
                }

                Spacer(minLength: 6)
            }
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private func slideIllustration(for slide: Slide) -> some View {
        switch slide.kind {
        case .homeDashboard:
            homeDashboardPreview
        case .smartRestore:
            smartRestorePreview
        case .directBrowser:
            directBrowserPreview
        case .securityAndBackground:
            securityAndBackgroundPreview
        case .s3AndPowerTools:
            s3AndPowerToolsPreview
        }
    }

    // MARK: - Slide 1: Real BackupHomeView Preview (Status + 14-Day Chart + Real TaskRow)

    private var homeDashboardPreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(BF.accent)
                    .frame(width: 8, height: 8)
                Text("home.status.backing_up".localized)
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("home.chart.header".localized)
                    .font(BF.monoSmall)
                    .foregroundStyle(.secondary)

                Chart(Self.sampleChartDays) { d in
                    BarMark(
                        x: .value("home.chart.day".localized, d.day, unit: .day),
                        y: .value("GB", d.gb)
                    )
                    .foregroundStyle(BF.accent)
                    .cornerRadius(2)
                }
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 2]) { _ in
                        AxisGridLine().foregroundStyle(BF.line)
                        AxisValueLabel().font(BF.monoSmall)
                    }
                }
                .frame(height: 68)
                .padding(8)
                .background(BF.bg, in: RoundedRectangle(cornerRadius: BF.radius))
                .overlay(RoundedRectangle(cornerRadius: BF.radius).stroke(BF.line))
            }

            VStack(spacing: 0) {
                ForEach(Array(Self.sampleTasks.enumerated()), id: \.element.id) { index, item in
                    TaskRow(task: item)
                        .padding(.vertical, 6)
                    if index < Self.sampleTasks.count - 1 {
                        Divider().overlay(BF.line)
                    }
                }
            }
        }
        .padding(14)
        .background(BF.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(BF.line))
        .allowsHitTesting(false)
    }

    // MARK: - Slide 2: Real SmartRestoreView Comparison Card

    private var smartRestorePreview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("sr.section.comparison".localized)
                .font(BF.monoSmall)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                comparisonRow(title: "sr.label.remote_total".localized, value: "1,248", highlight: false)
                Divider().overlay(BF.line)
                comparisonRow(title: "sr.label.present_count".localized, value: "1,236", highlight: false)
                Divider().overlay(BF.line)
                comparisonRow(title: "sr.label.missing".localized, value: "12", highlight: true)
                Divider().overlay(BF.line)
                comparisonRow(title: "sr.label.restore_size".localized, value: "184 MB", highlight: false)
            }
            .padding(.horizontal, 12)
            .background(BF.bg, in: RoundedRectangle(cornerRadius: BF.radius))
            .overlay(RoundedRectangle(cornerRadius: BF.radius).stroke(BF.line))

            HStack(spacing: 8) {
                comparisonChip(label: "sr.kind.photo".localized, count: "9")
                comparisonChip(label: "sr.kind.video".localized, count: "3")
                Spacer()
            }

            Text("sr.action.restore_count".localized(with: 12))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(BF.accent, in: RoundedRectangle(cornerRadius: BF.radius))
        }
        .padding(14)
        .background(BF.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(BF.line))
        .allowsHitTesting(false)
    }

    private func comparisonRow(title: String, value: String, highlight: Bool) -> some View {
        HStack {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            Text(value)
                .font(BF.mono)
                .monospacedDigit()
                .foregroundStyle(highlight ? BF.accent : .secondary)
        }
        .padding(.vertical, 9)
    }

    private func comparisonChip(label: String, count: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(BF.monoSmall)
                .foregroundStyle(.secondary)
            Text(count)
                .font(BF.monoSmall.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(BF.bg, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(BF.line))
    }

    // MARK: - Slide 3: Real RestoreBrowserView File List & Destination Picker

    private var directBrowserPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(BF.accent)
                Text("/NAS/Photos/2026")
                    .font(BF.monoSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("3")
                    .font(BF.monoSmall)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(BF.accent)
                    Text("2026-10")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)

                Divider().overlay(BF.line)

                browserFileRow(icon: "photo", name: "20261014_183210.HEIC", size: "3.4 MB", selected: true)
                Divider().overlay(BF.line)
                browserFileRow(icon: "film", name: "20261014_183512.MOV", size: "48.2 MB", selected: true)
            }
            .background(BF.bg, in: RoundedRectangle(cornerRadius: BF.radius))
            .overlay(RoundedRectangle(cornerRadius: BF.radius).stroke(BF.line))

            HStack(spacing: 6) {
                destinationSegment(title: "restore.destination.photos".localized, active: true)
                destinationSegment(title: "restore.destination.files".localized, active: false)
            }
            .padding(3)
            .background(BF.bg, in: RoundedRectangle(cornerRadius: BF.radius))
            .overlay(RoundedRectangle(cornerRadius: BF.radius).stroke(BF.line))
        }
        .padding(14)
        .background(BF.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(BF.line))
        .allowsHitTesting(false)
    }

    private func browserFileRow(icon: String, name: String, size: String, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.subheadline)
                .foregroundStyle(selected ? BF.accent : .secondary)

            Image(systemName: icon)
                .font(.footnote)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(size)
                    .font(BF.monoSmall)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func destinationSegment(title: String, active: Bool) -> some View {
        Text(title)
            .font(.caption.weight(active ? .semibold : .regular))
            .foregroundStyle(active ? .primary : .secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                active ? BF.surface : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
    }

    // MARK: - Slide 4: Privacy, TOFU & Background Sync (Native Form Rows)

    private var securityAndBackgroundPreview: some View {
        VStack(spacing: 0) {
            securityFeatureRow(
                icon: "key.fill",
                title: "onboarding.slide4.item1.title".localized,
                subtitle: "onboarding.slide4.item1.subtitle".localized,
                tint: BF.protoSFTP
            )
            Divider().overlay(BF.line)
            securityFeatureRow(
                icon: "arrow.triangle.2.circlepath",
                title: "onboarding.slide4.item2.title".localized,
                subtitle: "onboarding.slide4.item2.subtitle".localized,
                tint: BF.protoWebDAV
            )
            Divider().overlay(BF.line)
            securityFeatureRow(
                icon: "checkmark.shield.fill",
                title: "onboarding.slide4.item3.title".localized,
                subtitle: "onboarding.slide4.item3.subtitle".localized,
                tint: BF.ok
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(BF.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(BF.line))
        .allowsHitTesting(false)
    }

    // MARK: - Slide 5: S3 Storage, Share Sheet & Power Tools (Native Form Rows)

    private var s3AndPowerToolsPreview: some View {
        VStack(spacing: 0) {
            securityFeatureRow(
                icon: "externaldrive.badge.icloud",
                title: "onboarding.slide5.item1.title".localized,
                subtitle: "onboarding.slide5.item1.subtitle".localized,
                tint: BF.protoS3
            )
            Divider().overlay(BF.line)
            securityFeatureRow(
                icon: "square.and.arrow.up.fill",
                title: "onboarding.slide5.item2.title".localized,
                subtitle: "onboarding.slide5.item2.subtitle".localized,
                tint: BF.accent
            )
            Divider().overlay(BF.line)
            securityFeatureRow(
                icon: "key.horizontal.fill",
                title: "onboarding.slide5.item3.title".localized,
                subtitle: "onboarding.slide5.item3.subtitle".localized,
                tint: BF.protoSFTP
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(BF.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(BF.line))
        .allowsHitTesting(false)
    }

    private func securityFeatureRow(icon: String, title: String, subtitle: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 11)
    }
}
