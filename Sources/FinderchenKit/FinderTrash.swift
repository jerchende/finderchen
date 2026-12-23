import CoreServices
import Foundation

/// What the Finder answered to a request to move items into the Trash. Only a hint: what really happened is read
/// from the items afterwards.
public enum FinderReply: Equatable, Sendable {
    case done
    /// The user cancelled the system's prompt (-128).
    case cancelled
    /// finderchen may not control the Finder (-1743), or the consent could not be asked for (-1744).
    case notAllowed
    /// No answer within our time limit (-1712 after the limit ran out): the Finder's prompt may still be open.
    case timedOut
    /// The Finder does not run (-600): it never looked at the items.
    case notRunning
    /// Anything else (protected by the system, for example): the code, and the Finder's own text when it gave one.
    case failed(code: Int, text: String?)
}

/// Asks the Finder to move items into the Trash. The Finder asks the system for the release (fingerprint or
/// password) for items the user has no rights for; finderchen cannot do that itself without Apple's Privileged File
/// Operation entitlement. A protocol so that no test reaches the real Finder.
public protocol FinderTrasher: Sendable {
    /// One request for all items, so the user releases them once. Blocks until the Finder answers or the time limit
    /// is over: only called off the main thread.
    func trash(_ urls: [URL]) -> FinderReply
}

/// The real Finder, by Apple Event. Under XCTest nothing is sent: reaching it counts in `reachedUnderTests`, which
/// the test bundles check after every test.
public struct SystemFinder: FinderTrasher {
    static let bundleIdentifier = "com.apple.finder"
    /// The request waits while a person reads the system's prompts and lays a finger on the sensor, perhaps after
    /// fetching the keyboard: five minutes, not the two of AppleScript's default. Longer would hold the Trash of the
    /// volume for nothing when the prompt was overlooked; the items are looked at afterwards in any case.
    public static let timeLimit: TimeInterval = 300

    static let isUnderTests = NSClassFromString("XCTestCase") != nil
    private static let reached = ReachCounter()
    /// How often the real Finder was asked for under XCTest, where nothing is sent.
    static var reachedUnderTests: Int { reached.value }

    private let willAsk: @Sendable () -> Void

    /// `willAsk` is called right before a request goes to the Finder, on the thread of `trash`.
    public init(willAsk: @escaping @Sendable () -> Void = {}) {
        self.willAsk = willAsk
    }

    public func trash(_ urls: [URL]) -> FinderReply {
        guard !Self.isUnderTests else {
            Self.reached.increment()
            return .failed(code: 0, text: nil)
        }
        willAsk()
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let reply = try Self.event(for: urls).sendEvent(options: [.waitForReply, .canInteract], timeout: Self.timeLimit)
            return Self.reply(from: reply)
        } catch {
            return Self.reply(from: error as NSError, waited: ProcessInfo.processInfo.systemUptime - start)
        }
    }

    /// The URL a request names for a path that was checked with `lstat`: exactly its bytes, percent-encoded by hand.
    /// Not `URL(fileURLWithPath:)`: that decomposes "ä" (and may add a slash for a folder, which would make the path
    /// follow a link); `URL(string:)` neither touches the disk nor resolves, standardizes or normalizes anything.
    static func requestURL(forChecked path: String) -> URL {
        var bytes = "file://"
        for byte in path.utf8 {
            if Self.plainBytes.contains(byte) {
                bytes.append(Character(Unicode.Scalar(byte)))
            } else {
                bytes += String(format: "%%%02X", byte)
            }
        }
        // Always valid: every byte outside a small ASCII set is encoded.
        return URL(string: bytes)!
    }

    private static let plainBytes = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/-._~".utf8)

    /// "delete" of the Finder's core suite, the direct object a list of file URL descriptors. Never AppleScript
    /// source: a name with a quote or a line break must not be able to change the request.
    static func event(for urls: [URL]) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEDelete),
            targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        let list = NSAppleEventDescriptor.list()
        // Index 0 appends.
        for url in urls { list.insert(NSAppleEventDescriptor(fileURL: url), at: 0) }
        event.setParam(list, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    /// `waited`: how long the request was on its way. A time-out (-1712) is ours only when our limit ran out;
    /// earlier it is said as any other failure, with its code.
    static func reply(from error: NSError, waited: TimeInterval) -> FinderReply {
        reply(code: error.code, text: nil, ourTimeLimitRanOut: waited >= timeLimit - 1)
    }

    /// A reply can carry the Finder's error as parameters instead of a thrown error. A time-out there is the
    /// Finder's own (one of its requests to another program), never our limit.
    static func reply(from answer: NSAppleEventDescriptor) -> FinderReply {
        let code = answer.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)).map { Int($0.int32Value) } ?? 0
        guard code != 0 else { return .done }
        return reply(
            code: code, text: answer.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue,
            ourTimeLimitRanOut: false)
    }

    private static func reply(code: Int, text: String?, ourTimeLimitRanOut: Bool) -> FinderReply {
        switch code {
        case userCanceledErr: return .cancelled
        case Int(errAEEventNotPermitted), Int(errAEEventWouldRequireUserConsent): return .notAllowed
        case Int(errAETimeout) where ourTimeLimitRanOut: return .timedOut
        case Int(procNotFound): return .notRunning
        default:
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(code: code, text: trimmed?.isEmpty == false ? trimmed : nil)
        }
    }
}

/// A count any thread may raise: how often a test reached something outside the app.
final class ReachCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
