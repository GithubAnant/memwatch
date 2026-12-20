import Cocoa
import Combine
import ServiceManagement
import WebKit

let defaults = UserDefaults.standard
enum Key {
  static let menuBar = "menuBarMode", showUsage = "showUsageInMenuBar", refresh = "refreshSeconds"
}
struct Proc: Codable, Identifiable {
  let pid: Int32, start: UInt64, name: String, bytes: Int64, cmprs: Int64?, estimated: Bool,
    fallback: Bool,
    missing: Bool
  var id: Int32 { pid }
  var safe: Bool {
    start != 0 && pid > 1 && pid != getpid()
      && !["loginwindow", "launchd", "WindowServer", "kernel_task"].contains(name)
  }
  var display: String { missing ? "—" : (estimated ? "≈" : "") + fmt(bytes) }
}
struct GroupRow: Codable, Identifiable {
  let id: String, name: String, bytes: Int64, procs: [Proc], growth: Int64?, rising: Bool,
    trend: [[Int64]]
  var bundle: Bool { id.hasSuffix(".app") }
}
struct Sample: Codable {
  let total, used, wired, compressed, cached, swap, swap_total: Int64
  let available: Int?
  let apps: [GroupRow], history: [[Int64]], history_error: Bool, skipped: Int
}
struct Batch: Codable { let rows, large: [Entry] }
struct Entry: Codable, Identifiable {
  let path: String, dir: Bool, bytes: Int64, partial: Bool
  var id: String { path }
  var url: URL { URL(fileURLWithPath: path) }
}
func fmt(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .binary) }
func decode<T: Decodable>(_ p: UnsafeMutablePointer<CChar>?, as type: T.Type) -> T? {
  guard let p else { return nil }
  defer { mw_free(p) }
  return try? JSONDecoder().decode(type, from: Data(bytes: p, count: strlen(p)))
}
let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  .appendingPathComponent("Memwatch")
let home = FileManager.default.homeDirectoryForCurrentUser
let model = Model()
final class Model: ObservableObject {
  @Published var sample: Sample?
  @Published var failed = false
  @Published var filling = false
  @Published var tab = "Memory"
  var disk: Bool { tab == "Disk" }
  @Published var warning: String?
  @Published var large = [Entry]()
  @Published var capacity: String = ""
  @Published var folder = home
  @Published var entries = [Entry]()
  @Published var scanning = false
  @Published var incomplete = false
  @Published var sizes = [String: Int64]()
  private var token: UInt64 = 0
  private var cache = [URL: (Date, [Entry], [Entry], String)]()
  private var pending = Set<String>()
  private let sizesQueue = DispatchQueue(label: "bundle-sizes", qos: .background)
  func size(_ path: String) {
    guard sizes[path] == nil, pending.insert(path).inserted else { return }
    sizesQueue.async {
      let bytes = mw_size(path)
      DispatchQueue.main.async {
        self.sizes[path] = bytes
        self.pending.remove(path)
      }
    }
  }
  func receive(_ rows: [Entry], _ generation: UInt64) {
    guard generation == token else { return }
    entries.append(contentsOf: rows)
    entries.sort { $0.bytes > $1.bytes }
  }
  func stop() {
    token = mw_cancel()
    scanning = false
  }
  func scan(_ url: URL, force: Bool = false) {
    stop()
    folder = url
    incomplete = false
    if !force, let (date, rows, files, space) = cache[url], Date().timeIntervalSince(date) < 120 {
      capacity = space
      large = files
      entries = rows
      return
    }
    capacity = ""
    large = []
    scanning = true
    entries = []
    let generation = token
    DispatchQueue.global(qos: .utility).async {
      if let info = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
        let free = info[.systemFreeSize] as? NSNumber, let total = info[.systemSize] as? NSNumber
      {
        DispatchQueue.main.async {
          if self.token == generation {
            self.capacity = fmt(free.int64Value) + " free of " + fmt(total.int64Value)
          }
        }
      }
      let ok = mw_scan(url.path, generation) { ptr, t in
        guard let rows = decode(ptr, as: Batch.self) else { return }
        DispatchQueue.main.async {
          guard model.token == t else { return }
          model.receive(rows.rows, t)
          model.large = rows.large
        }
      }
      DispatchQueue.main.async {
        guard self.token == generation else { return }
        self.scanning = false
        self.incomplete = !ok || self.entries.contains { $0.partial }
        if !self.incomplete && self.entries.count < 10000 {
          if self.cache.count >= 8, let key = self.cache.min(by: { $0.value.0 < $1.value.0 })?.key {
            self.cache.removeValue(forKey: key)
          }
          self.cache[url] = (Date(), self.entries, self.large, self.capacity)
        }
      }
    }
  }
}
// Explicit drag region over the blank top bar. Needed because the webview sits under the transparent titlebar
// and swallows its clicks. Only this strip drags; the page header under it holds no controls, and the traffic
// lights live in the titlebar layer above it, so they keep working.
final class DragStrip: NSView {
  weak var web: WKWebView?
  override func mouseDown(with e: NSEvent) {
    guard e.clickCount == 2 else { return window?.performDrag(with: e) ?? () }
    // honor System Settings > Desktop & Dock > "Double-click a window's title bar to"
    switch defaults.string(forKey: "AppleActionOnDoubleClick") {
    case "Minimize": window?.performMiniaturize(nil)
    case "None": break
    default: window?.performZoom(nil)
    }
  }
  override func scrollWheel(with e: NSEvent) { web?.scrollWheel(with: e) }  // scrolling over the bar still scrolls
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler {
  var window: NSWindow!
  var strip: DragStrip!
  var web: WKWebView!
  var statusItem: NSStatusItem?
  let popover = NSPopover()
  var settings: NSWindow?
  var usageBox: NSButton!
  var menuBarBox: NSButton?
  var lastUsed: Double?
  var usageTimer: Timer?
  var busy = false
  var pressureSince: TimeInterval?
  var pressure = DispatchSource.makeMemoryPressureSource(
    eventMask: [.warning, .critical, .normal], queue: .main)
  var elevated = false
  func checkPressure(_ s: Sample) {
    let now = ProcessInfo.processInfo.systemUptime
    if elevated || (s.available ?? 100) < 15 {
      if pressureSince == nil { pressureSince = now }
      if now - (pressureSince ?? now) >= 30 && model.warning == nil {
        let apps = (s.apps.isEmpty ? (model.sample?.apps ?? []) : s.apps).filter { $0.bundle }
        let fastest = apps.max { ($0.growth ?? 0) < ($1.growth ?? 0) }
        let culprit = (fastest?.growth ?? 0) > 64 * 1024 * 1024 ? fastest : apps.first
        let detail = culprit.map { " · " + $0.name + " uses " + fmt($0.bytes) } ?? ""
        model.warning = "Sustained memory pressure" + detail
        statusItem?.button?.contentTintColor = .systemOrange
        statusItem?.button?.toolTip = model.warning
      }
    } else {
      pressureSince = nil
      if model.warning != nil {
        model.warning = nil
        statusItem?.button?.contentTintColor = nil
        statusItem?.button?.toolTip = nil
      }
    }
  }
  var menuBarMode: Bool { defaults.bool(forKey: Key.menuBar) }
  var lastFull = Date.distantPast
  func applicationDidFinishLaunching(_ n: Notification) {
    defaults.register(defaults: [Key.showUsage: true, Key.refresh: 3])
    try? FileManager.default.createDirectory(
      at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    pressure.setEventHandler { [weak self] in
      guard let self else { return }
      self.elevated = !self.pressure.data.contains(.normal)
      self.refresh()
    }
    pressure.resume()
    let config = WKWebViewConfiguration()
    config.userContentController.add(self, name: "mem")  // page -> native: Settings / Quit buttons
    web = WKWebView(frame: .zero, configuration: config)
    web.setValue(false, forKey: "drawsBackground")  // no white flash before the page paints in dark mode
    buildMenu()
    buildWindow()
    let vc = NSViewController()
    vc.view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 660))
    popover.contentViewController = vc
    popover.behavior = .transient
    applyMode()

  }
  func buildWindow() {
    // Native chrome kept (traffic lights, resize, fullscreen); title text hidden; page runs under the titlebar.
    // The empty unified toolbar makes the top strip taller with the traffic lights centered in it.
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1040, height: 780),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.title = "Memwatch"
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.toolbar = NSToolbar()
    window.toolbarStyle = .unified
    window.titlebarSeparatorStyle = .none
    window.minSize = NSSize(width: 420, height: 320)
    window.isReleasedWhenClosed = false
    window.delegate = self
    let root = NSView()
    window.contentView = root
    let tb = window.frame.height - window.contentLayoutRect.height
    strip = DragStrip(
      frame: NSRect(x: 0, y: root.bounds.height - tb, width: root.bounds.width, height: tb))
    strip.autoresizingMask = [.width, .minYMargin]  // stays pinned to the top on resize
    strip.web = web
    root.addSubview(strip)
    window.center()
    window.setFrameAutosaveName("main")
  }

  // One webview, moved between the window and the menu bar popover.
  func mount(in view: NSView, below: NSView? = nil) {
    web.removeFromSuperview()
    web.frame = view.bounds
    web.autoresizingMask = [.width, .height]
    view.addSubview(web, positioned: .below, relativeTo: below)
  }

  func applyMode() {
    if menuBarMode {
      if statusItem == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let img =
          Bundle.main.image(forResource: "menubar")
          ?? NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil)
        img?.size = NSSize(width: 18, height: 18)
        img?.isTemplate = true
        img?.accessibilityDescription = "Memwatch"
        item.button?.image = img
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(
          ofSize: NSFont.systemFontSize, weight: .regular)
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
      }
      window.orderOut(nil)
      mount(in: popover.contentViewController!.view)
    } else {
      popover.performClose(nil)
      if let s = statusItem { NSStatusBar.system.removeStatusItem(s) }
      statusItem = nil
      mount(in: window.contentView!, below: strip)
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    updateStatusTitle()
    startUsageTimer()
    loadPage()
  }

  func windowDidDeminiaturize(_ notification: Notification) { refresh() }
  private var nextRestricted: Timer?
  private var needsRefresh = false
  private var memoryVisible: Bool {
    model.tab == "Memory"
      && (menuBarMode
        ? popover.isShown : window.isVisible && !window.isMiniaturized && NSApp.isHidden == false)
  }
  func applicationDidUnhide(_ notification: Notification) { refresh() }
  private func fillRestricted() {
    guard memoryVisible, !model.filling, nextRestricted == nil else { return }
    model.filling = true
    nextRestricted = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
      guard let self else { return }
      self.nextRestricted = nil
      self.fillRestricted()
    }
    DispatchQueue.global(qos: .utility).async {
      let success = mw_refresh_restricted()
      DispatchQueue.main.async {
        model.filling = false
        guard success, self.memoryVisible else { return }
        if self.busy { self.needsRefresh = true } else { self.refresh() }
      }
    }
  }
  func refresh() {
    guard !busy else { return }
    let visible = menuBarMode ? popover.isShown : window.isVisible && !window.isMiniaturized
    let alertDue =
      pressureSince.map { ProcessInfo.processInfo.systemUptime - $0 >= 30 && model.warning == nil }
      ?? false
    let full = alertDue || (visible && !model.disk) || Date().timeIntervalSince(lastFull) >= 60

    if full { fillRestricted() }
    busy = true
    let path = support.appendingPathComponent("history.sqlite").path
    DispatchQueue.global(qos: .utility).async {
      let result = decode(mw_sample(full, path), as: Sample.self)
      DispatchQueue.main.async {
        self.busy = false
        defer {
          if self.needsRefresh {
            self.needsRefresh = false
            self.refresh()
          }
        }
        guard let s = result else {
          model.failed = true
          return
        }
        self.lastUsed = Double(s.used)
        self.checkPressure(s)
        self.updateStatusTitle()
        if full {
          self.lastFull = Date()
          model.failed = false
          model.sample = s
          if visible && !model.disk && self.pageReady { self.present(s) }
        }
      }
    }
  }
  func startUsageTimer() {
    usageTimer?.invalidate()
    usageTimer = Timer.scheduledTimer(
      withTimeInterval: Double(max(1, defaults.integer(forKey: Key.refresh))), repeats: true
    ) { [weak self] _ in self?.refresh() }
    refresh()
  }
  @objc func statusClicked() {
    guard let item = statusItem, let button = item.button else { return }
    if NSApp.currentEvent?.type == .rightMouseUp {
      let m = NSMenu()
      m.addItem(withTitle: "Open Memwatch", action: #selector(togglePopover), keyEquivalent: "")
        .target = self
      m.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        .target = self
      m.addItem(.separator())
      m.addItem(
        withTitle: "Quit Memwatch", action: #selector(NSApplication.terminate(_:)),
        keyEquivalent: "q")
      item.menu = m
      button.performClick(nil)  // shows the menu; cleared after so left click keeps opening the popover
      item.menu = nil
    } else {
      togglePopover()
    }
  }

  @objc func togglePopover() {
    guard let button = statusItem?.button else { return }
    if popover.isShown { return popover.performClose(nil) }
    NSApp.activate(ignoringOtherApps: true)
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    popover.contentViewController?.view.window?.makeKey()
    refresh()
    web.evaluateJavaScript("window.refreshNow && refreshNow()")  // timers were paused while hidden
  }

  func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
    guard m.frameInfo.isMainFrame else { return }
    switch (m.body as? [String: Any])?["action"] as? String {
    case "ready":
      sent.removeAll()
      pageReady = true
      model.tab = "Memory"
      model.stop()
      if let s = model.sample { present(s) }
      refresh()
    case "disk":
      guard let b = m.body as? [String: Any], let seq = b["seq"] as? Int else { return }
      let path = b["path"] as? String ?? ""
      let url = path.isEmpty ? home : URL(fileURLWithPath: path, isDirectory: true)
      if !model.disk || model.folder.path != url.path || b["force"] as? Bool == true {
        model.tab = "Disk"
        model.scan(url, force: b["force"] as? Bool == true)
      }
      presentDisk(seq)
    case "settings":
      popover.performClose(nil)
      openSettings()
    case "quit": NSApp.terminate(nil)
    case "kill": kill(m.body as? [String: Any] ?? [:])
    case "reveal":
      if let path = (m.body as? [String: Any])?["path"] as? String {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      }
    case "menubar":  // the in-page switch; keeps Settings' checkbox in sync
      let on = (m.body as? [String: Any])?["on"] as? Bool ?? false
      guard on != menuBarMode else { return }
      defaults.set(on, forKey: Key.menuBar)
      menuBarBox?.state = on ? .on : .off
      usageBox?.isEnabled = on
      applyMode()
      if on { DispatchQueue.main.async { self.togglePopover() } }  // show where it went
    default: break
    }
  }

  // Quit / Force quit from the page. Each target is [pid, executable name]; the name is re-checked so a pid
  // reused since the last sample is left alone. Quit on an app asks it nicely (it can save, and takes its
  // helpers with it); everything else gets SIGTERM, Force quit gets SIGKILL.
  func kill(_ b: [String: Any]) {
    let force = b["force"] as? Bool ?? false
    let protected: Set<String> = ["loginwindow", "WindowServer", "kernel_task", "launchd"]
    var done = 0
    var denied = 0
    var skipped = 0
    var targets: [(pid_t, String)] = []
    for t in b["targets"] as? [[Any]] ?? [] {
      guard t.count == 3, let n = t[0] as? NSNumber, let name = t[1] as? String else { continue }
      let pid = pid_t(truncating: n)
      var buf = [CChar](repeating: 0, count: 4096)
      let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
      if pid <= 1 || pid == getpid() || !mw_valid(pid, UInt64(t[2] as? String ?? "") ?? 0)
        || protected.contains(name)
        || (path as NSString).lastPathComponent != name
      {
        skipped += 1
        continue
      }
      targets.append((pid, name))
    }
    let apps = targets.compactMap { NSRunningApplication(processIdentifier: $0.0) }.filter {
      $0.activationPolicy != .prohibited
    }
    if !force && !apps.isEmpty {
      for a in apps { a.terminate() ? (done += 1) : (denied += 1) }
    } else {
      for (pid, _) in targets {
        if let a = NSRunningApplication(processIdentifier: pid), force {
          if a.forceTerminate() {
            done += 1
            continue
          }
        }
        if Darwin.kill(pid, force ? SIGKILL : SIGTERM) == 0 {
          done += 1
        } else if errno == EPERM {
          denied += 1
        } else {
          skipped += 1
        }
      }
    }
    web.evaluateJavaScript("window.killDone && killDone(\(done),\(denied),\(skipped))")
  }

  func updateStatusTitle() {
    guard let button = statusItem?.button else { return }
    if defaults.bool(forKey: Key.showUsage), let u = lastUsed {
      button.title = String(format: " %.1f GB", u / 1_073_741_824)
    } else {
      button.title = ""
    }
  }

  // MARK: Settings

  @objc func openSettings() {
    if settings == nil {
      let w = NSWindow(
        contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
      w.title = "Memwatch Settings"
      w.isReleasedWhenClosed = false
      let menuBar = NSButton(
        checkboxWithTitle: "Show dashboard in the menu bar", target: self,
        action: #selector(setMenuBar(_:)))
      menuBar.state = menuBarMode ? .on : .off
      menuBarBox = menuBar
      usageBox = NSButton(
        checkboxWithTitle: "Show memory used next to the menu bar icon", target: self,
        action: #selector(setUsage(_:)))
      usageBox.state = defaults.bool(forKey: Key.showUsage) ? .on : .off
      let login = NSButton(
        checkboxWithTitle: "Open at login", target: self, action: #selector(setLogin(_:)))
      login.state = SMAppService.mainApp.status == .enabled ? .on : .off
      let refresh = NSPopUpButton()
      for s in [1, 3, 5, 10] {
        refresh.addItem(withTitle: s == 1 ? "1 second" : "\(s) seconds")
        refresh.lastItem?.tag = s
      }
      refresh.selectItem(withTag: defaults.integer(forKey: Key.refresh))
      refresh.target = self
      refresh.action = #selector(setRefresh(_:))
      let row = NSStackView(views: [NSTextField(labelWithString: "Refresh every"), refresh])
      let stack = NSStackView(views: [menuBar, usageBox, login, row])
      stack.orientation = .vertical
      stack.alignment = .leading
      stack.spacing = 12
      stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
      w.contentView = stack
      w.setContentSize(stack.fittingSize)
      w.center()
      settings = w
    }
    usageBox.isEnabled = menuBarMode
    NSApp.activate(ignoringOtherApps: true)
    settings?.makeKeyAndOrderFront(nil)
  }

  @objc func setMenuBar(_ b: NSButton) {
    defaults.set(b.state == .on, forKey: Key.menuBar)
    usageBox.isEnabled = menuBarMode
    applyMode()
    NSApp.activate(ignoringOtherApps: true)
    settings?.makeKeyAndOrderFront(nil)  // keep Settings in front across the mode switch
  }

  @objc func setUsage(_ b: NSButton) {
    defaults.set(b.state == .on, forKey: Key.showUsage)
    updateStatusTitle()
    refresh()
  }

  @objc func setLogin(_ b: NSButton) {
    do {
      if b.state == .on {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
    } catch {
      b.state = b.state == .on ? .off : .on
      alert("Couldn't change Open at login: \(error.localizedDescription)")
    }
  }

  @objc func setRefresh(_ p: NSPopUpButton) {
    defaults.set(p.selectedTag(), forKey: Key.refresh)
    startUsageTimer()
    loadPage()
  }

  var icons = [String: String]()
  var pageReady = false
  var sent = Set<String>()
  private func iconPath(_ a: GroupRow) -> String? {
    if a.bundle { return a.id }
    switch a.name.lowercased() {
    case "cursor", "cursor agent", "cursor-agent", "cursor-cli", "cursor-tunnel":
      return "/Applications/Cursor.app"
    case "claude", "claude-code": return "/Applications/Claude.app"
    case "code", "code-server": return "/Applications/Visual Studio Code.app"
    case "opencode": return "/Applications/OpenCode.app"
    case "zsh", "bash", "fish", "sh": return "/System/Applications/Utilities/Terminal.app"
    case "python", "python3", "python3.12", "python3.13", "python3.14":
      return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.python.python")?.path
    default: return nil
    }
  }
  func present(_ s: Sample) {
    var updates = [String: String]()
    for a in s.apps {
      if a.bundle { model.size(a.id) }
      guard let path = iconPath(a) else { continue }
      if icons[path] == nil {
        guard FileManager.default.fileExists(atPath: path) else { continue }
        let icon = NSWorkspace.shared.icon(forFile: path)
        let rep = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8,
          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: 36, height: 36))
        NSGraphicsContext.restoreGraphicsState()
        icons[path] = rep.representation(using: .png, properties: [:])?.base64EncodedString()
      }
      if sent.insert(a.id).inserted { updates[a.id] = icons[path] }
    }
    guard let bytes = try? JSONEncoder().encode(s) else { return }
    let starts = Dictionary(
      s.apps.flatMap { $0.procs }.filter { $0.safe }.map { (String($0.pid), String($0.start)) },
      uniquingKeysWith: { first, _ in first })
    web.callAsyncJavaScript(
      "window.receive(JSON.parse(json),icons,sizes,starts,warning)",
      arguments: [
        "json": String(decoding: bytes, as: UTF8.self), "icons": updates, "sizes": model.sizes,
        "starts": starts, "warning": model.warning ?? "",
      ], in: nil, in: .page, completionHandler: nil)
  }
  func presentDisk(_ seq: Int) {
    let info = (try? FileManager.default.attributesOfFileSystem(forPath: model.folder.path)) ?? [:]
    let rows = model.entries.map { e -> [String: Any] in
      [
        "path": e.path, "name": e.url.lastPathComponent, "size": e.bytes, "dir": e.dir,
        "partial": e.partial, "denied": e.partial && e.bytes == 0,
      ]
    }
    let total = (info[.systemSize] as? NSNumber)?.int64Value ?? 0
    let free = (info[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    let files = model.large.map { e -> [String: Any] in
      ["path": e.path, "name": e.url.lastPathComponent, "size": e.bytes, "dir": false]
    }
    let d: [String: Any] = [
      "large": files, "path": model.folder.path, "home": home.path, "data": "/System/Volumes/Data",
      "entries": rows, "count": rows.count, "left": model.scanning ? 1 : 0,
      "at": Date().timeIntervalSince1970, "total": total, "free": free, "used": total - free,
      "error": model.incomplete && rows.isEmpty ? "No access" : "",
    ]
    web.callAsyncJavaScript(
      "window.receiveDisk(seq,d)", arguments: ["seq": seq, "d": d], in: nil, in: .page,
      completionHandler: nil)
  }
  func loadPage() {
    pageReady = false

    var q = "r=\(defaults.integer(forKey: Key.refresh))"
    if menuBarMode {
      q += "&menubar&tb=44"
    } else {
      let tb = Int(window.frame.height - window.contentLayoutRect.height)
      let tl = Int((window.standardWindowButton(.zoomButton)?.frame.maxX ?? 70) + 14)
      q += "&tb=\(tb)&tl=\(tl)" + (window.styleMask.contains(.fullScreen) ? "&fs" : "")
    }
    guard let url = Bundle.main.url(forResource: "Dashboard", withExtension: "html"),
      let html = try? String(contentsOf: url, encoding: .utf8)
    else { return }
    web.loadHTMLString(html.replacingOccurrences(of: "__PARAMS__", with: q), baseURL: nil)
  }

  @objc func historyView() { web.evaluateJavaScript("showHistory()") }
  @objc func largeView() { web.evaluateJavaScript("showLarge()") }
  @objc func reload() { loadPage() }

  // no traffic lights in fullscreen, so the page drops their inset
  func windowWillEnterFullScreen(_ n: Notification) { setFullscreen(true) }
  func windowWillExitFullScreen(_ n: Notification) { setFullscreen(false) }
  func setFullscreen(_ on: Bool) {
    web.evaluateJavaScript("document.documentElement.classList.toggle('fs', \(on))")
  }

  func alert(_ msg: String) {
    let a = NSAlert()
    a.messageText = "Memwatch"
    a.informativeText = msg
    a.runModal()
  }

  // Window mode quits with its window; menu bar mode lives in the status item.
  func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool {
    !menuBarMode
  }

  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if menuBarMode { togglePopover() } else { window.makeKeyAndOrderFront(nil) }
    return false
  }

  func buildMenu() {
    let main = NSMenu()
    func sub(_ title: String, _ items: [NSMenuItem]) {
      let m = NSMenu(title: title)
      items.forEach(m.addItem)
      let i = NSMenuItem()
      i.submenu = m
      main.addItem(i)
    }
    func item(_ title: String, _ action: Selector, _ key: String, target: AnyObject? = nil)
      -> NSMenuItem
    {
      let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
      i.target = target
      return i
    }
    sub(
      "Memwatch",
      [
        item("About Memwatch", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
        .separator(),
        item("Settings…", #selector(openSettings), ",", target: self),
        .separator(),
        item("Hide Memwatch", #selector(NSApplication.hide(_:)), "h"),
        item("Quit Memwatch", #selector(NSApplication.terminate(_:)), "q"),
      ])
    sub(
      "Edit",
      [
        item("Cut", #selector(NSText.cut(_:)), "x"),
        item("Copy", #selector(NSText.copy(_:)), "c"),
        item("Paste", #selector(NSText.paste(_:)), "v"),
        item("Select All", #selector(NSText.selectAll(_:)), "a"),
      ])
    sub(
      "View",
      [
        item("Memory History", #selector(historyView), "1", target: self),
        item("Large Files", #selector(largeView), "2", target: self), .separator(),
        item("Reload", #selector(reload), "r", target: self),
      ])
    sub(
      "Window",
      [
        item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        item("Close", #selector(NSWindow.performClose(_:)), "w"),
      ])
    NSApp.mainMenu = main
  }

}
let delegate = AppDelegate()
if CommandLine.arguments.contains("--benchmark") {
  let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: tmp) }
  if CommandLine.arguments.contains("--coverage") {
    let initial = decode(mw_sample(true, nil), as: Sample.self)!
    let t = CFAbsoluteTimeGetCurrent()
    guard mw_refresh_restricted() else { exit(1) }
    print(
      "Native missing", initial.skipped, "fallback ms", Int((CFAbsoluteTimeGetCurrent() - t) * 1000)
    )
  }
  for _ in 0..<5 {
    let t = CFAbsoluteTimeGetCurrent()
    guard let sample = decode(mw_sample(true, tmp.path), as: Sample.self), !sample.history_error
    else {
      fputs("Sampling failed\n", stderr)
      exit(1)
    }
    print(
      String(format: "%.2f ms", (CFAbsoluteTimeGetCurrent() - t) * 1000),
      sample.apps.flatMap { $0.procs }.count, "processes", sample.skipped, "unavailable",
      sample.apps.flatMap { $0.procs }.filter { $0.fallback }.count, "from top", sample.used, "used"
    )
  }
} else {
  let app = NSApplication.shared
  app.delegate = delegate
  app.run()
}
