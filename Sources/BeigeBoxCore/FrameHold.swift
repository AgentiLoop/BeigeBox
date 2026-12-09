/// When the live window takes a new picture of a guest that is drawing.
///
/// The guest paints a large redraw over several of its frames, and a picture taken in the
/// middle shows it half done. So a picture is not taken while the guest is still drawing:
/// the window keeps the last one until the guest stops, and then shows the finished redraw
/// in one step. A guest that never stops — scrolling, a game — must still be seen, so a
/// picture is held back for `longest` seconds at most and then taken as it stands.
public struct FrameHold {
    /// The longest a picture is held back, in seconds. Zero never holds one.
    public let longest: Double
    /// When the picture now held back was first asked for.
    private var since: Double?

    public init(longest: Double) { self.longest = longest }

    /// Whether to take the picture now. `drawing` says the guest was still drawing when it
    /// was asked for; `now` is host time in seconds.
    public mutating func takes(drawing: Bool, now: Double) -> Bool {
        guard drawing, longest > 0 else { since = nil; return true }
        guard let since else { self.since = now; return false }
        guard now - since >= longest else { return false }
        self.since = nil
        return true
    }
}
