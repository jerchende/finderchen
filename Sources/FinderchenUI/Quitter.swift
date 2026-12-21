import AppKit
import FinderchenKit

/// Closed from the decision to quit on: no new job, reception or rename field starts, and no trash job hands anything
/// to the Finder. "Weiter kopieren" opens it again. Read off the main thread too, by the trash jobs.
final class QuitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func close() { set(true) }
    func open() { set(false) }

    private func set(_ value: Bool) {
        lock.lock()
        closed = value
        lock.unlock()
    }
}

/// Answers the system's question whether the app may quit. With nothing going on at once. Otherwise an open rename
/// field is committed and everything that runs gets a second to end; what is still left after that is named in a
/// question of its own, outside the line of job questions. The system gets exactly one answer per question, whatever
/// happens meanwhile: jobs that end, a second ⌘Q, a question of a job, a drive that hangs.
///
/// While the system waits for the answer (`.terminateLater`), AppKit does not ask again on a second ⌘Q: it would
/// quit at once. `FinderchenApplication.terminate` asks `interceptsTerminate()` first, so that a second ⌘Q only
/// brings the question to the front.
@MainActor
final class Quitter {
    enum Phase: Equatable {
        case idle
        /// Waits up to `settleTime` for what runs.
        case settling
        /// The question is on screen.
        case asking
        /// "Abbrechen und beenden": receptions end, jobs are cancelled; at most `endLimit`.
        case ending
        /// The system has its answer to quit.
        case done
    }

    struct Busy {
        var jobs: [OperationCenter.Job]
        var receptions: Int
        /// Rename fields open or committed and not answered yet.
        var renames: Int

        var isEmpty: Bool { jobs.isEmpty && receptions == 0 && renames == 0 }
        /// What keeps the app and is named in the question. A rename that waits for its answer is a job of the
        /// center itself, so the session alone keeps nothing.
        var keepsApp: Bool { !jobs.isEmpty || receptions > 0 }
    }

    private(set) var phase = Phase.idle
    var settleTime: TimeInterval = 1
    var endLimit: TimeInterval = 5
    /// The answer to the system; tests record it.
    var reply: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// Runs a block once after a delay; never a repeating timer.
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { block() } }
    }

    private let services: Services
    private let busy: () -> Busy
    private let commitRenames: () -> Void
    private let kind: (Int) -> JobKind?
    private var question: DialogHandle?
    /// Tells a late single shot of an earlier round from one of this round.
    private var round = 0
    private var cancelled = false

    init(services: Services, busy: @escaping () -> Busy, commitRenames: @escaping () -> Void) {
        self.services = services
        self.busy = busy
        self.commitRenames = commitRenames
        let dialogs = services.dialogs
        kind = { [weak dialogs] in dialogs?.kind(of: $0) }
    }

    /// A request to quit (⌘Q, the menu) before AppKit acts on it. True while an earlier request waits for its
    /// answer: then this one only brings the question to the front, if there is one, and nothing else happens.
    func interceptsTerminate() -> Bool {
        switch phase {
        case .idle, .done:
            return false
        case .asking:
            question?.bringToFront()
            return true
        case .settling, .ending:
            return true
        }
    }

    /// `applicationShouldTerminate`.
    func shouldTerminate() -> NSApplication.TerminateReply {
        switch phase {
        case .idle:
            break
        case .asking:
            // Not asked by AppKit while an answer is pending (see the type); kept safe should that change.
            question?.bringToFront()
            return .terminateCancel
        case .settling, .ending:
            return .terminateCancel
        case .done:
            return .terminateNow
        }
        guard !busy().isEmpty else {
            phase = .done
            return .terminateNow
        }
        round += 1
        let current = round
        phase = .settling
        // The rename commits first: its job is let through, then nothing new starts.
        commitRenames()
        services.quitGate.close()
        schedule(settleTime) { [weak self] in
            guard let self, self.round == current, self.phase == .settling else { return }
            self.ask()
        }
        // Not from inside the system's call: the answer comes later in any case.
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.changed() } }
        return .terminateLater
    }

    /// Jobs, receptions or renames changed.
    func changed() {
        switch phase {
        case .settling:
            if busy().isEmpty { quit() }
        case .asking:
            if !busy().keepsApp { quit() }
        case .ending:
            let left = busy()
            if cancelled, left.jobs.isEmpty, left.receptions == 0 { quit() }
        case .idle, .done:
            break
        }
    }

    private func ask() {
        let left = busy()
        guard left.keepsApp else {
            quit()
            return
        }
        phase = .asking
        let running = Self.running(left.jobs, receptions: left.receptions, kind: kind)
        let current = round
        question = services.dialogs.presenter.present(Self.question(running), on: nil) { [weak self] answer in
            guard let self, self.round == current, self.phase == .asking else { return }
            self.answered(answer.choice)
        }
        services.dialogs.askForAttention()
    }

    private func answered(_ choice: DialogChoice) {
        question?.close()
        question = nil
        if choice == .quit {
            end()
            return
        }
        // Everything stays as it was.
        phase = .idle
        services.quitGate.open()
        reply(false)
    }

    /// Receptions are finished: what has arrived is placed by their hand-off, which is never cancelled (a taken name
    /// keeps both, see `DialogQueue.answerAll`), and our folders go. Every other job is cancelled. The answer comes
    /// when all of them have ended, at the latest after `endLimit`: only then, with a drive that hangs, may received
    /// files stay behind in our folder.
    private func end() {
        phase = .ending
        cancelled = false
        let current = round
        services.dialogs.answerAll()
        for entry in services.receptions.entries { entry.finish() }
        let center = services.operations
        let dialogs = services.dialogs
        Task { @MainActor [weak self] in
            await center.cancelAll(keeping: { [weak dialogs] in dialogs?.kind(of: $0.id) == .transfer(.receive) })
            guard let self, self.round == current, self.phase == .ending else { return }
            self.cancelled = true
            self.changed()
        }
        schedule(endLimit) { [weak self] in
            guard let self, self.round == current, self.phase == .ending else { return }
            self.quit()
        }
    }

    private func quit() {
        guard phase != .done, phase != .idle else { return }
        question?.close()
        question = nil
        phase = .done
        reply(true)
    }

    /// Copies only, moves only, packing only, unpacking only, or anything else (receptions, trash, undo, a mix).
    /// The question before quitting while something runs.
    static func question(_ running: Strings.Running) -> DialogContent {
        DialogContent(
            title: Strings.quitQuestion(running), detail: nil,
            buttons: [
                DialogContent.Button(title: Strings.cancelAndQuit, choice: .quit, isDestructive: true),
                DialogContent.Button(title: Strings.keepGoing(running), choice: .keepGoing, isDefault: true, isCancel: true),
            ])
    }

    static func running(_ jobs: [OperationCenter.Job], receptions: Int, kind: (Int) -> JobKind?) -> Strings.Running {
        guard receptions == 0, !jobs.isEmpty else { return .other }
        let kinds: [JobKind] = jobs.map { job in
            if let known = kind(job.id) { return known }
            switch job.action {
            case .copy: return .transfer(.copy)
            case .move: return .transfer(.move)
            case .pack: return .pack
            case .unpack: return .unpack
            default: return .trash
            }
        }
        if kinds.allSatisfy({ $0 == .transfer(.copy) }) { return .copying }
        if kinds.allSatisfy({ $0 == .transfer(.move) }) { return .moving }
        if kinds.allSatisfy({ $0 == .pack }) { return .packing }
        if kinds.allSatisfy({ $0 == .unpack }) { return .unpacking }
        return .other
    }
}
