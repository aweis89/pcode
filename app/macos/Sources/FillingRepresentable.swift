import SwiftUI

/// An AppKit view that takes whatever size it is offered, as `Color` does.
///
/// SwiftUI sizes a representable without a `sizeThatFits` from its `fittingSize`, and asks
/// again on every layout pass when the view holds a nested `NSHostingView`. Each time, AppKit
/// adds every constraint in the view's whole subtree to a new Auto Layout engine, only to find
/// that the view is flexible. Adopt this for a representable that fills its frame, above all
/// one with SwiftUI inside it: the sidebar and transcripts spent a quarter of the app's busy
/// main-thread time here.
protocol FillingRepresentable: NSViewRepresentable {}

extension FillingRepresentable {
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSViewType, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}
