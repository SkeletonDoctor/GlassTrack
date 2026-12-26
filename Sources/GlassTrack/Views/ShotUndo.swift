import AppKit
import SwiftUI

/// Undo and redo for the cinematic shot and the cloud's crop and thinning.
/// It watches the values themselves, so every control, drag and key press is covered.
struct ShotUndo: ViewModifier {
    let job: TrackJob
    let viewer: Viewer

    func body(content: Content) -> some View {
        content.onChange(of: viewer.history.now(job, viewer.cinema)) { old, new in
            viewer.history.record(from: old, to: new, job: job, viewer: viewer)
        }
    }
}

@MainActor
@Observable
final class ShotHistory {
    struct Moment: Equatable {
        var job: UUID
        var shot: CloudShot
        var edit: CloudEdit
        var free: CloudCamera?
        var playhead: Double
    }

    private(set) var undoTitle = "Undo"
    private(set) var redoTitle = "Redo"

    @ObservationIgnored private let manager = UndoManager()
    @ObservationIgnored private var settled: Moment?            // set by loading or by undo itself, so not something to undo
    @ObservationIgnored private var last = -Double.infinity
    @ObservationIgnored private var press: UInt32 = 0

    func now(_ job: TrackJob, _ s: CinemaSession) -> Moment {
        Moment(job: job.id, shot: job.shot, edit: job.cloudEdit, free: s.free, playhead: s.playhead)
    }

    /// ⌘Z. Text that is being typed comes first.
    func undo() { step(typing: { $0.canUndo ? $0.undo() : nil }, own: { manager.canUndo ? manager.undo() : nil }) }
    func redo() { step(typing: { $0.canRedo ? $0.redo() : nil }, own: { manager.canRedo ? manager.redo() : nil }) }

    private func step(typing: (UndoManager) -> Void?, own: () -> Void?) {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView, let m = text.undoManager, typing(m) != nil { return }
        if own() == nil { NSSound.beep() }
        retitle()
    }

    private func retitle() { (undoTitle, redoTitle) = (manager.canUndo ? manager.undoMenuItemTitle : "Undo", manager.canRedo ? manager.redoMenuItemTitle : "Redo") }

    /// The values as they are now didn't come from the user.
    func settle(_ job: TrackJob, _ s: CinemaSession) { settled = now(job, s) }

    func record(from old: Moment, to new: Moment, job: TrackJob, viewer: Viewer) {
        if old.job != new.job { manager.removeAllActions(); retitle(); last = -.infinity; return }
        if let s = settled {
            settled = nil
            if s.shot == new.shot, s.edit == new.edit, s.free == new.free { last = -.infinity; return }
        }
        // Moving along the shot, or leaving a loose view by doing so, is not an edit.
        guard old.shot != new.shot || old.edit != new.edit || (old.free != new.free && new.free != nil) else { return }

        // One drag, or one flight, is one step.
        let time = CACurrentMediaTime(), pressed = NSEvent.pressedMouseButtons != 0
        let presses = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        let sameKind = old.shot.move == new.shot.move && old.shot.keys.count == new.shot.keys.count
        let goesOn = sameKind && presses == press && (pressed || time - last < 0.5)
        // Adding a keyframe or choosing a move is a step of its own, however soon the next change follows.
        (last, press) = sameKind ? (time, presses) : (-.infinity, .max)
        if !goesOn { register(old, name(old, new), job, viewer); retitle() }
    }

    private func register(_ m: Moment, _ name: String, _ job: TrackJob, _ viewer: Viewer) {
        manager.registerUndo(withTarget: self) { [weak job, weak viewer] h in
            MainActor.assumeIsolated {
                guard let job, let viewer, job.id == m.job else { return }
                h.register(h.now(job, viewer.cinema), name, job, viewer)
                h.restore(m, job, viewer)
            }
        }
        manager.setActionName(name)
    }

    private func restore(_ m: Moment, _ job: TrackJob, _ viewer: Viewer) {
        var shot = m.shot, free = m.free
        // The cloud may have been built again since; positions then have to be carried over.
        if let f = job.shot.frame, f != shot.frame { shot.fit(to: f); free = nil }
        let camera = shot != job.shot || free != viewer.cinema.free
        viewer.cinema.restore(shot, free: free, playhead: m.playhead, job: job)
        job.cloudEdit = m.edit
        if camera, viewer.canvas != .cinema, viewer.available(for: job).contains(.cinema) { viewer.show(.cinema) }
        settle(job, viewer.cinema)
    }

    private func name(_ a: Moment, _ b: Moment) -> String {
        if a.edit != b.edit { return "Crop and Thinning" }
        if a.shot.seconds != b.shot.seconds, a.shot.move == b.shot.move { return "Length" }
        if a.shot.style != b.shot.style { return "Look" }
        if a.shot.keys.count != b.shot.keys.count { return b.shot.keys.count > a.shot.keys.count ? "Add Keyframe" : "Delete Keyframe" }
        if a.free != b.free || a.shot.camera != b.shot.camera || a.shot.keys != b.shot.keys { return "Camera Change" }
        if a.shot.move != b.shot.move { return "Camera Move" }
        return "Shot Settings"
    }
}
