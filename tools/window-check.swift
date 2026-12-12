import CoreGraphics
import Foundation

guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
    print("aucune liste"); exit(1)
}
var n = 0
for w in list {
    let owner = (w[kCGWindowOwnerName as String] as? String) ?? "?"
    guard owner.contains("SysPulse") else { continue }
    n += 1
    let pid = (w[kCGWindowOwnerPID as String] as? Int) ?? -1
    let num = (w[kCGWindowNumber as String] as? Int) ?? -1
    let layer = (w[kCGWindowLayer as String] as? Int) ?? -999
    let name = (w[kCGWindowName as String] as? String) ?? "(vide)"
    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let alpha = (w[kCGWindowAlpha as String] as? Double) ?? -1
    print("pid=\(pid) num=\(num) layer=\(layer) alpha=\(alpha) name=\"\(name)\" bounds=\(b)")
}
print("--- total SysPulse: \(n)")
