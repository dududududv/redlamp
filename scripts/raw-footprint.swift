// B096. Sample one macOS process, recording both UTC-reference and monotonic timestamps.
import Darwin
import Foundation

guard CommandLine.arguments.count == 2, let pid = Int32(CommandLine.arguments[1]), pid > 0 else { exit(2) }
setbuf(stdout, nil)
var info = rusage_info_v2()
while true {
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
        }
    }
    guard result == 0 else { exit(errno == ESRCH ? 0 : 1) }
    print(Date.timeIntervalSinceReferenceDate, ProcessInfo.processInfo.systemUptime, info.ri_phys_footprint)
    usleep(20000)
}
