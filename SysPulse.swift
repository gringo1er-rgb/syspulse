import AppKit

// ==========================================================================
// SysPulse — widget macOS de supervision d'un serveur Linux distant.
// Courbes CPU / RAM / GPU / mémoire GPU / températures / puissance, relevées
// en continu par SSH (esprit nvtop). Ce qui est affiché se choisit dans le
// menu (clic droit), en cochant une liste ; le choix est persisté dans
//   ~/.syspulse/config.json
//
// Générique : aucune cible, aucun capteur codé en dur. Côté serveur il ne
// faut qu'un shell POSIX, awk, /proc et /sys — aucun agent à installer.
// ==========================================================================

let APP_VERSION = "v1.5"

// Active l'app (accessory) avant alerte modale ou menu contextuel : sans
// cela, une NSAlert lancée depuis un panneau non-activant peut rester
// derrière les autres fenêtres et son runModal() bloque alors tous les menus.
func activateApp() {
    if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
}
let MAX_POINTS = 3600
let CONFIG_DIR = NSHomeDirectory() + "/.syspulse"
let CONFIG_PATH = CONFIG_DIR + "/config.json"
let LAUNCH_AGENT = NSHomeDirectory() + "/Library/LaunchAgents/fr.syspulse.widget.plist"
let LAUNCH_LABEL = "fr.syspulse.widget"

// --------------------------------------------------------------------------
// Mesures
// --------------------------------------------------------------------------

enum Metric: String, CaseIterable {
    case cpu, ram, gpu, vram, temp, power

    var title: String {
        switch self {
        case .cpu:   return "CPU"
        case .ram:   return "RAM"
        case .gpu:   return "GPU"
        case .vram:  return "MÉMOIRE GPU"
        case .temp:  return "TEMPÉRATURES"
        case .power: return "PUISSANCE"
        }
    }
    var menuLabel: String {
        switch self {
        case .cpu:   return "CPU (%)"
        case .ram:   return "RAM (%)"
        case .gpu:   return "GPU (occupation %)"
        case .vram:  return "Mémoire GPU (Go)"
        case .temp:  return "Températures (°C)"
        case .power: return "Puissance GPU (W)"
        }
    }
}

let TEMP_PALETTE: [NSColor] = [
    NSColor(srgbRed: 1.00, green: 0.45, blue: 0.35, alpha: 1),
    NSColor(srgbRed: 1.00, green: 0.75, blue: 0.30, alpha: 1),
    NSColor(srgbRed: 0.55, green: 0.85, blue: 1.00, alpha: 1),
    NSColor(srgbRed: 0.70, green: 0.60, blue: 1.00, alpha: 1),
    NSColor(srgbRed: 0.45, green: 0.90, blue: 0.70, alpha: 1),
    NSColor(srgbRed: 0.95, green: 0.55, blue: 0.85, alpha: 1),
]

let COL_CPU = NSColor(srgbRed: 0.36, green: 0.86, blue: 0.60, alpha: 1)
let COL_RAM = NSColor(srgbRed: 0.86, green: 0.47, blue: 0.96, alpha: 1)
let COL_GPU = NSColor(srgbRed: 1.00, green: 0.66, blue: 0.28, alpha: 1)
let COL_VRAM = NSColor(srgbRed: 0.42, green: 0.68, blue: 1.00, alpha: 1)
let COL_POWER = NSColor(srgbRed: 0.98, green: 0.88, blue: 0.40, alpha: 1)

/// Nom lisible d'une sonde hwmon, quel que soit le serveur.
func prettyTemp(_ id: String) -> String {
    let head = id.components(separatedBy: ":").first ?? id
    let label = id.components(separatedBy: ":").last ?? ""
    let base: String
    if head.hasPrefix("k10temp") || head.hasPrefix("coretemp") || head.hasPrefix("cpu") { base = "CPU" }
    else if head.hasPrefix("amdgpu") || head.hasPrefix("nvidia") || head.hasPrefix("i915") || head.hasPrefix("gpu") { base = "GPU" }
    else if head.hasPrefix("nvme") { base = "SSD" }
    else if head.hasPrefix("acpitz") || head.hasPrefix("soc_thermal") { base = "SoC" }
    else if head.hasPrefix("r8169") || head.hasPrefix("eth") { base = "Réseau" }
    else if head.hasPrefix("mt7925") || head.hasPrefix("iwl") || head.hasPrefix("wifi") { base = "Wi-Fi" }
    else if head.hasPrefix("bat") || head.hasPrefix("power_supply") { base = "Batterie" }
    else { base = head }
    if label.isEmpty || label == "temp" || label == "Composite" { return base }
    return "\(base) \(label)"
}

// --------------------------------------------------------------------------
// Utilitaires
// --------------------------------------------------------------------------

@discardableResult
func shellRun(_ exe: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    do { try p.run(); p.waitUntilExit() } catch { return "" }
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}

func fmtInterval(_ s: Double) -> String {
    s >= 60 ? String(format: "%.0f min", s / 60.0)
            : (s == floor(s) ? String(format: "%.0f s", s) : String(format: "%.1f s", s))
}

/// Formatage français (virgule décimale).
func nf(_ v: Double, _ d: Int = 0) -> String {
    String(format: "%.\(d)f", v).replacingOccurrences(of: ".", with: ",")
}

func fmtGo(_ mb: Double) -> String {
    mb >= 1024 ? nf(mb / 1024.0, 1) + " Go" : nf(mb, 0) + " Mo"
}

/// Plafond « rond » pour les échelles automatiques.
func niceMax(_ v: Double, floorAt: Double) -> Double {
    let x = max(v * 1.15, floorAt)
    for s in [10.0, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 4000, 8000, 16000, 32000] where s >= x { return s }
    return ceil(x / 1000) * 1000
}

func diagLog(_ s: String) {
    let path = "/tmp/syspulse.log"
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    let line = "\(f.string(from: Date())) \(s)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile()
        h.write(data)
        try? h.close()
    } else {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

func pinLevel(_ mode: String) -> NSWindow.Level {
    // desktopIcon + 1 : au niveau exact du Finder, c'est le bureau qui reçoit
    // le clic droit à la place du widget.
    mode == "desktop"
        ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        : .floating
}

// --------------------------------------------------------------------------
// Configuration
// --------------------------------------------------------------------------

struct Target {
    var name: String
    var host: String
    var user: String = ""
    var port: String = ""
    var key: String = ""
    var display: String { name.isEmpty ? host : name }
}

let DEFAULT_PANELS = ["cpu", "ram", "gpu", "temp"]
let DEFAULT_TEMPS = ["k10temp:Tctl", "amdgpu:edge", "nvme:Composite"]

final class Settings {
    static let shared = Settings()

    var targets: [Target] = [Target(name: "localhost", host: "localhost")]
    var activeIndex: Int = 0
    var interval: Double = 2.0
    var pin: String = "floating"            // "floating" | "desktop"
    var sizeIndex: Int = 1
    var panels: [String] = DEFAULT_PANELS
    var temps: [String] = DEFAULT_TEMPS

    var active: Target {
        if targets.isEmpty { return Target(name: "localhost", host: "localhost") }
        return targets[min(max(activeIndex, 0), targets.count - 1)]
    }

    func load() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: CONFIG_DIR) {
            try? fm.createDirectory(atPath: CONFIG_DIR, withIntermediateDirectories: true)
        }
        guard let data = fm.contents(atPath: CONFIG_PATH),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            save()
            return
        }
        if let arr = obj["targets"] as? [[String: Any]], !arr.isEmpty {
            targets = arr.map { d in
                Target(name: d["name"] as? String ?? "",
                       host: d["host"] as? String ?? "localhost",
                       user: d["user"] as? String ?? "",
                       port: d["port"] as? String ?? "",
                       key: d["key"] as? String ?? "")
            }
        }
        activeIndex = obj["active"] as? Int ?? 0
        if let iv = obj["interval"] as? Double { interval = max(1, iv) }
        else if let iv = obj["interval"] as? Int { interval = max(1, Double(iv)) }
        pin = obj["pin"] as? String ?? "floating"
        sizeIndex = obj["size"] as? Int ?? 1
        if let p = obj["panels"] as? [String], !p.isEmpty {
            let ordered = Metric.allCases.map { $0.rawValue }.filter { p.contains($0) }
            if !ordered.isEmpty { panels = ordered }
        }
        if let t = obj["temps"] as? [String] { temps = t }
    }

    func save() {
        var arr: [[String: Any]] = []
        for t in targets {
            var d: [String: Any] = ["name": t.name, "host": t.host]
            if !t.user.isEmpty { d["user"] = t.user }
            if !t.port.isEmpty { d["port"] = t.port }
            if !t.key.isEmpty { d["key"] = t.key }
            arr.append(d)
        }
        let obj: [String: Any] = [
            "targets": arr,
            "active": activeIndex,
            "interval": interval,
            "pin": pin,
            "size": sizeIndex,
            "panels": panels,
            "temps": temps,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: CONFIG_PATH))
        }
    }
}

// --------------------------------------------------------------------------
// Échantillon
// --------------------------------------------------------------------------

struct Reading {
    var cpu = 0.0
    var memPct = 0.0
    var usedMB = 0.0
    var totalMB = 0.0
    var load1 = 0.0
    var hasGPU = false
    var gpuBusy = 0.0
    var vramUsedMB = 0.0
    var vramTotalMB = 0.0
    var gttUsedMB = 0.0
    var powerW = 0.0
    var freqMHz = 0.0
    var temps: [String: Double] = [:]
}

// --------------------------------------------------------------------------
// Sonde : un seul ssh qui stream CPU / MEM / LD / GPU / TMP / TICK
// --------------------------------------------------------------------------

final class Sampler: NSObject {
    var onReading: ((Reading) -> Void)?
    var onInfo: ((String, Int) -> Void)?
    var onStatus: ((String, Bool) -> Void)?

    private var task: Process?
    private var carry: [UInt8] = []
    private var prev: [Int64]?
    private var tick = Reading()
    private var haveCPU = false
    private var errText = ""
    private var hostName = ""
    private var cores = 0
    private var stopping = true
    private var backoff: TimeInterval = 2
    private var curTarget = Target(name: "", host: "")
    private var curInterval: Double = 2

    /// Script POSIX exécuté à distance. Uniquement echo / cat / awk / sed / tr,
    /// tout en /proc et /sys : aucun backslash, donc aucun souci d'échappement.
    static func script(interval: Int) -> String {
        return """
        HOST=$(hostname 2>/dev/null || echo inconnu)
        NP=$(nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo)
        echo "HOST $HOST"
        echo "NPROC $NP"
        G=""
        for d in /sys/class/drm/card*/device; do
          [ -e "$d/gpu_busy_percent" ] && G=$d && break
        done
        H=""
        for h in ${G:-/nonexistent}/hwmon/hwmon*; do
          [ -e "$h/temp1_input" ] || [ -e "$h/power1_average" ] && H=$h && break
        done
        while :; do
          echo "CPU $(awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)"
          echo "MEM $(awk '/^MemTotal:/{t=$2}/^MemAvailable:/{a=$2}END{print t,t-a}' /proc/meminfo)"
          echo "LD $(awk '{print $1}' /proc/loadavg)"
          if [ -n "$G" ] && [ -e "$G/gpu_busy_percent" ]; then
            echo "GPU $(cat $G/gpu_busy_percent 2>/dev/null || echo 0) $(cat $G/mem_info_vram_used 2>/dev/null || echo 0) $(cat $G/mem_info_vram_total 2>/dev/null || echo 0) $(cat $G/mem_info_gtt_used 2>/dev/null || echo 0) $(cat $H/power1_average 2>/dev/null || echo 0) $(cat $H/freq1_input 2>/dev/null || echo 0)"
          fi
          for h in /sys/class/hwmon/hwmon*; do
            [ -d "$h" ] || continue
            n=$(cat $h/name 2>/dev/null)
            [ -n "$n" ] || continue
            for t in $h/temp*_input; do
              [ -e "$t" ] || continue
              b=$(echo "$t" | sed 's/_input$//')
              l=$(cat ${b}_label 2>/dev/null | tr ' ' '_')
              echo "TMP $n:${l:-temp} $(( $(cat $t 2>/dev/null) / 1000 ))"
            done
          done
          echo "TICK"
          sleep \(interval)
        done
        """
    }

    func start(target: Target, interval: Double) {
        stop()
        curTarget = target
        curInterval = interval
        stopping = false
        prev = nil
        carry = []
        errText = ""
        tick = Reading()
        haveCPU = false

        var args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                    "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                    "-o", "StrictHostKeyChecking=accept-new"]
        if !target.port.isEmpty { args += ["-p", target.port] }
        if !target.key.isEmpty { args += ["-i", (target.key as NSString).expandingTildeInPath] }
        args += [target.user.isEmpty ? target.host : "\(target.user)@\(target.host)",
                 Sampler.script(interval: max(1, Int(interval)))]

        onStatus?("connexion…", false)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if !d.isEmpty { self?.ingest(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            if let s = String(data: h.availableData, encoding: .utf8) { self?.errText += s }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            DispatchQueue.main.async {
                guard let self = self, !self.stopping else { return }
                self.task = nil
                let msg = self.errText.trimmingCharacters(in: .whitespacesAndNewlines)
                let last = msg.isEmpty ? "déconnecté (code \(code))"
                                       : (msg.components(separatedBy: "\n").last ?? "déconnecté")
                self.onStatus?(String(last.prefix(60)), false)
                self.backoff = min(self.backoff * 2, 30)
                let wait = self.backoff
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    if !self.stopping { self.start(target: self.curTarget, interval: self.curInterval) }
                }
            }
        }
        do {
            try p.run()
            task = p
            backoff = 2
        } catch {
            onStatus?("ssh indisponible", false)
        }
    }

    func stop() {
        stopping = true
        if let t = task, t.isRunning { t.terminate() }
        task = nil
    }

    func restart() {
        let t = curTarget
        let i = curInterval
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.start(target: t, interval: i) }
    }

    // -- parsing ------------------------------------------------------------

    private func ingest(_ d: Data) {
        carry.append(contentsOf: [UInt8](d))
        while let i = carry.firstIndex(of: 0x0A) {
            let bytes = Array(carry[0..<i])
            carry.removeFirst(i + 1)
            if let line = String(bytes: bytes, encoding: .utf8) { handle(line) }
        }
    }

    private func handle(_ line: String) {
        let parts = line.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return }
        switch parts[0] {
        case "HOST":
            if parts.count >= 2 { hostName = parts[1] }
            DispatchQueue.main.async { self.onInfo?(self.hostName, self.cores) }
        case "NPROC":
            if parts.count >= 2 { cores = Int(parts[1]) ?? 0 }
            DispatchQueue.main.async { self.onInfo?(self.hostName, self.cores) }
        case "CPU":
            let v = parts.dropFirst().compactMap { Int64($0) }
            guard v.count >= 8 else { return }
            if let p = prev, p.count >= 8 {
                let total = v.reduce(Int64(0), +) - p.reduce(Int64(0), +)
                let idle = (v[3] + v[4]) - (p[3] + p[4])
                tick.cpu = total > 0 ? max(0, min(100, 100.0 * (1.0 - Double(idle) / Double(total)))) : 0
                haveCPU = true
            }
            prev = v
        case "MEM":
            guard parts.count >= 3, let tot = Double(parts[1]), let used = Double(parts[2]) else { return }
            tick.totalMB = tot / 1024.0
            tick.usedMB = used / 1024.0
            tick.memPct = tick.totalMB > 0 ? max(0, min(100, 100.0 * tick.usedMB / tick.totalMB)) : 0
        case "LD":
            guard parts.count >= 2 else { return }
            tick.load1 = Double(parts[1]) ?? 0
        case "GPU":
            guard parts.count >= 7 else { return }
            tick.hasGPU = true
            tick.gpuBusy = Double(parts[1]) ?? 0
            tick.vramUsedMB = (Double(parts[2]) ?? 0) / 1048576.0
            tick.vramTotalMB = (Double(parts[3]) ?? 0) / 1048576.0
            tick.gttUsedMB = (Double(parts[4]) ?? 0) / 1048576.0
            tick.powerW = (Double(parts[5]) ?? 0) / 1000000.0
            tick.freqMHz = (Double(parts[6]) ?? 0) / 1000000.0
        case "TMP":
            guard parts.count >= 3, let v = Double(parts.last ?? "") else { return }
            tick.temps[parts[1]] = v
        case "TICK":
            guard haveCPU else { return }
            backoff = 2
            let r = tick
            tick = Reading()
            DispatchQueue.main.async { self.onReading?(r) }
        default:
            break
        }
    }
}

// --------------------------------------------------------------------------
// Modèle de dessin
// --------------------------------------------------------------------------

struct LineSpec {
    var label: String
    var series: [Double]
    var color: NSColor
    var value: String
}

struct PaneSpec {
    var title: String
    var lines: [LineSpec]
    var scaleMax: Double
    var foot: String
    var bigValue: String
}

// --------------------------------------------------------------------------
// Vue
// --------------------------------------------------------------------------

final class GraphsView: NSView {
    var panes: [PaneSpec] = []
    var title = "SysPulse"
    var subtitle = ""
    var status = ""
    var statusOK = false
    var footLeft = ""
    var footRight = ""
    var timeLeft = ""
    var pxPerSample: CGFloat = 1
    var gaugeMode = false

    static let headerH: CGFloat = 40
    static let footerH: CGFloat = 16
    static let gap: CGFloat = 8
    static let pad: CGFloat = 12

    override func draw(_ dirty: NSRect) {
        let b = bounds
        if gaugeMode {
            // Mode Aiguille : en-tête compact + cadrans alignés horizontalement.
            text(title, at: NSPoint(x: Self.pad, y: b.height - 17), size: 11, color: .white, mono: false, bold: true)
            textRight(status, rightX: b.width - Self.pad, y: b.height - 17, size: 9,
                      color: statusOK ? NSColor(srgbRed: 0.35, green: 0.9, blue: 0.5, alpha: 1)
                                      : NSColor(srgbRed: 0.96, green: 0.42, blue: 0.36, alpha: 1), mono: false)
            let n = max(1, panes.count)
            let cellW = (b.width - Self.pad * 2) / CGFloat(n)
            let top = b.height - 24
            for (i, p) in panes.enumerated() {
                drawGauge(NSRect(x: b.minX + Self.pad + CGFloat(i) * cellW,
                                 y: Self.footerH, width: cellW, height: top - Self.footerH), p)
            }
            return
        }
        let n = max(1, panes.count)
        let avail = b.height - Self.headerH - Self.footerH - Self.gap * CGFloat(n - 1)
        let paneH = max(34, avail / CGFloat(n))

        text(title, at: NSPoint(x: Self.pad, y: b.height - 19), size: 13, color: .white, mono: false, bold: true)
        text(subtitle, at: NSPoint(x: Self.pad, y: b.height - 33), size: 9.5,
             color: NSColor(white: 1, alpha: 0.45), mono: false)
        textRight(status, rightX: b.width - Self.pad, y: b.height - 32, size: 9.5,
                  color: statusOK ? NSColor(srgbRed: 0.35, green: 0.9, blue: 0.5, alpha: 1)
                                  : NSColor(srgbRed: 0.96, green: 0.42, blue: 0.36, alpha: 1), mono: false)

        var y = b.height - Self.headerH
        for p in panes {
            y -= paneH
            drawPane(NSRect(x: Self.pad, y: y, width: b.width - Self.pad * 2, height: paneH), p)
            y -= Self.gap
        }

        text(footLeft, at: NSPoint(x: Self.pad, y: 1), size: 9, color: NSColor(white: 1, alpha: 0.4))
        textRight(footRight, rightX: b.width - Self.pad, y: 1, size: 9, color: NSColor(white: 1, alpha: 0.4))
    }

    private func drawPane(_ r: NSRect, _ p: PaneSpec) {
        let bg = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
        NSColor(white: 1, alpha: 0.05).setFill()
        bg.fill()
        NSColor(white: 1, alpha: 0.10).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        for g in [0.25, 0.5, 0.75] {
            let gy = r.minY + r.height * CGFloat(g)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: r.minX + 5, y: gy))
            path.line(to: NSPoint(x: r.maxX - 5, y: gy))
            path.lineWidth = 1
            NSColor(white: 1, alpha: 0.07).setStroke()
            path.stroke()
        }

        let multi = p.lines.count > 1
        for line in p.lines {
            guard line.series.count >= 2 else { continue }
            let arr = Array(line.series.suffix(max(2, Int(r.width / max(0.5, pxPerSample)))))
            let step = pxPerSample
            // Le dernier point touche toujours le bord droit : la courbe défile
            // vers la gauche au lieu de s'étaler sur toute la largeur.
            let xStart = r.maxX - step * CGFloat(arr.count - 1)
            let curve = NSBezierPath()
            let fill = NSBezierPath()
            fill.move(to: NSPoint(x: xStart, y: r.minY))
            for (i, v) in arr.enumerated() {
                let x = xStart + step * CGFloat(i)
                let frac = p.scaleMax > 0 ? max(0, min(1, v / p.scaleMax)) : 0
                let y = r.minY + r.height * CGFloat(frac)
                if i == 0 { curve.move(to: NSPoint(x: x, y: y)) } else { curve.line(to: NSPoint(x: x, y: y)) }
                fill.line(to: NSPoint(x: x, y: y))
            }
            fill.line(to: NSPoint(x: r.maxX, y: r.minY))
            fill.close()
            if !multi {
                line.color.withAlphaComponent(0.20).setFill()
                fill.fill()
            }
            line.color.setStroke()
            curve.lineWidth = multi ? 1.3 : 1.6
            curve.lineJoinStyle = .round
            curve.stroke()
        }

        let ty = r.maxY - 16
        let titleAttr = attr(p.title, size: 10.5, color: NSColor(white: 1, alpha: 0.55), mono: false)
        titleAttr.draw(at: NSPoint(x: r.minX + 8, y: ty))
        var cursor = r.minX + 8 + titleAttr.size().width + 10

        if multi {
            for line in p.lines {
                let dot = NSBezierPath(ovalIn: NSRect(x: cursor, y: ty + 3, width: 6, height: 6))
                line.color.setFill()
                dot.fill()
                let a = attr("\(line.label) \(line.value)", size: 9.5, color: NSColor(white: 1, alpha: 0.75))
                a.draw(at: NSPoint(x: cursor + 9, y: ty))
                cursor += 9 + a.size().width + 12
            }
        } else {
            textRight(p.bigValue, rightX: r.maxX - 8, y: r.maxY - 19, size: 15,
                      color: p.lines.first?.color ?? .white)
        }

        if !p.foot.isEmpty {
            text(p.foot, at: NSPoint(x: r.minX + 8, y: r.minY + 4), size: 8.5,
                 color: NSColor(white: 1, alpha: 0.35))
        }
        // Échelle de temps : le bord droit est « maintenant », la courbe glisse vers la gauche.
        if !timeLeft.isEmpty {
            text(timeLeft, at: NSPoint(x: r.minX + 8, y: r.minY + 16), size: 8.5,
                 color: NSColor(white: 1, alpha: 0.3))
            textRight("maintenant", rightX: r.maxX - 8, y: r.minY + 16, size: 8.5,
                      color: NSColor(white: 1, alpha: 0.3), mono: false)
        }
    }

    private func font(_ size: CGFloat, mono: Bool, bold: Bool) -> NSFont {
        if mono { return NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular) }
        return NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    }

    private func attr(_ s: String, size: CGFloat, color: NSColor, mono: Bool = true) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font(size, mono: mono, bold: false),
                                                   .foregroundColor: color])
    }

    private func text(_ s: String, at p: NSPoint, size: CGFloat, color: NSColor,
                      mono: Bool = true, bold: Bool = false) {
        NSAttributedString(string: s, attributes: [.font: font(size, mono: mono, bold: bold),
                                                   .foregroundColor: color]).draw(at: p)
    }

    private func textRight(_ s: String, rightX: CGFloat, y: CGFloat, size: CGFloat, color: NSColor,
                           mono: Bool = true) {
        let a = NSAttributedString(string: s, attributes: [.font: font(size, mono: mono, bold: false),
                                                          .foregroundColor: color])
        a.draw(at: NSPoint(x: rightX - a.size().width, y: y))
    }

    private func textCenter(_ s: String, cx: CGFloat, y: CGFloat, size: CGFloat, color: NSColor,
                            mono: Bool = true, bold: Bool = false) {
        let a = NSAttributedString(string: s, attributes: [.font: font(size, mono: mono, bold: bold),
                                                          .foregroundColor: color])
        a.draw(at: NSPoint(x: cx - a.size().width / 2, y: y))
    }

    // Cadran à aiguille : arc de 240° (210° → −30°), valeur mesurée au centre.
    private func drawGauge(_ cell: NSRect, _ p: PaneSpec) {
        let bg = NSBezierPath(roundedRect: cell.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8)
        NSColor(white: 1, alpha: 0.05).setFill()
        bg.fill()

        var frac = 0.0
        let lasts = p.lines.compactMap { $0.series.last }
        if let mx = lasts.max(), p.scaleMax > 0 { frac = max(0, min(1, mx / p.scaleMax)) }
        var valText = p.bigValue
        if valText.isEmpty {
            valText = lasts.max().map { nf($0, 0) + "°" } ?? "—"
        }
        let color = p.lines.first?.color ?? NSColor.white

        let radius = min(cell.width * 0.40, cell.height * 0.40)
        let ctr = NSPoint(x: cell.midX, y: cell.minY + cell.height * 0.50)
        let track = NSBezierPath()
        track.appendArc(withCenter: ctr, radius: radius, startAngle: 210, endAngle: -30, clockwise: true)
        track.lineWidth = 5
        track.lineCapStyle = .round
        NSColor(white: 1, alpha: 0.14).setStroke()
        track.stroke()
        if frac > 0.004 {
            let val = NSBezierPath()
            val.appendArc(withCenter: ctr, radius: radius, startAngle: 210,
                          endAngle: 210 - 240 * CGFloat(frac), clockwise: true)
            val.lineWidth = 5
            val.lineCapStyle = .round
            color.setStroke()
            val.stroke()
        }
        let ang = (210.0 - 240.0 * frac) * Double.pi / 180.0
        let tip = NSPoint(x: ctr.x + CGFloat(cos(ang)) * (radius - 7),
                          y: ctr.y + CGFloat(sin(ang)) * (radius - 7))
        let needle = NSBezierPath()
        needle.move(to: ctr)
        needle.line(to: tip)
        needle.lineWidth = 2
        NSColor(white: 1, alpha: 0.85).setStroke()
        needle.stroke()
        NSColor(white: 1, alpha: 0.9).setFill()
        NSBezierPath(ovalIn: NSRect(x: ctr.x - 3, y: ctr.y - 3, width: 6, height: 6)).fill()

        textCenter(valText, cx: ctr.x, y: ctr.y - radius * 0.66 - 7, size: 12, color: color, bold: true)
        textCenter(p.title, cx: cell.midX, y: cell.minY + 1, size: 7.5,
                   color: NSColor(white: 1, alpha: 0.5), mono: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let m = menu else { return }
        // Sans activation, le menu d'un panneau borderless non-activant en
        // niveau bureau peut ne jamais s'afficher une fois qu'une autre app
        // est active (le popup échoue en silence et l'état se dégrade).
        activateApp()
        NSMenu.popUpContextMenu(m, with: event, for: self)
    }
}

// --------------------------------------------------------------------------
// Contrôleur
// --------------------------------------------------------------------------

final class Monitor: NSObject {
    let sampler = Sampler()
    weak var view: GraphsView?
    var onLayoutChange: (() -> Void)?

    private var sCPU: [Double] = []
    private var sRAM: [Double] = []
    private var sGPU: [Double] = []
    private var sVRAM: [Double] = []
    private var sPower: [Double] = []
    private var sTemp: [String: [Double]] = [:]
    private(set) var discoveredTemps: [String] = []

    private var hostName = ""
    private var cores = 0
    private var last = Reading()
    private var lastTick = Date.distantPast
    private var statusText = "connexion…"
    private var statusOK = false
    private var sawGPU = false
    private var logCounter = 0

    func attach(_ v: GraphsView) {
        view = v
        sampler.onReading = { [weak self] r in self?.got(r) }
        sampler.onInfo = { [weak self] h, c in
            self?.hostName = h
            self?.cores = c
            self?.refresh()
        }
        sampler.onStatus = { [weak self] s, ok in
            self?.statusText = s
            self?.statusOK = ok
            diagLog("status: \(s) (ok=\(ok))")
            self?.refresh()
        }
    }

    var paneCount: Int { max(1, Settings.shared.panels.count) }

    func start() { sampler.start(target: Settings.shared.active, interval: Settings.shared.interval) }

    func clearHistory() {
        sCPU = []; sRAM = []; sGPU = []; sVRAM = []; sPower = []
        sTemp = [:]
        refresh()
    }

    func checkStale() {
        guard statusOK else { return }
        if Date().timeIntervalSince(lastTick) > max(6, Settings.shared.interval * 4) {
            statusText = "plus de données"
            statusOK = false
            refresh()
        }
    }

    private func trim(_ a: inout [Double]) {
        if a.count > MAX_POINTS { a.removeFirst(a.count - MAX_POINTS) }
    }

    private func got(_ r: Reading) {
        lastTick = Date()
        if !statusOK { statusText = "connecté"; statusOK = true }
        last = r
        if r.hasGPU { sawGPU = true }
        sCPU.append(r.cpu); trim(&sCPU)
        sRAM.append(r.memPct); trim(&sRAM)
        if r.hasGPU {
            sGPU.append(r.gpuBusy); trim(&sGPU)
            sVRAM.append(r.vramUsedMB + r.gttUsedMB); trim(&sVRAM)
            sPower.append(r.powerW); trim(&sPower)
        }
        for (id, v) in r.temps {
            if sTemp[id] == nil {
                discoveredTemps.append(id)
                sTemp[id] = []
                diagLog("sonde détectée: \(id) = \(nf(v, 0))°C")
            }
            var arr = sTemp[id] ?? []
            arr.append(v)
            trim(&arr)
            sTemp[id] = arr
        }
        logCounter += 1
        if logCounter % 15 == 1 {
            diagLog(String(format: "n=%d cpu=%@ ram=%@ gpu=%@ tempCPU=%@ puissance=%@",
                           sCPU.count,
                           sCPU.last.map { nf($0, 0) + "%" } ?? "—",
                           sRAM.last.map { nf($0, 0) + "%" } ?? "—",
                           sGPU.last.map { nf($0, 0) + "%" } ?? "—",
                           sTemp["k10temp:Tctl"]?.last.map { nf($0, 0) + "°" } ?? "—",
                           sPower.last.map { nf($0, 0) + " W" } ?? "—"))
        }
        refresh()
    }

    private func seriesMax(_ a: [Double]) -> Double { a.suffix(900).max() ?? 0 }

    private func buildPanes() -> [PaneSpec] {
        var out: [PaneSpec] = []
        for raw in Settings.shared.panels {
            guard let m = Metric(rawValue: raw) else { continue }
            switch m {
            case .cpu:
                out.append(PaneSpec(title: "CPU",
                                    lines: [LineSpec(label: "", series: sCPU, color: COL_CPU, value: "")],
                                    scaleMax: 100,
                                    foot: (cores > 0 ? "\(cores) cœurs · " : "") + "charge \(nf(last.load1, 2))",
                                    bigValue: sCPU.last.map { nf($0, 0) + " %" } ?? "—"))
            case .ram:
                out.append(PaneSpec(title: "RAM",
                                    lines: [LineSpec(label: "", series: sRAM, color: COL_RAM, value: "")],
                                    scaleMax: 100,
                                    foot: last.totalMB > 0 ? "\(fmtGo(last.usedMB)) / \(fmtGo(last.totalMB)) utilisées" : "en attente de données",
                                    bigValue: sRAM.last.map { nf($0, 0) + " %" } ?? "—"))
            case .gpu:
                let foot = sawGPU
                    ? "VRAM \(fmtGo(last.vramUsedMB)) · GTT \(fmtGo(last.gttUsedMB))"
                        + (last.freqMHz > 0 ? " · \(nf(last.freqMHz, 0)) MHz" : "")
                    : "GPU non exposé par ce serveur"
                out.append(PaneSpec(title: "GPU",
                                    lines: [LineSpec(label: "", series: sGPU, color: COL_GPU, value: "")],
                                    scaleMax: 100, foot: foot,
                                    bigValue: sGPU.last.map { nf($0, 0) + " %" } ?? "—"))
            case .vram:
                let mx = niceMax(seriesMax(sVRAM), floorAt: 8)
                out.append(PaneSpec(title: "MÉMOIRE GPU",
                                    lines: [LineSpec(label: "", series: sVRAM, color: COL_VRAM, value: "")],
                                    scaleMax: mx,
                                    foot: "échelle 0–\(nf(mx, 0)) Go · VRAM \(fmtGo(last.vramUsedMB)) + GTT \(fmtGo(last.gttUsedMB))",
                                    bigValue: sVRAM.last.map { fmtGo($0) } ?? "—"))
            case .power:
                let mx = niceMax(seriesMax(sPower), floorAt: 20)
                out.append(PaneSpec(title: "PUISSANCE",
                                    lines: [LineSpec(label: "", series: sPower, color: COL_POWER, value: "")],
                                    scaleMax: mx,
                                    foot: "échelle 0–\(nf(mx, 0)) W · power1_average (GPU)",
                                    bigValue: sPower.last.map { nf($0, 0) + " W" } ?? "—"))
            case .temp:
                var lines: [LineSpec] = []
                var i = 0
                for id in Settings.shared.temps {
                    guard let ser = sTemp[id] else { continue }
                    lines.append(LineSpec(label: prettyTemp(id),
                                          series: ser,
                                          color: TEMP_PALETTE[i % TEMP_PALETTE.count],
                                          value: ser.last.map { nf($0, 0) + "°" } ?? "—"))
                    i += 1
                }
                let foot = discoveredTemps.isEmpty
                    ? "aucune sonde détectée sur ce serveur"
                    : "\(discoveredTemps.count) sondes détectées (clic droit → Sondes) · échelle 0–100 °C"
                out.append(PaneSpec(title: "TEMPÉRATURES", lines: lines, scaleMax: 100, foot: foot, bigValue: ""))
            }
        }
        if out.isEmpty {
            out.append(PaneSpec(title: "AUCUNE MESURE", lines: [], scaleMax: 100,
                                foot: "clic droit → Mesures pour en cocher", bigValue: ""))
        }
        return out
    }

    private func refresh() {
        guard let v = view else { return }
        let s = Settings.shared
        var t = s.active.display
        if !hostName.isEmpty && hostName != t { t += " · \(hostName)" }
        v.title = t
        var sub: [String] = []
        if cores > 0 { sub.append("\(cores) cœurs") }
        sub.append("relevé \(fmtInterval(s.interval))")
        v.subtitle = sub.joined(separator: " · ")
        v.status = statusText
        v.statusOK = statusOK
        let hadTemps = !v.panes.isEmpty
        v.panes = buildPanes()
        // Fenêtre de temps visible : 60 s au plus (demande utilisateur). Les
        // px par relevé s'ajustent pour que la minute remplisse la largeur.
        let maxSamples = max(2, Int(60.0 / s.interval))
        let width = max(60, v.bounds.width - GraphsView.pad * 2)
        let pps = max(CGFloat(1), width / CGFloat(maxSamples))
        v.pxPerSample = pps
        let visible = max(2, Int(width / pps))
        let shown = min(sCPU.count, visible)
        let secs = Double(shown) * s.interval
        v.timeLeft = secs >= 90 ? "−\(Int(secs / 60)) min" : "−\(Int(secs)) s"
        let span = Int(Double(sCPU.count) * s.interval / 60.0)
        v.footLeft = span > 0 ? "fenêtre \(Int(secs / 60) > 0 ? "\(Int(secs / 60)) min" : "\(Int(secs)) s") · historique \(span) min" : "démarrage"
        v.footRight = "\(APP_VERSION) · clic droit = réglages"
        v.gaugeMode = s.sizeIndex == 4
        v.needsDisplay = true
        _ = hadTemps
    }
}

// --------------------------------------------------------------------------
// Panneau sans bordure, façon widget
// --------------------------------------------------------------------------

final class WidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// --------------------------------------------------------------------------
// Application
// --------------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var panel: WidgetPanel!
    var view: GraphsView!
    let monitor = Monitor()
    var statusItem: NSStatusItem?
    var watchdog: Timer?
    var lastTempCount = 0

    let widths: [CGFloat] = [260, 380, 470, 620, 0]   // index 4 = Aiguille (largeur dynamique)
    let paneHeights: [CGFloat] = [56, 76, 96, 124, 118]
    let sizeNames = ["Mini", "Petite", "Moyenne", "Grande", "Aiguille"]
    static let gaugeIndex = 4

    func targetWidth() -> CGFloat {
        let i = min(max(Settings.shared.sizeIndex, 0), widths.count - 1)
        if i == Self.gaugeIndex {
            let n = CGFloat(monitor.paneCount)
            let w = 118 * n + 24
            return min(max(240, w), (NSScreen.main?.frame.width ?? 1400) - 60)
        }
        return widths[i]
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        Settings.shared.load()
        // Migration v1.4 : deux nouvelles tailles (Mini devant, Aiguille après)
        // → les anciens indices 0/1/2 décalent de +1, une seule fois.
        if !UserDefaults.standard.bool(forKey: "syspulse.sizeMigrated") {
            Settings.shared.sizeIndex = min(max(Settings.shared.sizeIndex, 0), 2) + 1
            Settings.shared.save()
            UserDefaults.standard.set(true, forKey: "syspulse.sizeMigrated")
        }
        let w = targetWidth()
        let start = NSRect(x: 0, y: 0, width: w, height: targetHeight())

        view = GraphsView(frame: NSRect(origin: .zero, size: start.size))
        panel = WidgetPanel(contentRect: start,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.level = pinLevel(Settings.shared.pin)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.delegate = self
        panel.hidesOnDeactivate = false

        let vev = NSVisualEffectView(frame: start)
        vev.material = .hudWindow
        vev.blendingMode = .behindWindow
        vev.state = .active
        vev.wantsLayer = true
        vev.layer?.cornerRadius = 14
        vev.layer?.masksToBounds = true
        view.autoresizingMask = [.width, .height]
        vev.addSubview(view)
        panel.contentView = vev

        monitor.attach(view)
        monitor.onLayoutChange = { [weak self] in self?.applySize() }
        makeStatusItem()
        rebuildMenu()
        restorePosition()
        panel.orderFrontRegardless()
        diagLog("=== SysPulse \(APP_VERSION) · cible=\(Settings.shared.active.display) host=\(Settings.shared.active.host) interval=\(fmtInterval(Settings.shared.interval)) panneaux=\(Settings.shared.panels.joined(separator: ","))")
        monitor.start()

        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.monitor.checkStale()
            // les sondes apparaissent au premier relevé : on rafraîchit le menu une fois
            if self.lastTempCount != self.monitor.discoveredTemps.count {
                self.lastTempCount = self.monitor.discoveredTemps.count
                self.rebuildMenu()
            }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        if let f = panel?.frame {
            UserDefaults.standard.set("\(f.origin.x),\(f.origin.y)", forKey: "syspulse.origin")
        }
        monitor.sampler.stop()
    }

    func windowDidMove(_ notification: Notification) {
        guard let f = panel?.frame else { return }
        UserDefaults.standard.set("\(f.origin.x),\(f.origin.y)", forKey: "syspulse.origin")
    }

    // -- dimensionnement ----------------------------------------------------

    func targetHeight() -> CGFloat {
        let n = CGFloat(monitor.paneCount)
        let i = min(max(Settings.shared.sizeIndex, 0), paneHeights.count - 1)
        let h: CGFloat
        if i == Self.gaugeIndex {
            h = 26 + paneHeights[i] + GraphsView.footerH
        } else {
            h = GraphsView.headerH + GraphsView.footerH + n * paneHeights[i] + max(0, n - 1) * GraphsView.gap
        }
        let cap = (NSScreen.main?.frame.height ?? 900) - 80
        return min(h, cap)
    }

    func applySize() {
        guard panel != nil else { return }
        let w = targetWidth()
        let h = targetHeight()
        var f = panel.frame
        let top = f.maxY
        let left = f.minX
        f.size = NSSize(width: w, height: h)
        f.origin = NSPoint(x: left, y: top - h)
        panel.setFrame(f, display: true, animate: false)
        rebuildMenu()
    }

    func restorePosition() {
        var origin: NSPoint?
        if let s = UserDefaults.standard.string(forKey: "syspulse.origin") {
            let parts = s.split(separator: ",")
            if parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) {
                origin = NSPoint(x: x, y: y)
            }
        }
        if let o = origin, NSScreen.screens.contains(where: { NSRect(origin: o, size: panel.frame.size).intersects($0.frame) }) {
            panel.setFrameOrigin(o)
        } else if let vf = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: vf.maxX - panel.frame.width - 24, y: vf.maxY - panel.frame.height - 24))
        }
    }

    // -- menu ---------------------------------------------------------------

    func rebuildMenu() {
        let menu = NSMenu()

        let srvItem = NSMenuItem(title: "Serveur", action: nil, keyEquivalent: "")
        let srv = NSMenu()
        for (i, t) in Settings.shared.targets.enumerated() {
            let it = NSMenuItem(title: "\(t.display)  (\(t.host))",
                                action: #selector(switchTarget(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.state = i == Settings.shared.activeIndex ? .on : .off
            srv.addItem(it)
        }
        srv.addItem(.separator())
        srv.addItem(item("Ajouter un serveur…", #selector(addTargetServer)))
        srv.addItem(item("Retirer ce serveur", #selector(removeTarget)))
        srv.addItem(item("Recharger la configuration", #selector(reloadConfig)))
        srv.addItem(item("Ouvrir ~/.syspulse/config.json", #selector(openConfig)))
        srvItem.submenu = srv
        menu.addItem(srvItem)

        // Mesures : liste à cocher
        let metItem = NSMenuItem(title: "Mesures", action: nil, keyEquivalent: "")
        let met = NSMenu()
        for m in Metric.allCases {
            let it = NSMenuItem(title: m.menuLabel, action: #selector(toggleMetric(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
            it.state = Settings.shared.panels.contains(m.rawValue) ? .on : .off
            met.addItem(it)
        }
        metItem.submenu = met
        menu.addItem(metItem)

        // Sondes de température : découverte côté serveur
        let tmpItem = NSMenuItem(title: "Sondes de température", action: nil, keyEquivalent: "")
        let tmp = NSMenu()
        let found = monitor.discoveredTemps
        if found.isEmpty {
            let it = NSMenuItem(title: "(aucune sonde détectée)", action: nil, keyEquivalent: "")
            it.isEnabled = false
            tmp.addItem(it)
        } else {
            for id in found.sorted(by: { prettyTemp($0) < prettyTemp($1) }) {
                let it = NSMenuItem(title: prettyTemp(id), action: #selector(toggleTemp(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = id
                it.state = Settings.shared.temps.contains(id) ? .on : .off
                tmp.addItem(it)
            }
            tmp.addItem(.separator())
            tmp.addItem(item("Tout cocher", #selector(allTempsOn)))
            tmp.addItem(item("Tout décocher", #selector(allTempsOff)))
        }
        tmpItem.submenu = tmp
        menu.addItem(tmpItem)

        let ivItem = NSMenuItem(title: "Intervalle", action: nil, keyEquivalent: "")
        let iv = NSMenu()
        for s in [1, 2, 5, 10, 30, 60] {
            let it = NSMenuItem(title: "\(s) s", action: #selector(setInterval(_:)), keyEquivalent: "")
            it.target = self
            it.tag = s
            it.state = Int(Settings.shared.interval) == s ? .on : .off
            iv.addItem(it)
        }
        ivItem.submenu = iv
        menu.addItem(ivItem)

        let posItem = NSMenuItem(title: "Position", action: nil, keyEquivalent: "")
        let pos = NSMenu()
        let above = NSMenuItem(title: "Au-dessus des fenêtres", action: #selector(setPin(_:)), keyEquivalent: "")
        above.target = self
        above.tag = 0
        above.state = Settings.shared.pin == "floating" ? .on : .off
        let desk = NSMenuItem(title: "Sur le bureau (derrière)", action: #selector(setPin(_:)), keyEquivalent: "")
        desk.target = self
        desk.tag = 1
        desk.state = Settings.shared.pin == "desktop" ? .on : .off
        pos.addItem(above)
        pos.addItem(desk)
        pos.addItem(.separator())
        pos.addItem(item("Recentrer la fenêtre", #selector(resetPosition)))
        posItem.submenu = pos
        menu.addItem(posItem)

        let sizeItem = NSMenuItem(title: "Taille", action: nil, keyEquivalent: "")
        let sz = NSMenu()
        for (i, n) in sizeNames.enumerated() {
            let it = NSMenuItem(title: n, action: #selector(setSize(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.state = i == Settings.shared.sizeIndex ? .on : .off
            sz.addItem(it)
        }
        sizeItem.submenu = sz
        menu.addItem(sizeItem)

        menu.addItem(.separator())
        menu.addItem(item("Afficher / masquer le widget", #selector(toggleVisible)))
        menu.addItem(item("Effacer l'historique", #selector(clearHistory)))
        let auto = item("Lancer au démarrage de session", #selector(toggleAutoStart))
        auto.state = FileManager.default.fileExists(atPath: LAUNCH_AGENT) ? .on : .off
        menu.addItem(auto)
        let quit = NSMenuItem(title: "Quitter SysPulse \(APP_VERSION)",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        view.menu = menu
        statusItem?.menu = menu
        statusItem?.button?.toolTip = "SysPulse — \(Settings.shared.active.display)"
    }

    /** Icône dans la barre des menus : le clic gauche ouvre le même menu, utile
     *  quand le widget est masqué ou calé sur le bureau. */
    func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let img = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "SysPulse") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "◷"
            }
            button.toolTip = "SysPulse — \(Settings.shared.active.display)"
        }
        statusItem = item
        diagLog("statusItem: visible=\(item.isVisible) button=\(item.button?.frame ?? .zero)")
    }

    @objc func toggleVisible() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self
        return it
    }

    // -- actions ------------------------------------------------------------

    @objc func toggleMetric(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let s = Settings.shared
        if s.panels.contains(raw) {
            guard s.panels.count > 1 else { rebuildMenu(); return }
            s.panels.removeAll { $0 == raw }
        } else {
            s.panels = Metric.allCases.map { $0.rawValue }.filter { $0 == raw || s.panels.contains($0) }
        }
        s.save()
        applySize()
    }

    @objc func toggleTemp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let s = Settings.shared
        if s.temps.contains(id) { s.temps.removeAll { $0 == id } } else { s.temps.append(id) }
        s.save()
        rebuildMenu()
    }

    @objc func allTempsOn() {
        let s = Settings.shared
        s.temps = monitor.discoveredTemps
        if !s.panels.contains("temp") {
            s.panels = Metric.allCases.map { $0.rawValue }.filter { $0 == "temp" || s.panels.contains($0) }
        }
        s.save()
        applySize()
    }

    @objc func allTempsOff() {
        Settings.shared.temps = []
        Settings.shared.save()
        rebuildMenu()
    }

    @objc func switchTarget(_ sender: NSMenuItem) {
        Settings.shared.activeIndex = sender.tag
        Settings.shared.save()
        monitor.clearHistory()
        monitor.sampler.restart()
        rebuildMenu()
    }

    @objc func setInterval(_ sender: NSMenuItem) {
        Settings.shared.interval = Double(sender.tag)
        Settings.shared.save()
        monitor.clearHistory()
        monitor.sampler.restart()
        rebuildMenu()
    }

    @objc func setPin(_ sender: NSMenuItem) {
        Settings.shared.pin = sender.tag == 1 ? "desktop" : "floating"
        panel.level = pinLevel(Settings.shared.pin)
        Settings.shared.save()
        rebuildMenu()
    }

    @objc func setSize(_ sender: NSMenuItem) {
        Settings.shared.sizeIndex = sender.tag
        Settings.shared.save()
        applySize()
    }

    @objc func resetPosition() {
        guard let vf = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: vf.maxX - panel.frame.width - 24, y: vf.maxY - panel.frame.height - 24))
    }

    @objc func clearHistory() { monitor.clearHistory() }

    @objc func reloadConfig() {
        Settings.shared.load()
        monitor.clearHistory()
        monitor.sampler.restart()
        applySize()
    }

    @objc func openConfig() {
        if !FileManager.default.fileExists(atPath: CONFIG_PATH) { Settings.shared.save() }
        shellRun("/usr/bin/open", ["-R", CONFIG_PATH])
    }

    @objc func removeTarget() {
        let s = Settings.shared
        guard s.targets.count > 1 else { return }
        let t = s.active
        let alert = NSAlert()
        alert.messageText = "Retirer « \(t.display) » ?"
        alert.informativeText = "La cible est supprimée de \(CONFIG_PATH)."
        alert.addButton(withTitle: "Retirer")
        alert.addButton(withTitle: "Annuler")
        activateApp()
        if alert.runModal() == .alertFirstButtonReturn {
            s.targets.remove(at: min(max(s.activeIndex, 0), s.targets.count - 1))
            s.activeIndex = 0
            s.save()
            monitor.clearHistory()
            monitor.sampler.restart()
            rebuildMenu()
        }
    }

    @objc func addTargetServer() {
        let alert = NSAlert()
        alert.messageText = "Ajouter un serveur Linux"
        alert.informativeText = "Connexion SSH par clé (sans mot de passe) depuis ce Mac.\nAlias ~/.ssh/config, hôte, ou user@hôte : un des trois suffit."
        let w: CGFloat = 330
        let h: CGFloat = 132
        let wrap = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        func field(_ ph: String, _ y: CGFloat) -> NSTextField {
            let f = NSTextField(frame: NSRect(x: 0, y: y, width: w, height: 24))
            f.placeholderString = ph
            f.font = NSFont.systemFont(ofSize: 12)
            wrap.addSubview(f)
            return f
        }
        let fName = field("Nom affiché (ex : serveur1)", h - 26)
        let fHost = field("Alias SSH ou hôte (ex : mon-alias, 10.0.0.5)", h - 54)
        let fUser = field("Utilisateur (vide si l'alias le fournit)", h - 82)
        let fPort = field("Port (vide = 22)", h - 110)
        alert.accessoryView = wrap
        alert.addButton(withTitle: "Ajouter")
        alert.addButton(withTitle: "Annuler")
        alert.window.initialFirstResponder = fHost
        activateApp()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let host = fHost.stringValue.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        var name = fName.stringValue.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = host }
        var t = Target(name: name, host: host)
        t.user = fUser.stringValue.trimmingCharacters(in: .whitespaces)
        t.port = fPort.stringValue.trimmingCharacters(in: .whitespaces)
        let s = Settings.shared
        s.targets.append(t)
        s.activeIndex = s.targets.count - 1
        s.save()
        monitor.clearHistory()
        monitor.sampler.restart()
        rebuildMenu()
    }

    @objc func toggleAutoStart() {
        let fm = FileManager.default
        if fm.fileExists(atPath: LAUNCH_AGENT) {
            shellRun("/bin/launchctl", ["bootout", "gui/\(getuid())/\(LAUNCH_LABEL)"])
            try? fm.removeItem(atPath: LAUNCH_AGENT)
        } else {
            let exe = Bundle.main.bundlePath + "/Contents/MacOS/SysPulse"
            let dir = (LAUNCH_AGENT as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Label</key><string>\(LAUNCH_LABEL)</string>
              <key>ProgramArguments</key><array><string>\(exe)</string></array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
            </dict>
            </plist>
            """
            try? plist.write(toFile: LAUNCH_AGENT, atomically: true, encoding: .utf8)
            shellRun("/bin/launchctl", ["bootstrap", "gui/\(getuid())", LAUNCH_AGENT])
        }
        rebuildMenu()
    }
}

// --------------------------------------------------------------------------

let app = NSApplication.shared

// Instance unique : un doublon (relance du launchd + ouverture manuelle) fait
// se chevaucher deux panneaux identiques et rend le clic droit imprévisible.
let me = ProcessInfo.processInfo.processIdentifier
let others = NSRunningApplication.runningApplications(withBundleIdentifier: "fr.syspulse.widget")
    .filter { $0.processIdentifier != me }
if let first = others.first {
    first.activate()
    exit(0)
}

let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
