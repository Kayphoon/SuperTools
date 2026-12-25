import Foundation

/// Decides what to do about the fallback icon. No side effects and no clock of
/// its own, so every sequence can be tested.
///
/// The rule of macOS 27.3 this is built around (found by Disbar): MenuBarAgent
/// ignores Control Center's list when an icon is created and only removes the
/// icon when its entry changes from allowed to not allowed afterwards. So
///
/// - while there is no icon, the entry is left allowed ("armed") and is set to
///   not allowed as soon as the log shows that the icon was created. That single
///   change usually lands before the icon is drawn;
/// - an icon that is already there needs a flip: allowed, then not allowed.
struct OverrideIconTracker {
    /// Whether the icon exists and shows, as far as Accessibility can tell.
    enum Presence: Equatable {
        /// AXVisualSupportAgent has no icon at all.
        case absent
        /// It has one, but the menu bar does not show it.
        case hidden
        case visible
        /// No Accessibility access, or no clear answer.
        case unknown
    }

    enum Timer: Hashable {
        /// Registration was logged but the creation line never came.
        case creation
        /// The owner said it shows its icon but MenuBarAgent never registered it.
        case registration
        /// The owner took its icon away; arming earlier would bring it back.
        case arm
        /// Look at the menu bar again.
        case look
        case flip
    }

    enum Action: Equatable {
        case setAllowed(Bool)
        case flip
        case look
        case schedule(Timer, after: TimeInterval)
        case cancel(Timer)
    }

    static let creationDelay: TimeInterval = 0.5
    static let registrationDelay: TimeInterval = 5
    static let armDelay: TimeInterval = 0.4
    /// MenuBarAgent finishes setting up a new icon before it is flipped away.
    static let flipDelay: TimeInterval = 0.5
    static let settleDelay: TimeInterval = 2
    /// Flips that did not visibly help are repeated at growing distances.
    static let flipBackoff: [TimeInterval] = [10, 30, 120, 300]
    /// More flips than this within a minute mean the icon keeps coming back.
    static let flipLimitPerMinute = 4

    /// The entry is allowed on purpose, waiting for the next icon.
    private(set) var isArmed = false
    private(set) var isAttached = false
    private var lastIcon: String?
    private var expectsCreation = false
    private var lastDisallowed: TimeInterval = -.infinity
    private var nextFlip: TimeInterval = -.infinity
    private var failedFlips = 0
    private var recentFlips: [TimeInterval] = []
    /// The stream just attached: an icon from before may be showing.
    private var isFirstLook = false

    // MARK: - Log

    /// `time` is when the line was read, which can be well before it is handled:
    /// a flip in progress holds the queue.
    mutating func handle(_ event: OverrideLogEvent, at time: TimeInterval) -> [Action] {
        switch event {
        case .attached:
            isAttached = true
            isFirstLook = true
            return [.look]
        case .iconRegistered(let scene, let agent, let isSnapshot):
            let icon = "\(agent)/\(scene)"
            guard icon != lastIcon else { return [] }
            lastIcon = icon
            // Allowing the entry during a flip registers scenes too, and the end of
            // the flip already covered them.
            if time <= lastDisallowed || (isSnapshot && time < lastDisallowed + Self.settleDelay) { return [] }
            expectsCreation = true
            return [.cancel(.arm), .cancel(.registration), .schedule(.creation, after: Self.creationDelay)]
        case .statusItemCreated:
            guard expectsCreation else { return [] }
            return [.cancel(.creation)] + iconAppeared(at: time)
        case .iconShownByOwner:
            return isArmed ? [.cancel(.arm), .schedule(.registration, after: Self.registrationDelay)]
                : [.cancel(.arm), .schedule(.look, after: Self.settleDelay)]
        case .iconRemovedByOwner:
            expectsCreation = false
            return [.cancel(.creation), .cancel(.registration), .cancel(.flip), .schedule(.arm, after: Self.armDelay)]
        case .iconUnregistered, .allowlistChanged, .liveActivityActive:
            return []
        }
    }

    /// New icons can no longer be noticed, so the entry must not stay allowed.
    mutating func streamLost(at time: TimeInterval) -> [Action] {
        isAttached = false
        expectsCreation = false
        var actions: [Action] = [.cancel(.arm), .cancel(.creation), .cancel(.registration)]
        if isArmed { actions.append(disarm(at: time)) }
        return actions
    }

    // MARK: - Timers and looks

    mutating func fired(_ timer: Timer, at time: TimeInterval) -> [Action] {
        switch timer {
        case .creation:
            return expectsCreation ? iconAppeared(at: time) : []
        case .registration:
            return isArmed ? iconAppeared(at: time) : []
        case .arm:
            return arm()
        case .look:
            return [.look]
        case .flip:
            return requestFlip(at: time)
        }
    }

    mutating func saw(_ presence: Presence, at time: TimeInterval) -> [Action] {
        let mayFlipBlind = isFirstLook || (1...2).contains(failedFlips)
        isFirstLook = false
        switch presence {
        case .absent:
            return arm()
        case .visible:
            // It was created without a line in the log.
            if isArmed { return iconAppeared(at: time) }
            // Just disallowed: give MenuBarAgent the time to drop it.
            if time < lastDisallowed + Self.settleDelay { return [.schedule(.look, after: Self.settleDelay)] }
            return requestFlip(at: time)
        case .hidden:
            return []
        case .unknown:
            // Without Accessibility only the log tells. Try a few times, not forever:
            // a flip can show a hidden icon for a moment.
            return mayFlipBlind ? requestFlip(at: time) : []
        }
    }

    // MARK: - Flips

    /// An icon is there although the entry was not armed.
    mutating func requestFlip(at time: TimeInterval) -> [Action] {
        guard !isArmed else { return [] }
        guard time >= nextFlip else { return [.schedule(.flip, after: nextFlip - time)] }
        return [.flip]
    }

    /// `removed`: true if the icon is confirmed gone, false if it is confirmed
    /// still there, `nil` if neither the log nor Accessibility could tell.
    mutating func flipped(removed: Bool?, at time: TimeInterval) -> [Action] {
        lastDisallowed = time
        expectsCreation = false
        recentFlips = recentFlips.filter { time - $0 < 60 } + [time]
        if recentFlips.count >= Self.flipLimitPerMinute {
            nextFlip = time + (Self.flipBackoff.last ?? 300)
            return []
        }
        guard removed == false else {
            failedFlips = 0
            nextFlip = time + Self.settleDelay
            return []
        }
        nextFlip = time + Self.flipBackoff[min(failedFlips, Self.flipBackoff.count - 1)]
        failedFlips += 1
        return [.schedule(.look, after: nextFlip - time)]
    }

    // MARK: - Helpers

    private mutating func iconAppeared(at time: TimeInterval) -> [Action] {
        expectsCreation = false
        guard isArmed else { return [.schedule(.flip, after: Self.flipDelay)] }
        return [disarm(at: time), .schedule(.look, after: Self.settleDelay)]
    }

    private mutating func arm() -> [Action] {
        guard isAttached, !isArmed, !expectsCreation else { return [] }
        isArmed = true
        return [.setAllowed(true)]
    }

    private mutating func disarm(at time: TimeInterval) -> Action {
        isArmed = false
        lastDisallowed = time
        return .setAllowed(false)
    }

    /// The last write before stopping. Returns whether it is needed.
    mutating func stop() -> Bool {
        defer { self = OverrideIconTracker() }
        return isArmed
    }
}
