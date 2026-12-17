import AppKit
import FinderchenKit

/// Closed from the decision to quit on: no new job, reception or rename field starts. "Weiter kopieren" opens it again.
@MainActor
final class QuitGate {
    private(set) var isClosed = false

    func close() { isClosed = true }
    func open() { isClosed = false }
}

/// Answers the system's question whether the app may quit. With nothing going on at once. Otherwise an open rename
/// field is committed and everything that runs gets a second to end; what is still left after that is named in a
/// question of its own, outside the line of job questions. The system gets exactly one answer per question, whatever
/// happens meanwhile: jobs that end, a second ⌘Q, a question of a job, a drive that hangs.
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

    /// `applicationShouldTerminate`.
    func shouldTerminate() -> NSApplication.TerminateReply {
        switch phase {
        case .idle:
            break
        case .asking:
            // A second ⌘Q: the question comes to the front; the first request keeps waiting for its answer.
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
        case .settling, .asking:
            if busy().isEmpty { quit() }
        case .ending:
            let left = busy()
            if cancelled, left.jobs.isEmpty, left.receptions == 0 { quit() }
        case .idle, .done:
            break
        }
    }

    private func ask() {
        let left = busy()
        guard !left.jobs.isEmpty || left.receptions > 0 else {
            // Only renames that wait for their answer: the center's job would be in `jobs`, so they are as good as done.
            quit()
            return
        }
        phase = .asking
        let running = Self.running(left.jobs, receptions: left.receptions, kind: kind)
        let content = DialogContent(
            title: Strings.quitQuestion(running), detail: nil,
            buttons: [
                DialogContent.Button(title: Strings.cancelAndQuit, choice: .quit, isDestructive: true),
                DialogContent.Button(title: Strings.keepGoing(running), choice: .keepGoing, isDefault: true, isCancel: true),
            ])
        let current = round
        question = services.dialogs.presenter.present(content, on: nil) { [weak self] answer in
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

    /// Receptions end with our folder removed, every job is cancelled; the answer comes when they have, at the latest
    /// after `endLimit`.
    private func end() {
        phase = .ending
        cancelled = false
        let current = round
        services.dialogs.answerAll()
        for entry in services.receptions.entries { entry.finish() }
        let center = services.operations
        Task { @MainActor [weak self] in
            await center.cancelAll()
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

    /// Copies only, moves only, or anything else (receptions, trash, undo, a mix).
    static func running(_ jobs: [OperationCenter.Job], receptions: Int, kind: (Int) -> JobKind?) -> Strings.Running {
        guard receptions == 0, !jobs.isEmpty else { return .other }
        let kinds: [JobKind] = jobs.map { job in
            if let known = kind(job.id) { return known }
            switch job.action {
            case .copy: return .transfer(.copy)
            case .move: return .transfer(.move)
            default: return .trash
            }
        }
        if kinds.allSatisfy({ $0 == .transfer(.copy) }) { return .copying }
        if kinds.allSatisfy({ $0 == .transfer(.move) }) { return .moving }
        return .other
    }
}
