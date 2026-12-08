// SPDX-License-Identifier: MPL-2.0
import Darwin
import Foundation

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
    // Recovered endpoints must round-trip through the JavaScript reader as exact integers.
    let safeMilliseconds: Int64 = 9_007_199_254_740_991
    guard format == "activitywatch-axi.screen-activity-store.v1", -safeMilliseconds <= fromMs,
          fromMs <= throughMs, throughMs <= safeMilliseconds else { return false }
    var previous = fromMs
    for span in intervals {
      guard span.startMs == previous, span.endMs > span.startMs, span.endMs <= throughMs, span.window.valid else { return false }
      previous = span.endMs
    }
    return previous == throughMs
  }
}

enum ScreenActivityStoreError: Error {
  case unsafePath, alreadyRunning, unavailable, invalidState, capacity
}

final class ScreenActivityStore {
  // The snapshot and same-directory staging file share the 16 MiB budget.
  private static let fileLimit = 8 * 1024 * 1024
  private static let format = "activitywatch-axi.screen-activity-store.v1"
  private static let unavailable = Data("{\"status\":\"unavailable\"}".utf8)
  private let work = DispatchQueue(label: "aw-axi.screen-activity.store")
  private let socketQueue = DispatchQueue(label: "aw-axi.screen-activity.socket")
  private let replyQueue = DispatchQueue(label: "aw-axi.screen-activity.replies", attributes: .concurrent)
  private let slots = DispatchSemaphore(value: 4)
  private let queued = DispatchSemaphore(value: 256)
  private let overflowNotice = DispatchSemaphore(value: 1)
  private let gapMs: Int64
  private let host: String
  private let directory: String
  private let beforePersist: ((Int) -> Void)?
  private var directoryFD: Int32 = -1
  private var lockFD: Int32 = -1
  private var listener: DispatchSourceRead?
  private var failed = false
  private var snapshot: ScreenActivitySnapshot?
  private var encoded: Data?
  private var persistedFrom: Int64?
  private var cursor: (at: Int64, window: ClassifiedWindow)?

  init(directory: String, host: String, maxObservationGap: TimeInterval = 20,
       beforePersist: ((Int) -> Void)? = nil) throws {
    guard directory.hasPrefix("/"), (directory + "/s").utf8.count < 104,
          !directory.contains("\0") else { throw ScreenActivityStoreError.unsafePath }
    self.directory = directory
    self.host = host
    self.gapMs = Int64(maxObservationGap * 1000)
    self.beforePersist = beforePersist
    if mkdir(directory, 0o700) == -1 && errno != EEXIST { throw ScreenActivityStoreError.unsafePath }
    directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    try verifyDirectory()
    lockFD = openat(directoryFD, "lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    guard lockFD >= 0, try Self.verifyFile(lockFD).st_size == 0 else { throw ScreenActivityStoreError.unsafePath }
    if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
      throw errno == EWOULDBLOCK ? ScreenActivityStoreError.alreadyRunning : ScreenActivityStoreError.unavailable
    }
    try removeFile("next")
    if let fd = try privateFile("state.json") {
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? file.close() }
      do {
        guard let bytes = try file.read(upToCount: Self.fileLimit + 1), bytes.count <= Self.fileLimit else {
          throw ScreenActivityStoreError.capacity
        }
        let disk = try JSONDecoder().decode(ScreenActivitySnapshot.self, from: bytes)
        guard disk.host == host, disk.valid else { throw ScreenActivityStoreError.invalidState }
        snapshot = disk
        persistedFrom = disk.fromMs
        cursor = (disk.throughMs, ClassifiedWindow(.unknown))
      } catch {
        // The file is private and the lock is held. Withhold v2 without rewriting unverifiable bytes or stopping legacy writes.
        withhold()
      }
    }
  }

  private static func noACL(_ acl: acl_t?) -> Bool {
    guard let acl = acl else { return errno == ENOENT }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    var entry: acl_entry_t?
    return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1 && errno == EINVAL
  }

  private static func mode(_ info: stat, _ type: mode_t, _ permissions: mode_t) -> Bool {
    info.st_uid == geteuid() && info.st_mode & mode_t(S_IFMT) == type && info.st_mode & 0o7777 == permissions
  }

  private func verifyDirectory() throws {
    var fd = stat(), path = stat()
    guard fstat(directoryFD, &fd) == 0, Self.mode(fd, S_IFDIR, 0o700),
          lstat(directory, &path) == 0, path.st_dev == fd.st_dev, path.st_ino == fd.st_ino,
          Self.noACL(acl_get_fd_np(directoryFD, ACL_TYPE_EXTENDED)) else { throw ScreenActivityStoreError.unsafePath }
  }

  private static func verifyFile(_ fd: Int32) throws -> stat {
    var info = stat()
    guard fstat(fd, &info) == 0, mode(info, S_IFREG, 0o600), info.st_nlink == 1,
          noACL(acl_get_fd_np(fd, ACL_TYPE_EXTENDED)) else { throw ScreenActivityStoreError.unsafePath }
    return info
  }

  private func privateFile(_ name: String) throws -> Int32? {
    let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd == -1 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw ScreenActivityStoreError.unsafePath }
    do { _ = try Self.verifyFile(fd); return fd }
    catch { close(fd); throw error }
  }

  private func removeFile(_ name: String) throws {
    guard let fd = try privateFile(name) else { return }
    defer { close(fd) }
    guard unlinkat(directoryFD, name, 0) == 0 else { throw ScreenActivityStoreError.unavailable }
  }

  private func verifySocket() throws {
    try verifyDirectory()
    var entry = stat()
    guard fstatat(directoryFD, "s", &entry, AT_SYMLINK_NOFOLLOW) == 0,
          entry.st_uid == geteuid(), entry.st_mode & mode_t(S_IFMT) == S_IFSOCK,
          Self.noACL(acl_get_link_np(directory + "/s", ACL_TYPE_EXTENDED)) else { throw ScreenActivityStoreError.unsafePath }
  }

  private func persist(_ bytes: Data) throws {
    guard bytes.count <= Self.fileLimit else { throw ScreenActivityStoreError.capacity }
    try verifyDirectory()
    if let target = try privateFile("state.json") { close(target) }
    let fd = openat(directoryFD, "next", O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ScreenActivityStoreError.unavailable }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close(); _ = unlinkat(directoryFD, "next", 0) }
    _ = try Self.verifyFile(fd)
    beforePersist?(bytes.count)
    try file.write(contentsOf: bytes)
    try file.synchronize()
    guard renameat(directoryFD, "next", directoryFD, "state.json") == 0 else { throw ScreenActivityStoreError.unavailable }
  }

  private func withhold() {
    if !failed { log("The private screen activity store stopped accepting observations") }
    failed = true
    snapshot = nil
    encoded = nil
  }

  func observe(_ window: ClassifiedWindow, at date: Date) {
    guard queued.wait(timeout: .now()) == .success else {
      if overflowNotice.wait(timeout: .now()) == .success {
        work.async {
          self.withhold()
          self.expireFailedSnapshot(before: Self.retentionStart(date))
          self.overflowNotice.signal()
        }
      }
      return
    }
    work.async {
      defer { self.queued.signal() }
      let retainFrom = Self.retentionStart(date)
      if !self.failed {
        do { try self.append(window, at: date, retainFrom: retainFrom) }
        catch { self.withhold() }
      }
      if self.failed { self.expireFailedSnapshot(before: retainFrom) }
    }
  }

  private func expireFailedSnapshot(before cutoff: Int64) {
    guard let from = persistedFrom, from < cutoff else { return }
    // Do not retain an expired prefix when a failed store cannot safely rewrite it.
    do {
      try verifyDirectory()
      try removeFile("state.json")
      persistedFrom = nil
    } catch { return }
  }

  private static func retentionStart(_ date: Date) -> Int64 {
    var taipei = Calendar(identifier: .gregorian)
    taipei.timeZone = TimeZone(identifier: "Asia/Taipei")!
    let yesterday = taipei.date(byAdding: .day, value: -1, to: taipei.startOfDay(for: date))!
    return Int64((yesterday.timeIntervalSince1970 * 1000).rounded())
  }

  private func append(_ window: ClassifiedWindow, at date: Date, retainFrom: Int64) throws {
    let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
    guard window.valid else { throw ScreenActivityStoreError.invalidState }
    guard let previous = cursor else { cursor = (ms, window); return }
    guard previous.at <= ms else { throw ScreenActivityStoreError.invalidState }
    if previous.at == ms { cursor = (ms, window); return }
    var view = snapshot ?? ScreenActivitySnapshot(format: Self.format, host: host,
      fromMs: previous.at, throughMs: previous.at, intervals: [])
    let classified = ms - previous.at > gapMs ? ClassifiedWindow(.unknown) : previous.window
    if let last = view.intervals.last, last.endMs == previous.at, classified == last.window {
      view.intervals[view.intervals.count - 1].endMs = ms
    } else {
      view.intervals.append(ClassifiedInterval(startMs: previous.at, endMs: ms, window: classified))
    }
    view.throughMs = ms
    if view.fromMs < retainFrom {
      view.fromMs = retainFrom
      view.intervals.removeAll { $0.endMs <= retainFrom }
      if !view.intervals.isEmpty { view.intervals[0].startMs = retainFrom }
    }
    let bytes = try JSONEncoder().encode(view)
    try persist(bytes)
    snapshot = view
    encoded = bytes
    persistedFrom = view.fromMs
    cursor = (ms, window)
  }

  #if SCREEN_ACTIVITY_FIXTURE
  func waitForWrites() async {
    await withCheckedContinuation { done in work.async { done.resume() } }
  }
  #endif

  func serve(refresh: @escaping () -> Void, ready: (() -> Void)? = nil) throws {
    try verifyDirectory()
    var entry = stat()
    if fstatat(directoryFD, "s", &entry, AT_SYMLINK_NOFOLLOW) == 0 {
      try verifySocket()
      guard unlinkat(directoryFD, "s", 0) == 0 else { throw ScreenActivityStoreError.unsafePath }
    } else if errno != ENOENT { throw ScreenActivityStoreError.unsafePath }
    var address = sockaddr_un()
    let addressLength = MemoryLayout<sockaddr_un>.size
    address.sun_len = UInt8(addressLength)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: (directory + "/s").utf8) }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ScreenActivityStoreError.unavailable }
    do {
      let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(addressLength)) }
      }
      guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
            listen(fd, 4) == 0 else { throw ScreenActivityStoreError.unavailable }
      try verifySocket()
    } catch { close(fd); throw error }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: socketQueue)
    listener = source
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in self?.acceptPeer(fd, refresh: refresh) }
    source.resume()
    ready?()
  }

  private func acceptPeer(_ fd: Int32, refresh: @escaping () -> Void) {
    let peer = accept(fd, nil, nil)
    guard peer >= 0 else { return }
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(peer, &uid, &gid) == 0, uid == geteuid(), (try? verifySocket()) != nil,
          fcntl(peer, F_SETFL, 0) == 0, fcntl(peer, F_SETFD, FD_CLOEXEC) == 0,
          slots.wait(timeout: .now()) == .success else { close(peer); return }
    DispatchQueue.main.async {
      refresh()
      self.work.async {
        let bytes = self.answer()
        self.replyQueue.async {
          defer { close(peer); self.slots.signal() }
          var yes: Int32 = 1, timeout = timeval(tv_sec: 2, tv_usec: 0)
          guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
                setsockopt(peer, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { return }
          bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
              let count = Darwin.send(peer, base.advanced(by: offset), buffer.count - offset, 0)
              if count < 0 && errno == EINTR { continue }
              if count <= 0 { break }
              offset += count
            }
          }
        }
      }
    }
  }

  private func answer() -> Data {
    guard !failed else { return Self.unavailable }
    do {
      try verifySocket()
      if let fd = try privateFile("state.json") {
        close(fd)
        return encoded ?? Self.unavailable
      }
      // A known first boundary has no duration. Do not call an unknown observation or lost file empty.
      guard snapshot == nil, cursor?.window.disposition != .unknown else { return Self.unavailable }
      return try JSONSerialization.data(withJSONObject: ["format": Self.format, "host": host, "status": "empty"])
    } catch { return Self.unavailable }
  }

  deinit {
    listener?.cancel()
    if lockFD >= 0 { close(lockFD) }
    if directoryFD >= 0 { close(directoryFD) }
  }
}
