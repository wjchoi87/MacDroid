import Foundation
import CryptoKit
import os

/// MacDroid 입력기(기기 쪽 Helper/IME) 연결 — 맥에서 확정·조합한 글자를 기기 입력칸에 commitText로 넣는다.
/* 정책: 세션(데스크톱·미러)이 열리면 번들 APK를 필요할 때만 adb로 설치하고(해시가 바뀌었거나 미설치),
     지금 기본 키보드를 기억한 뒤 MacDroid 입력기로 바꾼다. 세션이 닫히면 기억한 키보드로 되돌린다.
     기억한 키보드는 UserDefaults에도 적어 둔다 — 맥이 비정상 종료돼 복구를 못 했어도 다음 세션에서 원래 값을 안다.
     기기 쪽 입력기도 연결이 끊기면 스스로 이전 키보드로 돌아간다(이중 안전장치).
   전송: adb forward → localabstract:macdroid_ime. forward 포트는 기기 쪽 리스너가 없어도 연결이 성공하므로
     입력기가 보내는 hello('M')를 받아야 준비된 것으로 본다. 준비 중에는 입력을 버퍼에 쌓았다가 연결 시 보내고,
     실패 시에는 acceptsInput=false → 호출부가 기존 클립보드 붙여넣기 경로로 폴백한다.
   영향 범위: 데스크톱/미러 창의 텍스트 입력(DesktopVideoView)과 ⌘V 텍스트 붙여넣기(DesktopSession). 같은 기기에서
     데스크톱과 미러를 함께 열면 하나의 연결을 참조 카운트로 공유한다. */
final class ImeBridge: @unchecked Sendable {

    static let log = Logger(subsystem: "kr.macdroid.MacDroid", category: "ime")
    static let packageName = "kr.macdroid.ime"
    static let component = "kr.macdroid.ime/.MacDroidIme"
    private static let socketName = "macdroid_ime"

    private enum Frame: UInt8 {
        case commit = 1, composing = 2, finishComposing = 3, key = 4, mode = 5
    }

    // MARK: 참조 카운트(기기별 공유)

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: (bridge: ImeBridge, count: Int)] = [:]
    }
    private static let registry = Registry()
    /// 진행 중인 키보드 복구 작업 추적 — 앱 종료 시 완료 대기용.
    private static let restoreGroup = DispatchGroup()

    /// 세션 시작 시 — 이 기기의 연결을 받는다(없으면 만들고 시작). mirror면 본체 화면 세션(전환 패널 끔).
    static func acquire(serial: String, mirror: Bool = false) -> ImeBridge {
        registry.lock.withLock {
            if var entry = registry.entries[serial] {
                entry.count += 1
                entry.bridge.setMirror(mirror)
                registry.entries[serial] = entry
                return entry.bridge
            }
            let bridge = ImeBridge(serial: serial)
            bridge.setMirror(mirror)
            registry.entries[serial] = (bridge, 1)
            bridge.start()
            return bridge
        }
    }

    /// 세션 종료 시 — 마지막 사용자가 놓으면 연결을 닫고 원래 키보드로 되돌린다.
    static func release(_ bridge: ImeBridge) {
        let last: Bool = registry.lock.withLock {
            guard var entry = registry.entries[bridge.serial], entry.bridge === bridge else { return false }
            entry.count -= 1
            if entry.count > 0 {
                registry.entries[bridge.serial] = entry
                return false
            }
            registry.entries[bridge.serial] = nil
            return true
        }
        if last { bridge.stop() }
    }

    // MARK: 상태

    /* 변경 전 정책: isReady(소켓 연결됨)일 때만 입력기가 글자를 받았고, 준비 중에는 호출부가 클립보드+Ctrl+V로
         폴백했다. 결함(대장님 신고): 세션 시작 직후 2~6초(설치·선택·hello 대기) 동안 친 한글이 클립보드 경로로
         새서 터미널에 '클립보드에 이미지 없음'이 떴다.
       변경 후 정책: preparing(준비 중)에는 프레임을 버퍼에 쌓고 연결 완료 시 순서대로 flush한다.
         failed(준비 실패·사용자가 다른 키보드 선택)에만 호출부가 클립보드로 폴백한다.
         상태는 onPhaseChange로 알리고(상태바 표시용), failed에서 retry()로 다시 준비할 수 있다.
       영향 범위: 세션 시작 직후·재연결 중의 글자/붙여넣기 입력. 버퍼는 512프레임 상한(초과 시 오래된 것부터 버림).
       알려진 한계: preparing 중 ABC 물리 키(uhid)는 즉시 가므로, 그 몇 초 안에 입력소스를 한글→ABC로 바꾸면
         순서가 뒤바뀔 수 있다(드문 경계 — 주석으로만 명시). */
    enum State { case preparing, ready, standby, failed, stopped }

    let serial: String
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "macdroid.ime")
    private var socketFD: Int32 = -1
    private var forwardPort: Int?
    private var previousIME: String?
    private var state: State = .preparing
    private var pendingFrames: [[UInt8]] = []
    /// 미러 세션 여부(연결 시 기기에 모드로 알림 — 미러는 본체 화면 전환 패널을 띄우지 않는다).
    private var mirror = false

    private func setMirror(_ value: Bool) { lock.withLock { mirror = value } }
    /// 상태 전이 알림(큐 스레드에서 호출 — 받는 쪽에서 메인 스레드로 옮긴다). 상태바 표시용.
    var onPhaseChange: (@Sendable (State) -> Void)?

    /// 지금 상태(상태바 표시용).
    var phase: State { lock.withLock { state } }

    /// 상태를 바꾸고 전이를 알린다(락 밖에서 콜백 호출). stopped는 종단 상태 — 되돌리지 않는다
    /// (연결 승인 직후 stop이 끼어드는 경합에서 ready가 stopped를 덮어쓰는 것을 막는다).
    private func transition(_ new: State) {
        let changed = lock.withLock { () -> Bool in
            guard state != new, state != .stopped else { return false }
            state = new
            return true
        }
        if changed { onPhaseChange?(new) }
    }

    private var previousKey: String { "ime.previous.\(serial)" }
    private var apkHashKey: String { "ime.apkHash.\(serial)" }

    private init(serial: String) {
        self.serial = serial
    }

    /// 글자를 받아도 되는지 — 준비 중·대기(폰 키보드 사용 중)면 버퍼에 쌓였다가 (재)연결 시 순서대로 전송된다.
    /// 실패(failed)·종료(stopped)면 false → 호출부가 클립보드 붙여넣기로 폴백한다.
    var acceptsInput: Bool {
        lock.withLock { state == .preparing || state == .ready || state == .standby }
    }

    // MARK: 보내기

    func commit(_ text: String) {
        guard !text.isEmpty else { return }
        send(.commit, Array(text.utf8))
    }

    /// 조합 중 글자 — 빈 문자열이면 기기 쪽 조합을 지운다.
    func setComposing(_ text: String) { send(.composing, Array(text.utf8)) }

    func finishComposing() { send(.finishComposing, []) }

    /// Android keycode 하나를 down+up으로 보낸다(편집·이동 키 — 글자와 같은 연결이라 순서가 섞이지 않는다).
    func key(_ androidKeycode: Int32) {
        send(.key, Self.bigEndianBytes(UInt32(bitPattern: androidKeycode)))
    }

    private func send(_ type: Frame, _ payload: [UInt8]) {
        let msg: [UInt8] = [type.rawValue] + Self.bigEndianBytes(UInt32(payload.count)) + payload
        queue.async { [weak self] in
            guard let self else { return }
            let target: (fd: Int32, buffered: Bool, reselect: Bool) = lock.withLock {
                if state == .ready && socketFD >= 0 { return (socketFD, false, false) }
                if state == .preparing || state == .standby {
                    pendingFrames.append(msg)
                    if pendingFrames.count > 512 { pendingFrames.removeFirst() }
                    return (-1, true, state == .standby)
                }
                return (-1, false, false)
            }
            // 대기(폰이 키보드를 가져감) 중 맥 입력이 오면 입력기를 다시 선택해 연결한다
            if target.reselect { self.reselectAndConnect() }
            if target.buffered || target.fd < 0 { return }
            if !Self.write(target.fd, msg) { self.dropConnection(target.fd) }
        }
    }

    /// 소켓에 전부 쓸 때까지 전송 — 실패 false.
    private static func write(_ fd: Int32, _ msg: [UInt8]) -> Bool {
        msg.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// 준비 중 쌓인 프레임을 순서대로 보낸다(연결 완료 직후, queue 위에서 호출).
    private func flushPending() {
        let frames = lock.withLock { () -> [[UInt8]] in
            defer { pendingFrames.removeAll() }
            return pendingFrames
        }
        let fd = lock.withLock { socketFD }
        guard fd >= 0 else { return }
        for msg in frames {
            if !Self.write(fd, msg) {
                dropConnection(fd)
                return
            }
        }
    }

    private static func bigEndianBytes(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    // MARK: 시작·종료

    private func start() {
        queue.async { [self] in prepareAndConnect() }
    }

    /// 실패·대기 후 재시도(상태바 버튼) — 다시 준비한다. 준비 중·연결됨·종료면 무시.
    func retry() {
        queue.async { [self] in
            let retryable = lock.withLock { state == .failed || state == .standby }
            guard retryable else { return }
            transition(.preparing)
            prepareAndConnect()
        }
    }

    /// 대기(폰 키보드 사용 중)에서 맥 입력이 왔을 때 — 입력기를 다시 선택하고 연결한다(queue 위).
    /* 변경 전 정책: 끊김 시 현재 키보드가 기억한 이전 키보드면 즉시 다시 선택했다.
       결함: 폰에서 '폰 키보드 열기'로 전환한 경우에도 바로 되돌려 폰 키보드를 뺏는다(전환이 무의미).
       변경 후 정책: 이전 키보드로 전환돼 있으면 standby로 두고, 맥에서 실제 입력이 올 때만 다시 선택한다.
       영향 범위: 끊김 복구 중 폰↔맥 키보드 주도권. 맥이 죽은 경우(입력 없음)는 기기 안전장치가 유지된다. */
    private func reselectAndConnect() {
        guard lock.withLock({ state == .standby }) else { return }
        transition(.preparing)
        do {
            try runADB(["-s", serial, "shell", "ime set \(Self.component)"])
            if isStopped { return }
            resetForward()
            try connect()
        } catch {
            transition(.failed)
            Self.log.error("ime reselect failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 설치·선택·연결 공통 경로(queue 위에서 실행). 실패 시 failed로 알린다.
    private func prepareAndConnect() {
        do {
            try prepareDevice()
            try connect()
        } catch {
            let dropped = lock.withLock { () -> Int in
                defer { pendingFrames.removeAll() }
                return pendingFrames.count
            }
            transition(.failed)
            Self.log.error("ime setup failed: \(error.localizedDescription, privacy: .public) (buffered frames dropped: \(dropped, privacy: .public))")
        }
    }

    private func stop() {
        let (fd, port) = lock.withLock { () -> (Int32, Int?) in
            pendingFrames.removeAll()
            defer { socketFD = -1; forwardPort = nil }
            return (socketFD, forwardPort)
        }
        transition(.stopped)
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        // 준비 중(설치 등)인 작업 뒤에 줄 세워 원래 키보드로 되돌린다.
        // 앱 종료 시 이 복구가 끝나기 전에 프로세스가 죽지 않도록 그룹으로 추적한다(waitForRestores).
        Self.restoreGroup.enter()
        queue.async { [self] in
            defer { Self.restoreGroup.leave() }
            if let port { try? runADB(["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
            restoreKeyboard()
        }
    }

    /// 진행 중인 키보드 복구가 모두 끝날 때까지 기다린다(앱 종료 시 호출 — 최대 timeout).
    static func waitForRestores(timeout: TimeInterval) {
        _ = restoreGroup.wait(timeout: .now() + timeout)
    }

    private var isStopped: Bool { lock.withLock { state == .stopped } }

    /// 설치(필요할 때만) → 원래 키보드 기억 → MacDroid 입력기 선택.
    private func prepareDevice() throws {
        let apk = Binaries.imeApk
        guard let data = try? Data(contentsOf: apk) else {
            throw BridgeError("입력기 APK가 앱에 없습니다")
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let defaults = UserDefaults.standard
        let installed = (try? runADB(["-s", serial, "shell", "pm path \(Self.packageName)"]))?
            .contains("package:") ?? false
        if !installed || defaults.string(forKey: apkHashKey) != hash {
            try install(apk)
            defaults.set(hash, forKey: apkHashKey)
        }
        if isStopped { return }

        let current = (try? runADB(["-s", serial, "shell", "settings get secure default_input_method"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let previous: String?
        if !current.isEmpty, current != "null", current != Self.component {
            previous = current
            defaults.set(current, forKey: previousKey)
        } else {
            // 이미 MacDroid 입력기(지난번에 복구 못 함) — 그때 기억해 둔 값을 쓴다
            previous = defaults.string(forKey: previousKey)
        }
        lock.withLock { previousIME = previous }
        try runADB(["-s", serial, "shell", "ime enable \(Self.component)"])
        try runADB(["-s", serial, "shell", "ime set \(Self.component)"])
        Self.log.info("ime selected (previous saved: \(previous != nil, privacy: .public))")
    }

    private func install(_ apk: URL) throws {
        Self.log.info("installing ime apk")
        do {
            try runADB(["-s", serial, "install", "-r", apk.path])
        } catch let error as BridgeError where error.message.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
            // 다른 서명(다른 맥에서 빌드한 버전 등)으로 이미 깔려 있다 — 지우고 다시 설치
            try runADB(["-s", serial, "uninstall", Self.packageName])
            try runADB(["-s", serial, "install", apk.path])
        }
    }

    /// forward를 열고 입력기 hello를 받을 때까지 재시도한다(입력기 서비스가 뜨는 데 시간이 걸린다).
    private func connect() throws {
        let port: Int
        if let existing = lock.withLock({ forwardPort }) {
            port = existing
        } else {
            let text = try runADB(["-s", serial, "forward", "tcp:0", "localabstract:\(Self.socketName)"])
            guard let opened = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw BridgeError("adb forward 실패: \(text)")
            }
            port = opened
            let stoppedMeanwhile = lock.withLock { () -> Bool in
                if state != .stopped { forwardPort = opened }
                return state == .stopped
            }
            if stoppedMeanwhile {
                try? runADB(["-s", serial, "forward", "--remove", "tcp:\(opened)"])
                return
            }
        }
        for _ in 0..<40 {
            if isStopped { return }
            if let fd = handshake(port: port) {
                let accepted = lock.withLock { () -> Bool in
                    guard state != .stopped else { return false }
                    socketFD = fd
                    return true
                }
                guard accepted else { close(fd); return }
                transition(.ready)
                // 모드 알림(데스크톱/미러) — 버퍼 flush보다 먼저 보내야 패널 판별이 정확하다
                let mirrorNow = lock.withLock { mirror }
                let modeMsg: [UInt8] = [Frame.mode.rawValue] + Self.bigEndianBytes(1) + [mirrorNow ? 1 : 0]
                if !Self.write(fd, modeMsg) {
                    dropConnection(fd)
                    return
                }
                Self.log.info("ime connected")
                flushPending()   // 준비 중 쌓인 입력을 순서대로 전송
                watch(fd)
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw BridgeError("입력기 연결 시간 초과")
    }

    /// 연결 후 hello 1바이트를 1초 안에 받아야 성공.
    private func handshake(port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var hello: UInt8 = 0
        guard connected == 0, recv(fd, &hello, 1, 0) == 1, hello == UInt8(ascii: "M") else {
            close(fd)
            return nil
        }
        // 이후 읽기는 연결 감시용 — 제한 없이 기다린다
        var forever = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &forever, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// 기기 쪽이 연결을 닫으면(입력기 재시작·키보드 변경) 끊김 처리 후 다시 연결을 시도한다.
    private func watch(_ fd: Int32) {
        Thread.detachNewThread { [weak self] in
            var byte: UInt8 = 0
            while recv(fd, &byte, 1, 0) > 0 {}
            self?.dropConnection(fd)
        }
    }

    /* 변경 전 정책: 끊기면 현재 키보드가 MacDroid 입력기일 때만 재연결했다가, 이후 기억한 이전 키보드면
         즉시 재선택했다. 결함: 폰에서 의도적으로 삼성 키보드로 전환한 경우에도 바로 되돌려 뺏는다.
       변경 후 정책: 현재 키보드가 (a) MacDroid 입력기면 그대로 재연결, (b) 우리가 기억한 이전 키보드면
         standby(폰 키보드 사용 중)로 두고 맥 입력이 올 때만 재선택(reselectAndConnect), (c) 그 밖의
         제3 키보드면 사용자가 직접 고른 것으로 보고 클립보드 폴백. 재연결 전 forward는 항상 새로 만든다.
       영향 범위: 세션 중 연결 끊김 복구 전체. */
    private func dropConnection(_ fd: Int32) {
        let wasCurrent = lock.withLock { () -> Bool in
            guard socketFD == fd else { return false }
            socketFD = -1
            return true
        }
        guard wasCurrent else { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
        guard !isStopped else { return }
        transition(.preparing)   // 재연결 동안 입력은 다시 버퍼링
        Self.log.info("ime disconnected — reconnecting")
        queue.async { [self] in
            // 일시 오프라인(10초 초과)에도 세션이 클립보드로 강등되지 않게 제한 재시도한다.
            // 세션이 끝나면(isStopped) 즉시 그만둔다 — 기기를 완전히 뺀 경우 무한 재시도 방지.
            for attempt in 1...3 {
                if isStopped { return }
                do {
                    let current = (try? runADB(["-s", serial, "shell", "settings get secure default_input_method"]))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if current != Self.component {
                        let previous = lock.withLock { previousIME }
                        guard let previous, current == previous else {
                            lock.withLock { pendingFrames.removeAll() }
                            transition(.failed)
                            Self.log.info("ime changed by user — falling back to clipboard input")
                            return
                        }
                        // 폰이 키보드를 가져감(전환 패널 또는 안전장치) — 맥 입력이 오면 다시 선택한다
                        transition(.standby)
                        Self.log.info("ime handed off to phone keyboard — standby")
                        return
                    }
                    if isStopped { return }
                    resetForward()
                    try connect()
                    return
                } catch {
                    Self.log.error("ime reconnect failed (attempt \(attempt, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                    Thread.sleep(forTimeInterval: 3)
                }
            }
            lock.withLock { pendingFrames.removeAll() }
            transition(.failed)   // 재시도 소진 — 클립보드 폴백
        }
    }

    /// 기존 forward를 정리한다(adb 서버 재시작 등으로 무효가 됐을 수 있어 재연결 때는 새로 만든다).
    private func resetForward() {
        let port = lock.withLock { () -> Int? in
            defer { forwardPort = nil }
            return forwardPort
        }
        if let port { try? runADB(["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
    }

    /// 기억해 둔 키보드로 되돌린다(지금도 MacDroid 입력기일 때만 — 그사이 사용자가 바꿨으면 건드리지 않는다).
    private func restoreKeyboard() {
        let previous = lock.withLock { previousIME }
        guard let previous else { return }
        let current = (try? runADB(["-s", serial, "shell", "settings get secure default_input_method"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if current == Self.component {
            try? runADB(["-s", serial, "shell", "ime set \(previous)"])
        }
        UserDefaults.standard.removeObject(forKey: previousKey)
        Self.log.info("ime restored previous keyboard")
    }

    // MARK: adb

    @discardableResult
    private func runADB(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = Binaries.adb
        process.arguments = arguments
        process.environment = Binaries.processEnvironment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        // adb install은 실패해도 exit 0인 버전이 있어 출력의 Failure도 실패로 본다
        guard process.terminationStatus == 0, !text.contains("Failure [") else {
            throw BridgeError(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return text
    }

    struct BridgeError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
