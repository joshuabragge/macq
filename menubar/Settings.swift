// The menu bar app's own settings, in UserDefaults. The queue keeps its settings in macq.
import Foundation

enum AppSettings {
    private static let defaults = UserDefaults.standard

    /// Seconds between checks of the queue.
    static var pollSeconds: Double {
        get { defaults.object(forKey: "pollSeconds") == nil ? 10 : defaults.double(forKey: "pollSeconds") }
        set { defaults.set(newValue, forKey: "pollSeconds") }
    }

    /// No watching and no notifications until it is turned off again; Check now still works.
    static var paused: Bool {
        get { defaults.bool(forKey: "paused") }
        set { defaults.set(newValue, forKey: "paused") }
    }

    static var notifyFailures: Bool {
        get { defaults.bool(forKey: "notifyFailures") }
        set { defaults.set(newValue, forKey: "notifyFailures") }
    }

    static var notifyFinish: Bool {
        get { defaults.bool(forKey: "notifyFinish") }
        set { defaults.set(newValue, forKey: "notifyFinish") }
    }

    /// Jobs that ended by now have already had their notification, so a pause or an open panel
    /// catches up silently and only later jobs are announced.
    static var notifiedThrough: Double {
        get { defaults.double(forKey: "notifiedThrough") }
        set { defaults.set(newValue, forKey: "notifiedThrough") }
    }
}
