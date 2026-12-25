import SwiftUI

/// A labelled setting: title, optional explanation, control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    var note: String?
    @ViewBuilder var control: Control

    init(_ title: String, note: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title; self.note = note; self.control = control()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(title).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                control.labelsHidden()
            }
            .frame(minHeight: 24)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

struct ToggleRow: View {
    let title: String
    var note: String?
    @Binding var isOn: Bool
    init(_ title: String, note: String? = nil, isOn: Binding<Bool>) { self.title = title; self.note = note; _isOn = isOn }
    var body: some View {
        SettingRow(title, note: note) { Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.small) }
    }
}

struct StepperRow: View {
    let title: String
    var note: String?
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var text: (Int) -> String = { "\($0)" }
    var body: some View {
        SettingRow(title, note: note) {
            HStack(spacing: 6) {
                Text(text(value)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize()
                Stepper(title, value: $value, in: range, step: step)
            }
        }
    }
}

struct MenuRow<Value: Hashable & Identifiable>: View {
    let title: String
    var note: String?
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String
    var body: some View {
        SettingRow(title, note: note) {
            Picker(title, selection: $selection) { ForEach(options) { Text(label($0)).tag($0) } }
                .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
        }
    }
}

struct SliderRow: View {
    let title: String
    var note: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(title); Spacer(); Text(text).foregroundStyle(.secondary).monospacedDigit() }
            Slider(value: $value, in: range) { Text(title) }.labelsHidden().controlSize(.small)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// A list of presets with icon, name and one line of explanation.
struct PresetList<Value: Hashable & Identifiable>: View {
    @Binding var selection: Value
    let options: [Value]
    let info: (Value) -> (title: String, subtitle: String, symbol: String)

    var body: some View {
        VStack(spacing: 2) {
            ForEach(options) { v in
                let on = selection == v, i = info(v)
                Button { withAnimation(.snappy) { selection = v } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: i.symbol).frame(width: 20).foregroundStyle(on ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(i.title)
                            Text(i.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if on { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6).rowHighlight(on)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.horizontal, -8)
    }
}

/// A track with two handles that keep part of a 0…1 range.
struct RangeRow: View {
    let title: String
    @Binding var low: Float
    @Binding var high: Float
    @State private var dragging: Int?

    var body: some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 48, alignment: .leading)
            GeometryReader { g in
                let w = g.size.width - 14
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.14)).frame(height: 4)
                    Capsule().fill(Theme.accent).frame(width: max(0, CGFloat(high - low) * w), height: 4).offset(x: CGFloat(low) * w + 7)
                    ForEach([0, 1], id: \.self) { i in
                        Circle().fill(.white).frame(width: 14, height: 14).shadow(radius: 1).offset(x: CGFloat(i == 0 ? low : high) * w)
                    }
                }
                .frame(maxHeight: .infinity).contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let t = Float(max(0, min(1, (v.location.x - 7) / w)))
                    if dragging == nil { dragging = abs(t - low) < abs(t - high) || (low == high && t < low) ? 0 : 1 }
                    if dragging == 0 { low = min(t, high - 0.02) } else { high = max(t, low + 0.02) }
                }.onEnded { _ in dragging = nil })
            }
            .frame(height: 20)
        }
        .accessibilityRepresentation {
            Slider(value: $low, in: 0...1) { Text("\(title), start") }
            Slider(value: $high, in: 0...1) { Text("\(title), end") }
        }
    }
}

/// A headed block inside a panel.
struct PanelSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Rule: View { var body: some View { Divider().opacity(0.5) } }

struct ValueRow: View {
    let title: String, value: String
    init(_ title: String, _ value: String) { self.title = title; self.value = value }
    var body: some View {
        HStack { Text(title).foregroundStyle(.secondary); Spacer(); Text(value).monospacedDigit().fontWeight(.medium) }
            .accessibilityElement(children: .combine)
    }
}

/// A row that opens to show more settings.
struct MoreRow<Content: View>: View {
    let title: String
    @Binding var open: Bool
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { withAnimation(.smooth(duration: 0.25)) { open.toggle() } } label: {
                HStack {
                    Text(title).font(.callout.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary).rotationEffect(.degrees(open ? 90 : 0))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open { content.transition(.opacity) }
        }
    }
}
