import AppKit

/// Two-way clipboard sync. Polls the local `NSPasteboard.general.changeCount` (the system posts
/// no change notification, so polling is the only option); local changes are pushed to the peer via
/// `onLocalChange`, and peer content is written locally with `applyRemote`.
///
/// **Loop prevention**: after writing received content, record the resulting changeCount and skip
/// it when polling (don't push it back); identical content is skipped too. Plain text only (covers
/// most use); images/files may come later.
///
/// **Threading**: everything runs on the **main thread** (NSPasteboard requires it). Callers of
/// `applyRemote` from network callbacks must hop to the main thread.
final class ClipboardSync {
    /// Local clipboard changed (the user copied something here) → push the text to the peer.
    var onLocalChange: ((String) -> Void)?

    private let pb = NSPasteboard.general
    private var lastChangeCount: Int
    /// The last synced text (sent to or written from the peer). **Content-based loop prevention**,
    /// more robust than changeCount: if the clipboard equals the last synced content, never push it
    /// again (rules out A→B→A loops).
    private var lastSyncedText: String?
    private var timer: Timer?

    init() { lastChangeCount = pb.changeCount }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.5, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        t.tolerance = 0.1   // polling needs no exact cadence; let the system coalesce timers (saves power)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    @objc private func poll() {
        let cc = pb.changeCount
        guard cc != lastChangeCount else { return }
        lastChangeCount = cc
        guard let s = pb.string(forType: .string), !s.isEmpty else { return }
        if s == lastSyncedText { return }   // same as last synced → echo or duplicate, don't push
        lastSyncedText = s
        onLocalChange?(s)
    }

    /// Peer clipboard text received → write it locally (call on the main thread). If identical, just record it, don't rewrite.
    func applyRemote(_ text: String) {
        lastSyncedText = text               // mark as synced → poll won't push it back
        if pb.string(forType: .string) == text { return }
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChangeCount = pb.changeCount
    }
}
