import SwiftUI
import UIKit

/// Segments that keep a tap while the views around them redraw.
///
/// `UISegmentedControl` shows the tapped segment when the finger lifts, but
/// reports it one frame later. SwiftUI's segmented `Picker` writes its
/// selection into the control on every update, so an update in that frame puts
/// the old segment back and the tap is lost. Isolating the picker in its own
/// `Equatable` view is not enough: on iOS 27 a touch can update it without any
/// redraw around it. Here the control is only written to when the selection
/// itself changed.
struct SteadySegmentedPicker<Value: Hashable>: UIViewRepresentable {
    @Binding var selection: Value
    /// Fixed for the life of the control.
    let options: [Value]
    let title: (Value) -> String

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection, options: options)
    }

    func makeUIView(context: Context) -> UISegmentedControl {
        context.coordinator.makeControl(titles: options.map(title))
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.update(control, selection: $selection)
    }

    /// As wide as offered and one segment high, like the segmented `Picker`.
    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView control: UISegmentedControl,
        context: Context
    ) -> CGSize? {
        let ideal = control.intrinsicContentSize
        return CGSize(width: proposal.width ?? ideal.width, height: ideal.height)
    }

    @MainActor
    final class Coordinator {
        private var selection: Binding<Value>
        private let options: [Value]
        /// The selection last written to the control or reported by it.
        private var known: Value?

        init(selection: Binding<Value>, options: [Value]) {
            self.selection = selection
            self.options = options
        }

        func makeControl(titles: [String]) -> UISegmentedControl {
            let control = UISegmentedControl(items: titles)
            control.addAction(UIAction { [weak self, weak control] _ in
                guard let self, let control,
                      self.options.indices.contains(control.selectedSegmentIndex) else { return }
                let value = self.options[control.selectedSegmentIndex]
                self.known = value
                self.selection.wrappedValue = value
            }, for: .valueChanged)
            return control
        }

        /// Runs on every redraw. A tapped segment the control has not reported
        /// yet stays selected, because the selection is still the known one.
        func update(_ control: UISegmentedControl, selection: Binding<Value>) {
            self.selection = selection
            let value = selection.wrappedValue
            guard value != known else { return }
            known = value
            control.selectedSegmentIndex = options.firstIndex(of: value) ?? UISegmentedControl.noSegment
        }
    }
}
