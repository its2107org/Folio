import SwiftUI
import UIKit

enum ScreenLight {
    static var screen: UIScreen? { (UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)?.screen }
    static var brightness: Double {
        get { Double(screen?.brightness ?? 0.5) }
        set { screen?.brightness = CGFloat(newValue) }
    }
}

/// Text size, typeface, colours and everything that makes reading easy on the eyes.
struct AppearanceSheet: View {
    @Bindable var model: ReaderModel
    @State private var brightness = ScreenLight.brightness
    @State private var showMore = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                sizeRow
                fontRow
                themeRow
                lightSection
                DisclosureGroup(isExpanded: $showMore) {
                    moreOptions.padding(.top, 10)
                } label: {
                    Text("Layout").font(.subheadline.weight(.semibold))
                }
                .padding(14)
                .background(.thinMaterial, in: .rect(cornerRadius: 18))
            }
            .padding(.horizontal, 18)
            .padding(.top, 22)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
        .presentationBackground(.regularMaterial)
    }

    private var sizeRow: some View {
        HStack(spacing: 0) {
            Button { step(-1) } label: {
                Text("A").font(.system(size: 15, weight: .medium)).frame(maxWidth: .infinity, minHeight: 46)
            }
            .disabled(model.settings.fontSize <= ReaderSettings.sizes.first!)
            Divider().frame(height: 26)
            Button { step(1) } label: {
                Text("A").font(.system(size: 24, weight: .medium)).frame(maxWidth: .infinity, minHeight: 46)
            }
            .disabled(model.settings.fontSize >= ReaderSettings.sizes.last!)
        }
        .buttonStyle(.plain)
        .background(.thinMaterial, in: .rect(cornerRadius: 16))
        .overlay(alignment: .bottom) {
            Text("\(model.totalPages) pages · \(Int(model.settings.fontSize)) pt")
                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                .offset(y: 16)
        }
        .padding(.bottom, 10)
    }

    private func step(_ d: Int) {
        let sizes = ReaderSettings.sizes
        let i = sizes.firstIndex { $0 >= model.settings.fontSize } ?? 6
        let j = max(0, min(sizes.count - 1, i + d))
        model.settings.fontSize = sizes[j]
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private var fontRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(ReaderFont.all) { font in
                    let selected = model.settings.fontID == font.id
                    Button {
                        model.settings.fontID = font.id
                        model.settings.publisherStyles = font.id == "publisher"
                    } label: {
                        VStack(spacing: 4) {
                            Text("Ag").font(font.preview(size: 26))
                            Text(font.name).font(.caption2).lineLimit(1)
                        }
                        .frame(width: 84, height: 72)
                        .background(selected ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.thinMaterial), in: .rect(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private var themeRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ForEach(ReaderTheme.all) { theme in
                    let selected = (model.isDark && model.settings.autoNight ? model.settings.nightThemeID : model.settings.themeID) == theme.id
                    Button {
                        if model.isDark && model.settings.autoNight { model.settings.nightThemeID = theme.id }
                        else { model.settings.themeID = theme.id }
                    } label: {
                        ZStack {
                            Circle().fill(theme.bg)
                            Text("Aa").font(.system(size: 13, weight: .semibold, design: .serif)).foregroundStyle(theme.fg)
                        }
                        .frame(width: 40, height: 40)
                        .overlay(Circle().strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 2.5 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(theme.name)
                }
            }
            .frame(maxWidth: .infinity)
            Toggle(isOn: $model.settings.autoNight) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Switch to night colours automatically").font(.subheadline)
                    Text("Follows your phone's dark mode, so it changes at sunset if you've set that up.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(.thinMaterial, in: .rect(cornerRadius: 18))
    }

    private var lightSection: some View {
        VStack(spacing: 14) {
            sliderRow(icon: "sun.min", iconEnd: "sun.max", label: "Brightness", value: Binding(get: { brightness }, set: {
                brightness = $0
                ScreenLight.brightness = $0
            }), range: 0...1)
            sliderRow(icon: "moon", iconEnd: "moon.fill", label: "Dim further", value: $model.settings.dim, range: 0...1)
            sliderRow(icon: "thermometer.snowflake", iconEnd: "thermometer.sun.fill", label: "Warmth", value: $model.settings.warmth, range: 0...1)
        }
        .padding(14)
        .background(.thinMaterial, in: .rect(cornerRadius: 18))
        .onAppear { brightness = ScreenLight.brightness }
    }

    private func sliderRow(icon: String, iconEnd: String, label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
                Slider(value: value, in: range)
                Image(systemName: iconEnd).foregroundStyle(.secondary).frame(width: 22)
            }
        }
    }

    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepperRow("Line spacing", value: $model.settings.lineSpacing, options: [1.25, 1.35, 1.5, 1.65, 1.8, 2.0],
                       labels: ["Tight", "Snug", "Normal", "Relaxed", "Loose", "Double"])
            stepperRow("Margins", value: $model.settings.margin, options: [0.6, 0.8, 1.0, 1.3, 1.6],
                       labels: ["Narrow", "Slim", "Normal", "Wide", "Widest"])
            Toggle("Justify text", isOn: $model.settings.justify)
            Toggle("Hyphenate long words", isOn: $model.settings.hyphenate)
            Toggle("Bolder text", isOn: $model.settings.boldText)
            Toggle("Use the book's own fonts and spacing", isOn: $model.settings.publisherStyles)
            if UIDevice.current.userInterfaceIdiom == .pad {
                Toggle("Two pages side by side when wide", isOn: $model.settings.twoPagesOnWideScreens)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Page turn").font(.subheadline)
                Picker("Page turn", selection: $model.settings.pageTurn) {
                    ForEach(PageTurn.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .font(.subheadline)
    }

    private func stepperRow(_ title: String, value: Binding<Double>, options: [Double], labels: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            Picker(title, selection: Binding(get: {
                options.min { abs($0 - value.wrappedValue) < abs($1 - value.wrappedValue) } ?? options[0]
            }, set: { value.wrappedValue = $0 })) {
                ForEach(Array(options.enumerated()), id: \.offset) { i, v in Text(labels[i]).tag(v) }
            }
            .pickerStyle(.segmented)
        }
    }
}
