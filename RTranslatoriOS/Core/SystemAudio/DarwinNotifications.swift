import Foundation

/// 主 App 与广播扩展之间的 Darwin 通知名。
enum DarwinNotifications {
    static let broadcastStarted: CFString = "com.rtranslator.ios.broadcastStarted" as CFString
    static let broadcastStopped: CFString = "com.rtranslator.ios.broadcastStopped" as CFString
    static let stopBroadcast = CFNotificationName("com.rtranslator.ios.stopBroadcast" as CFString)
    static let audioReady: CFString = "com.rtranslator.ios.audioReady" as CFString
}
