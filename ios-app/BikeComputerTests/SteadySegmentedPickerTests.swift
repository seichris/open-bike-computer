import SwiftUI
import UIKit

/// Replays, on a real `UISegmentedControl` (Mac Catalyst), the order of events
/// that lost quick taps in Create a Route: the finger lifts and the control
/// shows the tapped segment, the panel redraws because a route starts or
/// finishes calculating, and only then the control reports the tap.
@main
@MainActor
struct SteadySegmentedPickerTests {
    static var checks = 0

    static func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        checks += 1
    }

    static func main() {
        var mode = "Road"
        var reports: [String] = []
        let selection = Binding(get: { mode }, set: { mode = $0; reports.append($0) })
        let picker = SteadySegmentedPicker(
            selection: selection, options: ["Road", "Gravel", "Walk"], title: { "\($0) mode" }
        )
        let coordinator = picker.makeCoordinator()
        let segments = coordinator.makeControl(titles: picker.options.map(picker.title))
        func redraw() { coordinator.update(segments, selection: selection) }

        redraw()
        check((0..<segments.numberOfSegments).map { segments.titleForSegment(at: $0) } ==
            ["Road mode", "Gravel mode", "Walk mode"] && segments.selectedSegmentIndex == 0 && reports.isEmpty,
            "The segments show the options and the selection")

        for (index, tapped) in [(2, "Walk"), (1, "Gravel"), (0, "Road")] {
            segments.selectedSegmentIndex = index
            redraw()
            check(segments.selectedSegmentIndex == index, "A redraw before the report keeps the tapped segment")
            segments.sendActions(for: .valueChanged)
            check(mode == tapped && reports.last == tapped, "The tapped mode is chosen, not the one before it")
        }
        check(reports == ["Walk", "Gravel", "Road"], "Each tap is reported once")

        // The second tap lands before the first one's redraw.
        segments.selectedSegmentIndex = 2
        segments.sendActions(for: .valueChanged)
        segments.selectedSegmentIndex = 1
        redraw()
        segments.sendActions(for: .valueChanged)
        redraw()
        check(mode == "Gravel" && segments.selectedSegmentIndex == 1,
            "The first tap's redraw leaves the second tap alone")

        mode = "Walk"
        redraw()
        check(segments.selectedSegmentIndex == 2 && reports.last == "Gravel",
            "A mode set elsewhere moves the segments without a report")
        print("SteadySegmentedPickerTests passed (\(checks) checks)")
    }
}
