import Cocoa
import ServiceManagement
import SwiftUI

let defaults = UserDefaults.standard
enum Key {
  static let menuBar = "menuBarMode", showUsage = "showUsageInMenuBar", refresh = "refreshSeconds"
}
struct Proc: Decodable, Identifiable {
  let pid: Int32, start: UInt64, name: String, bytes: Int64, estimated: Bool, fallback: Bool,
    missing: Bool
  var id: Int32 { pid }
  var safe: Bool {
    start != 0 && pid > 1 && pid != getpid()
      && !["loginwindow", "launchd", "WindowServer", "kernel_task"].contains(name)
  }
  var display: String { missing ? "—" : (estimated ? "≈" : "") + fmt(bytes) }
}
struct GroupRow: Decodable, Identifiable {
  let id: String, name: String, bytes: Int64, procs: [Proc], growth: Int64?, rising: Bool,
    trend: [[Int64]]
  var bundle: Bool { id.hasSuffix(".app") }
}
struct Sample: Decodable {
  let total, used, wired, compressed, cached, swap: Int64
  let available: Int?
  let apps: [GroupRow], history: [[Int64]], history_error: Bool, skipped: Int
}
struct Batch: Decodable { let rows, large: [Entry] }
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
let palette: [Color] = [
  Color(red: 0.22, green: 0.58, blue: 1), Color(red: 0.55, green: 0.44, blue: 0.97),
  Color(red: 1, green: 0.58, blue: 0.18), Color(red: 0.08, green: 0.73, blue: 0.54), .pink,
  .secondary,
]
struct Pixels: View {
  let parts: [Int64]
  let total: Int64
  var shades: [Color] = palette
  var body: some View {
    Canvas { ctx, size in
      guard total > 0 else { return }
      let step: CGFloat = 2
      let matrix = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]
      var left: CGFloat = 0
      for (i, n) in parts.enumerated() {
        let width = size.width * CGFloat(max(0, n)) / CGFloat(total)
        var path = Path()
        for x in 0..<Int(width / step) {
          let density = 15 - Double(x) * 8 / max(1, Double(width / step))
          for y in 0..<Int(size.height / step) where Double(matrix[y % 4 * 4 + x % 4]) < density {
            path.addRect(
              CGRect(x: left + CGFloat(x) * step, y: CGFloat(y) * step, width: step, height: step))
          }
        }
        ctx.fill(path, with: .color(shades[i % shades.count]))
        left += width
      }
    }.background(Color.primary.opacity(0.055)).clipShape(RoundedRectangle(cornerRadius: 2))
  }
}
struct Graph: View {
  let points: [[Int64]]
  let color: Color
  var body: some View {
    Canvas { ctx, size in
      guard let start = points.first, let end = points.last else { return }
      let values = points.map { $0[1] }
      let lo = values.min() ?? 0
      let hi = values.max() ?? 0
      let span = CGFloat(max(hi - lo, 8 << 20))
      let period = CGFloat(max(60, end[0] - start[0]))
      var prev: CGPoint?
      var line = Path()
      var dots = Path()
      for (i, p) in points.enumerated() {
        let pt = CGPoint(
          x: size.width * CGFloat(p[0] - start[0]) / period,
          y: size.height * (0.86 - 0.74 * CGFloat(p[1] - lo) / span))
        if let a = prev, p[0] - points[i - 1][0] <= 125 {
          line.addLine(to: pt)
          for x in stride(from: ceil(a.x / 3) * 3, to: pt.x, by: 3) {
            let y = a.y + (pt.y - a.y) * (x - a.x) / max(0.1, pt.x - a.x)
            for j in Int(ceil(y / 3))..<Int(ceil(size.height / 3)) where (Int(x / 3) + j) % 2 == 0 {
              dots.addRect(CGRect(x: x, y: CGFloat(j) * 3, width: 1.8, height: 1.8))
            }
          }
        } else {
          line.move(to: pt)
          ctx.fill(
            Path(
              ellipseIn: CGRect(
                x: min(max(0, pt.x - 1.5), max(0, size.width - 3)), y: pt.y - 1.5, width: 3,
                height: 3)), with: .color(color))
        }
        prev = pt
      }
      ctx.fill(dots, with: .color(color.opacity(0.54)))
      ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
    }.clipped()
  }
}
struct Dashboard: View {
  @ObservedObject var m: Model
  @Environment(\.colorScheme) var scheme
  @State private var query = ""
  @State private var expanded = Set<String>()
  @State private var sort = "RAM"
  @State private var victim: GroupRow?
  @State private var selected: String?
  @State private var large = false
  @State private var hovered: String?
  var surface: Color { scheme == .dark ? Color(white: 0.065) : Color(white: 0.995) }
  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 16) {
        ForEach(["Memory", "History", "Disk"], id: \.self) { name in
          Button {
            m.tab = name
          } label: {
            Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(
              m.tab == name ? Color.primary : .secondary
            ).padding(.vertical, 9)
              .overlay(alignment: .bottom) {
                if m.tab == name { Capsule().fill(palette[0]).frame(height: 2) }
              }
          }.buttonStyle(.plain)
        }
        Spacer(minLength: 4)
        HStack(spacing: 5) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField(m.disk ? "Filter files" : "Filter apps", text: $query).textFieldStyle(.plain)
          if !query.isEmpty {
            Button {
              query = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
            }.buttonStyle(.plain)
          }
        }.padding(.horizontal, 8).frame(width: 154, height: 26).background(
          Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
        Button {
          delegate.reload()
        } label: {
          Image(systemName: "arrow.clockwise")
        }.buttonStyle(.plain).help("Refresh")
        Button {
          delegate.openSettings()
        } label: {
          Image(systemName: "gearshape")
        }.buttonStyle(.plain).help("Settings")
      }.padding(.horizontal, 20).padding(.vertical, 9)
      Divider()
      if let warning = m.warning {
        HStack {
          Image(systemName: "exclamationmark.triangle.fill")
          Text(warning)
          Spacer()
        }.font(.callout).foregroundColor(.orange).padding(10).background(Color.orange.opacity(0.09))
      }
      if m.disk {
        diskView
      } else if let s = m.sample {
        if m.tab == "History" { history(s) } else { memory(s) }
      } else {
        Spacer()
        if m.failed { Text("Sample failed. Retrying…") } else { ProgressView() }
        Spacer()
      }
    }.background(surface)
      .onChange(of: m.tab) { tab in
        query = ""
        large = false
        if tab == "Disk" {
          m.scan(m.folder)
        } else {
          m.stop()
          delegate.refresh()
        }
      }
      .alert(
        "Quit \(victim?.name ?? "")?",
        isPresented: Binding(get: { victim != nil }, set: { if !$0 { victim = nil } }),
        presenting: victim
      ) { g in
        Button("Quit") { delegate.quit(g, false) }
        Button("Force Quit", role: .destructive) { delegate.quit(g, true) }
        Button("Cancel", role: .cancel) {}
      } message: { g in
        Text(
          "\(g.bundle ? g.id : "PID \(g.procs[0].pid)")\n\(g.procs.count) process(es). Force Quit can discard unsaved work."
        )
      }
  }
  func filtered(_ s: Sample) -> [GroupRow] {
    let rows = s.apps.filter { a in
      query.isEmpty || a.name.localizedCaseInsensitiveContains(query)
        || a.procs.contains {
          $0.name.localizedCaseInsensitiveContains(query) || String($0.pid).contains(query)
        }
    }
    switch sort {
    case "Name":
      return rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    case "Growth": return rows.sorted { ($0.growth ?? .min) > ($1.growth ?? .min) }
    case "Disk": return rows.sorted { (m.sizes[$0.id] ?? -1) > (m.sizes[$1.id] ?? -1) }
    default: return rows
    }
  }
  func metric(_ title: String, _ value: String, _ detail: String, _ color: Color = .primary)
    -> some View
  {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).foregroundStyle(.secondary).font(.system(size: 12))
      Text(value).font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
        .foregroundColor(color).lineLimit(1).minimumScaleFactor(0.65)
      Text(detail).foregroundStyle(.secondary).font(.caption).lineLimit(1)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
  func legend(_ labels: [String], _ parts: [Int64]) -> some View {
    HStack(spacing: 13) {
      ForEach(labels.indices, id: \.self) { i in
        HStack(spacing: 4) {
          RoundedRectangle(cornerRadius: 1).fill(palette[i]).frame(width: 7, height: 7)
          Text(labels[i] + " " + fmt(parts[i])).lineLimit(1).minimumScaleFactor(0.75)
        }
      }
      Spacer(minLength: 0)
    }.font(.caption).foregroundStyle(.secondary)
  }
  func heading(_ name: String, _ field: String, _ width: CGFloat) -> some View {
    Button {
      sort = field
      if field == "Disk" { for a in m.sample?.apps ?? [] where a.bundle { m.size(a.id) } }
    } label: {
      HStack(spacing: 3) {
        Text(name)
        if sort == field {
          Image(systemName: field == "Name" ? "arrow.up" : "arrow.down").font(
            .system(size: 9, weight: .bold))
        }
      }.frame(width: width, alignment: .trailing)
    }.buttonStyle(.plain)
  }
  @ViewBuilder func memory(_ s: Sample) -> some View {
    let parts = [s.used - s.compressed - s.wired, s.wired, s.compressed, s.cached]
    let p = s.available ?? 100
    VStack(spacing: 11) {
      HStack(spacing: 10) {
        metric("Memory used", fmt(s.used), "of " + fmt(s.total))
        metric("Swap used", fmt(s.swap), "On disk")
        metric("Compressed", fmt(s.compressed), "In memory")
        metric(
          "Pressure", s.available == nil ? "—" : p < 15 ? "High" : p < 35 ? "Elevated" : "Normal",
          s.available.map { "\($0)% available" } ?? "Unavailable",
          p < 15 ? .red : p < 35 ? .orange : palette[3])
      }
      Pixels(parts: parts, total: s.total).frame(height: 14)
      legend(["App", "Wired", "Compressed", "Cached"], parts)
    }.padding(20)
    if let a = s.apps.first(where: { $0.rising }) {
      Button {
        selected = a.id
        m.tab = "History"
      } label: {
        Label("\(a.name) grew \(fmt(a.growth ?? 0)) in ~10 min  ›", systemImage: "arrow.up.right")
      }.buttonStyle(.plain).foregroundStyle(.orange).padding(.bottom, 10)
    }
    HStack(spacing: 8) {
      Button {
        sort = "Name"
      } label: {
        Text(sort == "Name" ? "App ↑" : "App")
      }.buttonStyle(.plain)
      Spacer()
      heading("On disk", "Disk", 74)
      heading("10 min", "Growth", 76)
      heading("RAM", "RAM", 80)
      Color.clear.frame(width: 68, height: 1)
    }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).padding(.horizontal, 20)
      .frame(height: 30).background(Color.primary.opacity(0.04))
    let rows = filtered(s)
    ScrollView {
      LazyVStack(spacing: 0) {
        ForEach(rows) { a in
          row(a, s.apps.first?.bytes ?? 1)
          if expanded.contains(a.id) {
            ForEach(a.procs) { p in
              HStack {
                Text(p.name).lineLimit(1)
                Text(String(p.pid)).foregroundStyle(.secondary)
                Spacer()
                Text(p.display)
                quitButton(
                  GroupRow(
                    id: "pid:\(p.pid)", name: p.name, bytes: p.bytes, procs: [p], growth: nil,
                    rising: false, trend: []))
              }.padding(.leading, 54).padding(.trailing, 20).frame(height: 29).font(.caption)
                .background(Color.primary.opacity(0.035))
            }
          }
        }
        if rows.isEmpty { Text("No matching processes").foregroundStyle(.secondary).padding(30) }
      }
    }
    Divider()
    HStack {
      Circle().fill(m.failed ? Color.orange : palette[3]).frame(width: 6, height: 6)
      Text(
        m.failed
          ? "Refresh failed"
          : s.history_error ? "History unavailable" : "\(s.apps.flatMap{$0.procs}.count) processes")
      Spacer()
      Text(
        s.skipped == 0
          ? "All readings available"
          : m.filling ? "Reading system processes…" : "\(s.skipped) unavailable"
      ).help(
        "Restricted readings refresh every 15 seconds while Memory is open. ≈ means resident size.")
    }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 30)
  }
  func quitButton(_ a: GroupRow) -> some View {
    let enabled = a.procs.contains { $0.safe }
    return Button {
      victim = a
    } label: {
      Image(systemName: "xmark.circle").font(.system(size: 13)).foregroundStyle(.secondary).frame(
        width: 18, height: 22)
    }.buttonStyle(.plain).help("Quit \(a.name)").accessibilityLabel("Quit \(a.name)").opacity(
      enabled ? 1 : 0
    ).disabled(!enabled)
  }
  func row(_ a: GroupRow, _ maximum: Int64) -> some View {
    HStack(spacing: 8) {
      Button {
        if !expanded.insert(a.id).inserted { expanded.remove(a.id) }
      } label: {
        HStack(spacing: 7) {
          Image(systemName: expanded.contains(a.id) ? "chevron.down" : "chevron.right").font(
            .system(size: 9, weight: .semibold)
          ).foregroundStyle(.secondary).frame(width: 9)
          if a.bundle {
            AppIcon(path: a.id, pid: a.procs[0].pid)
          } else {
            ProcessIcon(proc: a.procs[0])
          }
          Text(a.name).lineLimit(1).truncationMode(.middle).font(.system(size: 13, weight: .medium))
          Text(a.bundle ? "\(a.procs.count)" : String(a.procs[0].pid)).font(.caption)
            .foregroundStyle(.tertiary)
          Spacer(minLength: 0)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help(a.id)
      Text(m.sizes[a.id].flatMap { $0 >= 0 ? fmt($0) : nil } ?? "—").foregroundStyle(.secondary)
        .frame(width: 74, alignment: .trailing)
      Text(a.growth.map { ($0 > 0 ? "+" : "") + fmt($0) } ?? "—").foregroundColor(
        a.rising ? .orange : .secondary
      ).frame(width: 76, alignment: .trailing)
      Text(a.procs.count == 1 ? a.procs[0].display : fmt(a.bytes)).frame(
        width: 80, alignment: .trailing)
      HStack(spacing: 8) {
        Pixels(parts: [a.bytes], total: maximum).frame(width: 42, height: 8)
        quitButton(a)
      }
    }.monospacedDigit().font(.system(size: 12)).lineLimit(1).padding(.horizontal, 20).frame(
      height: 38
    )
    .background(Color.primary.opacity(hovered == a.id ? 0.055 : 0)).overlay(alignment: .bottom) {
      Divider().opacity(0.45).padding(.horizontal, 20)
    }
    .onHover { if $0 { hovered = a.id } else if hovered == a.id { hovered = nil } }
    .onAppear { if a.bundle { m.size(a.id) } }
  }
  @ViewBuilder func history(_ s: Sample) -> some View {
    let apps = s.apps.filter {
      $0.bundle && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
    }.sorted { ($0.growth ?? .min) > ($1.growth ?? .min) }
    let picked = s.apps.first { $0.id == selected }
    let points = picked?.trend ?? s.history
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(picked?.name ?? "All memory").font(.headline)
        if picked != nil { Button("Reset") { selected = nil }.controlSize(.small) }
        Spacer()
        Text(fmt(picked?.bytes ?? s.used)).font(
          .system(size: 22, weight: .semibold, design: .rounded)
        ).monospacedDigit()
      }
      if points.count > 1 {
        Graph(points: points, color: palette[0]).frame(height: 98).background(
          Color.primary.opacity(0.025))
        HStack {
          Text(Date(timeIntervalSince1970: Double(points[0][0])), style: .time)
          Spacer()
          Text("Peak " + fmt(points.map { $0[1] }.max() ?? 0))
          Spacer()
          Text(Date(timeIntervalSince1970: Double(points.last![0])), style: .time)
        }.font(.caption).foregroundStyle(.secondary)
      } else {
        Text("Recording once a minute. The graph starts with two samples.").foregroundStyle(
          .secondary
        ).frame(maxWidth: .infinity, minHeight: 76).background(
          Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
      }
    }.padding(20)
    HStack {
      Text("App")
      Spacer()
      Text("Last hour")
      Text("10 min").frame(width: 90, alignment: .trailing)
      Text("Now").frame(width: 84, alignment: .trailing)
    }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 30)
      .background(Color.primary.opacity(0.04))
    ScrollView {
      LazyVStack(spacing: 0) {
        ForEach(apps) { a in
          Button {
            selected = a.id
          } label: {
            HStack {
              AppIcon(path: a.id, pid: a.procs[0].pid)
              Text(a.name).lineLimit(1)
              Spacer()
              if a.rising {
                Image(systemName: "arrow.up.right").foregroundStyle(.orange).help(
                  "Sustained growth, possible leak")
              }
              Graph(points: a.trend, color: a.rising ? .orange : palette[0]).frame(
                width: 100, height: 24)
              Text(a.growth.map { ($0 > 0 ? "+" : "") + fmt($0) } ?? "—").frame(
                width: 90, alignment: .trailing
              ).foregroundStyle(.secondary)
              Text(fmt(a.bytes)).frame(width: 84, alignment: .trailing)
            }.padding(.horizontal, 20).frame(height: 39).background(
              Color.accentColor.opacity(a.id == selected ? 0.1 : 0)
            ).contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }
    }
  }
  @ViewBuilder var diskView: some View {
    let sum = m.entries.reduce(Int64(0)) { $0 + $1.bytes }
    let top = Array(m.entries.prefix(5))
    let parts = top.map { $0.bytes } + [sum - top.reduce(0) { $0 + $1.bytes }]
    let list = (large ? m.large : m.entries).filter {
      query.isEmpty || $0.path.localizedCaseInsensitiveContains(query)
    }
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Button {
          m.scan(m.folder.deletingLastPathComponent())
        } label: {
          Image(systemName: "chevron.up")
        }.help("Parent folder")
        Menu {
          Button("Home") { m.scan(home) }
          Button("Applications") { m.scan(URL(fileURLWithPath: "/Applications")) }
          Button("Whole disk") { m.scan(URL(fileURLWithPath: "/System/Volumes/Data")) }
          Button("Choose folder…") {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            if panel.runModal() == .OK, let u = panel.url { m.scan(u) }
          }
        } label: {
          Text(m.folder.path).lineLimit(1).truncationMode(.middle)
        }.frame(maxWidth: 330)
        Spacer()
        if m.scanning { ProgressView().controlSize(.small) }
        Text((m.scanning || m.incomplete ? "≥ " : "") + fmt(sum)).font(
          .system(size: 21, weight: .semibold, design: .rounded)
        ).monospacedDigit()
      }
      Pixels(parts: parts, total: sum).frame(height: 20)
      HStack {
        ForEach(top.indices, id: \.self) { i in
          HStack(spacing: 4) {
            Circle().fill(palette[i]).frame(width: 7, height: 7)
            Text(top[i].url.lastPathComponent).lineLimit(1).truncationMode(.middle)
          }
        }.font(.caption).foregroundStyle(.secondary)
      }
      HStack {
        Picker("", selection: $large) {
          Text("Contents").tag(false)
          Text("Large files").tag(true)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 190)
        Spacer()
        Text(large ? "Top 100 · 10 MB and up" : "\(m.entries.count) items").font(.caption)
          .foregroundStyle(.secondary)
      }
      Text(m.capacity).font(.caption).foregroundStyle(.secondary)
      if m.incomplete {
        Text("Some items couldn’t be read. Totals are partial.").foregroundStyle(.orange)
      }
    }.padding(20)
    Divider()
    ScrollView {
      LazyVStack(spacing: 0) {
        if list.isEmpty {
          Text(
            m.scanning
              ? "Measuring folders…" : large ? "No matching large files" : "No matching items"
          ).foregroundStyle(.secondary).padding(32)
        }
        ForEach(list) { e in
          HStack(spacing: 10) {
            Button {
              if e.dir { m.scan(e.url) } else { reveal(e) }
            } label: {
              HStack {
                Image(systemName: e.dir ? "folder.fill" : "doc").foregroundColor(
                  e.dir ? palette[0] : .secondary)
                VStack(alignment: .leading) {
                  Text(e.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                  if large {
                    Text(e.url.deletingLastPathComponent().path).font(.caption).foregroundStyle(
                      .secondary
                    ).lineLimit(1).truncationMode(.middle)
                  }
                }
                Spacer()
              }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            Text((e.partial ? "≥ " : "") + fmt(e.bytes)).monospacedDigit()
            Pixels(
              parts: [e.bytes], total: list.first?.bytes ?? 1,
              shades: [palette[top.firstIndex(where: { $0.id == e.id }) ?? 5]]
            ).frame(width: 92, height: 10)
            Button {
              reveal(e)
            } label: {
              Image(systemName: "magnifyingglass")
            }.buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder")
          }.padding(.horizontal, 20).frame(height: large ? 50 : 38).overlay(alignment: .bottom) {
            Divider().opacity(0.45).padding(.horizontal, 20)
          }
        }
      }
    }
  }
  func reveal(_ e: Entry) { NSWorkspace.shared.activateFileViewerSelecting([e.url]) }
}
struct ProcessIcon: View {
  let proc: Proc
  var body: some View {
    let name = proc.name.lowercased()
    let symbol =
      name.contains("screen")
      ? "display"
      : name.contains("audio")
        ? "waveform"
        : name.contains("python") || name.contains("node")
          ? "chevron.left.forwardslash.chevron.right"
          : proc.estimated ? "gearshape.fill" : "terminal.fill"
    Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
      .frame(width: 21, height: 21).background(
        Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 5)
      ).frame(width: 24)
  }
}
struct AppIcon: View {
  let path: String
  let pid: Int32
  @State private var icon: NSImage?
  var body: some View {
    Image(nsImage: icon ?? NSImage(size: NSSize(width: 24, height: 24))).resizable().frame(
      width: 24, height: 24
    ).onAppear {
      if icon == nil {
        let running = NSRunningApplication(processIdentifier: pid)
        if running?.bundleURL?.path == path, let image = running?.icon {
          icon = image
        } else {
          icon = NSWorkspace.shared.icon(forFile: path)
        }
      }
    }
  }
}
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
  var window: NSWindow!
  var host: NSHostingController<Dashboard>!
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
        if !menuBarMode && !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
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
    buildMenu()
    host = NSHostingController(rootView: Dashboard(m: model))
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 780, height: 630),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.title = "Memwatch"
    window.delegate = self
    window.minSize = NSSize(width: 560, height: 400)
    window.center()
    popover.behavior = .transient
    popover.delegate = self
    applyMode()
  }
  func popoverDidShow(_ notification: Notification) { refresh() }
  func windowDidDeminiaturize(_ notification: Notification) { refresh() }
  @objc func reload() { if model.disk { model.scan(model.folder, force: true) } else { refresh() } }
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
  func quit(_ g: GroupRow, _ force: Bool) {
    let targets = g.procs.filter { $0.safe && mw_valid($0.pid, $0.start) }
    let apps = targets.compactMap { NSRunningApplication(processIdentifier: $0.pid) }.filter {
      $0.activationPolicy != .prohibited
    }
    var ok = !targets.isEmpty
    if !force && !apps.isEmpty {
      for app in apps where !app.terminate() { ok = false }
    } else {
      for p in targets {
        guard mw_valid(p.pid, p.start) else { continue }
        if Darwin.kill(p.pid, force ? SIGKILL : SIGTERM) != 0 { ok = false }
      }
    }
    if !ok { alert("Some processes exited or could not be stopped.") }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.refresh() }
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
      window.contentViewController = nil
      popover.contentViewController = host
      popover.contentSize = NSSize(width: 565, height: 550)
      NSApp.setActivationPolicy(.accessory)
    } else {
      popover.performClose(nil)
      if let s = statusItem { NSStatusBar.system.removeStatusItem(s) }
      statusItem = nil
      popover.contentViewController = nil
      window.contentViewController = host
      window.setContentSize(NSSize(width: 780, height: 630))
      NSApp.setActivationPolicy(.regular)
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    updateStatusTitle()
    startUsageTimer()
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
  }
  func updateStatusTitle() {
    guard let button = statusItem?.button else { return }
    if defaults.bool(forKey: Key.showUsage), let u = lastUsed {
      button.title =
        (model.warning == nil ? "" : " !") + String(format: " %.1f GB", u / 1_073_741_824)
    } else {
      button.title = model.warning == nil ? "" : " !"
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
        checkboxWithTitle: "Run in the menu bar instead of the Dock", target: self,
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
  }
  func alert(_ msg: String) {
    let a = NSAlert()
    a.messageText = "Memwatch"
    a.informativeText = msg
    a.runModal()
  }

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
    sub("View", [item("Reload", #selector(reload), "r", target: self)])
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
  app.setActivationPolicy(.regular)
  app.run()
}
