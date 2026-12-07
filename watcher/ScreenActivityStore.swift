// SPDX-License-Identifier: MPL-2.0
import Darwin
import Foundation
import Network

struct ClassifiedWindow: Codable, Equatable {
  enum Disposition: String, Codable {
    case include, exclude, unknown
    case includeAnonymous = "include-anonymous"
  }
  let disposition: Disposition
  let app: String?

  init(_ disposition: Disposition, app: String? = nil) {
    self.disposition = disposition
    self.app = app
  }

  var valid: Bool {
    if disposition == .include {
      guard let name = normalizedWindowIdentity(app) else { return false }
      return !loginwindowIdentifiers.contains(name)
    }
    return app == nil
  }
}

struct ClassifiedInterval: Codable {
  var startMs: Int64
  var endMs: Int64
  let window: ClassifiedWindow
}

private struct ScreenActivitySnapshot: Codable {
  let format: String
  let host: String
  var fromMs: Int64
  var throughMs: Int64
  var intervals: [ClassifiedInterval]

  var valid: Bool {
    guard format == "activitywatch-axi.screen-activity-store.v1", fromMs <= throughMs else { return false }
    var previous = fromMs
    for span in intervals {
      guard span.startMs == previous, span.endMs > span.startMs, span.endMs <= throughMs, span.window.valid else { return false }
      previous = span.endMs
    }
    return previous == throughMs
  }
}

private enum StoreError: Error {
  case unsafePath, unavailable, invalidState, capacity
}

final class ScreenActivityStore {
  // One private snapshot and one same-directory staging file share the storage budget.
  private static let fileLimit = 8 * 1024 * 1024
  private let gapMs: Int64
  private let host: String
  private let directory: String
  private var lockFD: Int32 = -1
  private var listener: NWListener?
  private var connections = 0
  private var failed = false
  private var snapshot: ScreenActivitySnapshot?
  private var cursor: (at: Int64, window: ClassifiedWindow)?

  init(directory: String, host: String, maxObservationGap: TimeInterval = 20) throws {
    guard directory.hasPrefix("/"), (directory + "/s").utf8.count < 104 else { throw StoreError.unsafePath }
    self.directory = directory
    self.host = host
    self.gapMs = Int64(maxObservationGap * 1000)
    if mkdir(directory, 0o700) == -1 && errno != EEXIST { throw StoreError.unsafePath }
    try Self.requireOwned(directory, type: S_IFDIR, mode: 0o700)
    let fd = open(directory + "/lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw StoreError.unsafePath }
    do {
      var info = stat()
      guard fstat(fd, &info) == 0, Self.owned(info, type: S_IFREG, mode: 0o600), info.st_size == 0,
            flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw StoreError.unavailable }
      try removeOwned("next", type: S_IFREG)
      if let old = try Self.info(directory + "/state.json") {
        guard Self.owned(old, type: S_IFREG, mode: 0o600), old.st_size <= Self.fileLimit else { throw StoreError.unsafePath }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: directory + "/state.json"))
        let disk = try JSONDecoder().decode(ScreenActivitySnapshot.self, from: bytes)
        guard disk.host == host, disk.valid else { throw StoreError.invalidState }
        snapshot = disk
        cursor = (disk.throughMs, ClassifiedWindow(.unknown))
      }
      lockFD = fd
    } catch {
      close(fd)
      throw error
    }
  }

  private static func info(_ path: String) throws -> stat? {
    var info = stat()
    if lstat(path, &info) == 0 { return info }
    if errno == ENOENT { return nil }
    throw StoreError.unsafePath
  }

  private static func owned(_ info: stat, type: mode_t, mode: mode_t) -> Bool {
    info.st_uid == geteuid() && info.st_mode & mode_t(S_IFMT) == type && info.st_mode & 0o7777 == mode
  }

  private static func requireOwned(_ path: String, type: mode_t, mode: mode_t) throws {
    guard let entry = try info(path), owned(entry, type: type, mode: mode) else { throw StoreError.unsafePath }
  }

  private func removeOwned(_ name: String, type: mode_t) throws {
    let path = directory + "/" + name
    guard let entry = try Self.info(path) else { return }
    guard entry.st_uid == geteuid(), entry.st_mode & mode_t(S_IFMT) == type, unlink(path) == 0 else {
      throw StoreError.unsafePath
    }
  }

  private func persist(_ bytes: Data) throws {
    guard bytes.count <= Self.fileLimit else { throw StoreError.capacity }
    try Self.requireOwned(directory, type: S_IFDIR, mode: 0o700)
    let target = directory + "/state.json"
    if let info = try Self.info(target), !Self.owned(info, type: S_IFREG, mode: 0o600) { throw StoreError.unsafePath }
    let staging = directory + "/next"
    let fd = open(staging, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw StoreError.unavailable }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close(); _ = unlink(staging) }
    try file.write(contentsOf: bytes)
    try file.synchronize()
    guard rename(staging, target) == 0 else { throw StoreError.unavailable }
  }

  func observe(_ window: ClassifiedWindow, at date: Date) {
    guard !failed else { return }
    do {
      try append(window, at: date)
    } catch {
      failed = true
      snapshot = nil
      log("The private screen activity store stopped accepting observations")
    }
  }

  private func append(_ window: ClassifiedWindow, at date: Date) throws {
    let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
    guard window.valid else { throw StoreError.invalidState }
    var view = snapshot ?? ScreenActivitySnapshot(format: "activitywatch-axi.screen-activity-store.v1", host: host,
      fromMs: ms, throughMs: ms, intervals: [])
    if let previous = cursor {
      guard previous.at <= ms else { throw StoreError.invalidState }
      if previous.at < ms {
        let classified = ms - previous.at > gapMs ? ClassifiedWindow(.unknown) : previous.window
        if let last = view.intervals.last, last.endMs == previous.at, classified == last.window {
          view.intervals[view.intervals.count - 1].endMs = ms
        } else {
          view.intervals.append(ClassifiedInterval(startMs: previous.at, endMs: ms, window: classified))
        }
      }
    }
    view.throughMs = ms
    var taipei = Calendar(identifier: .gregorian)
    taipei.timeZone = TimeZone(identifier: "Asia/Taipei")!
    let yesterday = taipei.date(byAdding: .day, value: -1, to: taipei.startOfDay(for: date))!
    let retainFrom = Int64((yesterday.timeIntervalSince1970 * 1000).rounded())
    if view.fromMs < retainFrom {
      view.fromMs = retainFrom
      view.intervals.removeAll { $0.endMs <= retainFrom }
      if !view.intervals.isEmpty { view.intervals[0].startMs = retainFrom }
    }
    try persist(JSONEncoder().encode(view))
    snapshot = view
    cursor = (ms, window)
  }

  func serve(refresh: @escaping () -> Void, ready: (() -> Void)? = nil) throws {
    try removeOwned("s", type: S_IFSOCK)
    let config = NWParameters.tcp
    config.requiredLocalEndpoint = .unix(path: directory + "/s")
    let server = try NWListener(using: config)
    listener = server
    server.stateUpdateHandler = { state in
      if case .ready = state { ready?() }
    }
    server.newConnectionHandler = { [weak self] connection in
      guard let self = self, self.connections < 4 else { connection.cancel(); return }
      self.connections += 1
      refresh()
      // The live producer is the only read path: a failed write cannot expose an older snapshot.
      let bytes = self.snapshot.flatMap { try? JSONEncoder().encode($0) } ?? Data("{\"status\":\"unavailable\"}".utf8)
      connection.start(queue: .main)
      var finished = false
      let finish = {
        if !finished { finished = true; self.connections -= 1; connection.cancel() }
      }
      connection.send(content: bytes, isComplete: true, completion: .contentProcessed { _ in finish() })
      DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: finish)
    }
    server.start(queue: .main)
  }

  deinit {
    listener?.cancel()
    if lockFD >= 0 { close(lockFD) }
  }
}
