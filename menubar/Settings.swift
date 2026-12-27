// The menu bar app's own settings, in UserDefaults. The queue keeps its settings in macq.
import Foundation

enum AppSettings {
    /// Which results get a banner. Off until chosen.
    static var notify: Notify {
        get { UserDefaults.standard.string(forKey: "notify").flatMap(Notify.init) ?? .off }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "notify") }
    }
}
