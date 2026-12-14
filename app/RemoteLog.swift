import Foundation

/// Append diagnostic line to /tmp/hypervibe.log (unified-log redacts NSLog under hardened runtime).
private let rmDebugLock = NSLock()

func rmDebug(_ msg: String) {
    rmDebugLock.lock()
    defer { rmDebugLock.unlock() }
    let line = "\(Date()) \(msg)\n"
    if let data = line.data(using: .utf8) {
        let path = "/tmp/hypervibe.log"
        if let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
