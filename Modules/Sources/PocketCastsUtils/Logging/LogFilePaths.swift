import Foundation

public enum LogFilePaths {

    static var mainLogFilePath: String { logDirectory + "/main.log" }

    static var backupLogFilePath: String { logDirectory + "/old.log" }

    static var logDirectory: String {
        #if os(tvOS)
        let directory = (NSTemporaryDirectory() as NSString).appendingPathComponent("Documents/debug_log")
        #else
        let directory = (NSHomeDirectory() as NSString).appendingPathComponent("Documents/debug_log")
        #endif
        return directory
    }
}
