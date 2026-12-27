import Darwin
import Foundation

func footprint(_ pid: pid_t) -> Int64? {
    var info = rusage_info_v2()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
        }
    }
    return result == 0 ? Int64(info.ri_phys_footprint) : nil
}

func sample() {
    let path = Bundle.main.bundleURL.appendingPathComponent("Contents/XPCServices").path + "/"
    var pids = [pid_t](repeating: 0, count: 4096)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    var buf = [CChar](repeating: 0, count: 4096)
    var decoder: Int64 = 0
    var unknown = count < 0 || Int(count) >= pids.count
    for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
        if proc_name(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf).hasPrefix("RedlampDec"),
           proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf).hasPrefix(path) {
            if let value = footprint(pid) {
                decoder += value
            } else {
                unknown = true
            }
        }
    }
    print("sample", Date().timeIntervalSince1970, footprint(getpid()) ?? -1, unknown ? -1 : decoder)
}
