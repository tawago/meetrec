// MeetRec: a menu bar app that records a meeting - system audio (a Core Audio tap) + default
// microphone, mixed into ONE mp3. Start and stop it from the menu bar.
// Output: ~/Desktop/meetrec/meeting-YYYYMMDD-HHMMSS.mp3 (the folder can be changed from the menu).
//
// Build: make   (see Makefile)
//
// Why a recording can no longer be lost:
// - One process. No child processes, no temp files, no per-track files, no "finalize" step.
// - Both inputs are placed on one timeline by their capture timestamps (host clock), mixed, encoded
//   to constant-bitrate MP3 and appended to the file ten times a second. Every MP3 frame stands on
//   its own, so the file is a complete, playable recording at every moment. Quitting, kill -9, a
//   crash or sleep can cost at most the last second.
// - Audio that never arrives (silence, a stalled or restarting device) stays silent on the timeline,
//   so the two inputs cannot shift against each other.
import AppKit
import AVFoundation
import CoreAudio
import ServiceManagement

let rate = 48000          // Hz, for both inputs and the mp3
let lag = rate / 2        // mix this far behind real time, so buffers that arrive late still fit in
let ringSize = 1 << 19    // samples buffered per channel (~11 s), a power of two
let slack = rate / 200    // 5 ms: how far a track's samples may sit from their timestamps
let jump = rate / 20      // 50 ms: further off than this is a gap, not clock drift

struct Fail: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// One input on the shared timeline. A position is a sample count since the recording started.
final class Track {
    let name: String
    let ch: [UnsafeMutablePointer<Float>]   // one ring per channel, indexed by position & (ringSize - 1)
    var next = Int.min / 2                  // position right after the last sample placed (none yet)
    var shift = 0                           // correction added to this input's timestamps (normally 0)
    var lateSince = Int.max                 // since when its buffers arrive too late to use (.max: they don't)
    var peak: Float = 0                     // loudest sample since the last status update
    var heard = false                       // has delivered anything but silence
    var bad = false                         // has complained about an unusable format
    var down = false, kick = 0              // watchdog: reported as stalled / last restart position

    init(_ name: String, channels: Int) {
        self.name = name
        ch = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: ringSize)
            p.initialize(repeating: 0, count: ringSize)
            return p
        }
    }

    deinit { ch.forEach { $0.deallocate() } }

    /// Decides where a buffer of `n` samples goes. `stamp` is the position its timestamp claims,
    /// `now` the current position, `done` the position up to which the mix is already written.
    /// Leaves `next` at the buffer's start and returns how many samples to write there (nil: skip it).
    func place(_ n: Int, stamp: Int, now: Int, done: Int) -> Int? {
        var at = stamp + shift
        // Ends before what is already written: too late to use. Normal for a moment at the start
        // and after a stall (old buffers catching up), so skip it. If it goes on for a second,
        // this input's timestamps have fallen behind the clock for good: go by arrival time instead.
        let late = at + n <= done
        if late && now - min(lateSince, now) < rate { lateSince = min(lateSince, now); return nil }
        lateSince = Int.max
        if late || at + n > now { shift += now - n - at; at = now - n }   // nor can a buffer end after now
        var off = at - next
        if abs(off) > jump { next = at; off = 0 }           // start or gap: jump, the gap stays silent
        return n + (abs(off) > slack ? off.signum() : 0)    // drift: one sample more/less to creep back
    }
}

/// Everything the Mac plays, through a Core Audio process tap (macOS 14.2+). Needs only the
/// "System Audio Recording" permission, which macOS asks for once on first use.
/// Delivers 48 kHz stereo float with the host time of each buffer's first sample.
final class SystemTap {
    var tap = AudioObjectID(kAudioObjectUnknown)
    var device = AudioObjectID(kAudioObjectUnknown)
    var proc: AudioDeviceIOProcID?

    static func property<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) throws -> T {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = initial, size = UInt32(MemoryLayout<T>.size)
        let err = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value)
        if err != noErr { throw Fail("Core Audio error \(err) reading property \(sel)") }
        return value
    }

    var rateListener: AudioObjectPropertyListenerBlock?
    var listenQueue: DispatchQueue?

    /// `onRateChange` is called on the main thread when the device rate changes: restart then.
    func start(on queue: DispatchQueue, onRateChange: @escaping () -> Void, _ deliver: @escaping (AVAudioPCMBuffer, UInt64) -> Void) throws {
        listenQueue = queue
        // A private tap on all processes' output, without muting it.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        if err != noErr { throw Fail("cannot tap system audio (Core Audio error \(err))") }

        // The tap is read through a private aggregate device, clocked by the current output device.
        let output = try Self.property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(kAudioObjectUnknown))
        let outputUID = try Self.property(output, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?)?.takeRetainedValue() as String? ?? ""
        let cfg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MeetRec system audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        err = AudioHardwareCreateAggregateDevice(cfg as CFDictionary, &device)
        if err != noErr { stop(); throw Fail("cannot open system audio (Core Audio error \(err))") }

        // The tap reports its own format, but buffers arrive at the aggregate device's rate, which
        // follows the output device. A Bluetooth headset whose mic is in use drops to 16 kHz (HFP)
        // while the tap still says 48 kHz: trusting the tap then plays the other side ~3x too fast.
        var asbd = try Self.property(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        let deviceRate = try Self.property(device, kAudioDevicePropertyNominalSampleRate, Float64(0))
        if deviceRate > 0 { asbd.mSampleRate = deviceRate }
        // If the rate changes while recording (the headset switches profile), start over.
        var rateAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let started = asbd.mSampleRate, dev = device
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if let r = try? Self.property(dev, kAudioDevicePropertyNominalSampleRate, Float64(0)), r > 0, r != started {
                DispatchQueue.main.async(execute: onRateChange)
            }
        }
        if AudioObjectAddPropertyListenerBlock(device, &rateAddr, queue, listener) == noErr { rateListener = listener }
        guard let inFormat = AVAudioFormat(streamDescription: &asbd),
              let outFormat = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            stop(); throw Fail("system audio has an unusable format (\(asbd.mSampleRate) Hz, \(asbd.mChannelsPerFrame) ch)")
        }
        let ratio = outFormat.sampleRate / inFormat.sampleRate

        err = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, inputTime, _, _ in
            guard inputTime.pointee.mFlags.contains(.hostTimeValid),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, bufferListNoCopy: input, deallocator: nil),
                  inBuf.frameLength > 0,
                  let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 64)
            else { return }
            var given = false
            converter.convert(to: outBuf, error: nil) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true; status.pointee = .haveData; return inBuf
            }
            if outBuf.frameLength > 0 { deliver(outBuf, inputTime.pointee.mHostTime) }
        }
        if err != noErr { stop(); throw Fail("cannot read system audio (Core Audio error \(err))") }
        err = AudioDeviceStart(device, proc)
        if err != noErr { stop(); throw Fail("cannot start system audio (Core Audio error \(err))") }
    }

    func stop() {
        if let l = rateListener, let lq = listenQueue {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(device, &addr, lq, l)
            rateListener = nil
        }
        if let p = proc { AudioDeviceStop(device, p); AudioDeviceDestroyIOProcID(device, p); proc = nil }
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device); device = AudioObjectID(kAudioObjectUnknown) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
    }
}

/// One recording, from start to stop. Make a new one for each recording.
final class Recorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// Called on the main thread: a status line every second, a message, or the end (with an error, or nil).
    var onStatus: (String) -> Void = { _ in }
    var onMessage: (String) -> Void = { _ in }
    var onEnd: (String?) -> Void = { _ in }

    // Everything down to `finish` runs on this queue.
    let q = DispatchQueue(label: "meetrec", qos: .userInitiated)
    let host = CMClockGetHostTimeClock()
    let sys = Track("system audio", channels: 2), mic = Track("microphone", channels: 1)
    var t0 = CMTime.invalid       // host time of position 0; invalid until recording begins
    var done = 0                  // everything before this position is mixed, encoded and in the file
    var ended = false             // finished: ignore anything that still arrives
    var path = "", fd: Int32 = -1
    let lame = lame_init()
    var mp3 = [UInt8](repeating: 0, count: 16384)
    var l = [Float](repeating: 0, count: 4800), r = [Float](repeating: 0, count: 4800)
    var micClock: CMClock?        // the clock microphone timestamps are in
    var ticks = 0
    var timer: DispatchSourceTimer?

    var now: Int { Int(CMTimeSubtract(CMClockGetTime(host), t0).seconds * Double(rate)) }

    func message(_ s: String) { DispatchQueue.main.async { self.onMessage(s) } }

    /// Puts `n` captured samples on the timeline. `pts` is the host time of the first one,
    /// `sample(c, i)` reads sample `i` of channel `c`.
    func put(_ n: Int, pts: CMTime, on t: Track, _ sample: (Int, Int) -> Float) {
        guard !ended, t0.isValid, n > 0 else { return }
        let stamp = Int((CMTimeSubtract(pts, t0).seconds * Double(rate)).rounded())
        guard let m = t.place(n, stamp: stamp, now: now, done: done) else { return }
        if t.next + m > done + ringSize { drain(to: t.next + m - ringSize) }   // ring full (we stalled)
        if ended { return }                                                     // ...and writing that failed
        for (c, ring) in t.ch.enumerated() {
            for i in 0..<m where t.next + i >= done {
                let v = sample(c, min(i, n - 1))
                ring[(t.next + i) & (ringSize - 1)] = v
                t.peak = max(t.peak, abs(v))
            }
        }
        if t.peak > 0 { t.heard = true }
        t.next += m
    }

    /// Mixes everything before position `end` into the mp3 (what a track lacks is silence) and frees that ring space.
    func drain(to end: Int) {
        while done < end && !ended {
            let n = min(end - done, l.count)
            for i in 0..<n {
                let j = (done + i) & (ringSize - 1)
                let m = mic.ch[0][j]
                l[i] = max(-1, min(1, sys.ch[0][j] + m))
                r[i] = max(-1, min(1, sys.ch[1][j] + m))
                mic.ch[0][j] = 0; sys.ch[0][j] = 0; sys.ch[1][j] = 0
            }
            write(Int(lame_encode_buffer_ieee_float(lame, l, r, Int32(n), &mp3, Int32(mp3.count))))
            done += n
        }
    }

    /// Appends the first `n` bytes of `mp3` to the file.
    func write(_ n: Int) {
        var off = 0
        while off < n && !ended {
            let w = mp3.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, n - off) }
            if w < 0 && errno == EINTR { continue }
            if w <= 0 {
                let why = String(cString: strerror(errno))
                ftruncate(fd, lseek(fd, 0, SEEK_END) - off_t(off))   // drop the half-written chunk: end on a whole frame
                return finish("cannot write to \(path): \(why)")
            }
            off += w
        }
    }

    /// Every 100 ms: encode what is due. Every second: status update and input watchdog.
    func tick() {
        drain(to: now - lag)
        ticks += 1
        guard ticks % 10 == 0, !ended else { return }
        let s = now / rate
        func level(_ t: Track) -> String { t.peak > 0 ? String(format: "%.0f dB", 20 * log10(t.peak)) : "silent" }
        let status = String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) + "   mic \(level(mic)) · system \(level(sys))"
        DispatchQueue.main.async { self.onStatus(status) }
        mic.peak = 0; sys.peak = 0
        // A live microphone always has some noise. Pure silence means it is muted or blocked: say so early.
        if ticks == 50 && !mic.heard { message("The microphone is delivering only silence (muted, or no permission?)") }
        // Both inputs deliver buffers all the time, silent or not. None for 3 s = unplugged or stuck: reopen.
        for (t, restart) in [(mic, { @MainActor in try self.startMic() }), (sys, { @MainActor in try self.startSys() })] {
            let quiet = now - t.next > 3 * rate
            if quiet && now - t.kick > 3 * rate {
                t.kick = now
                if !t.down { t.down = true; message("No audio from the \(t.name) - reconnecting") }
                DispatchQueue.main.async { if !self.q.sync(execute: { self.ended }) { try? restart() } }
            } else if !quiet && t.down {
                t.down = false; message("The \(t.name) is back")
            }
        }
    }

    /// Creates the output file and starts the clock. Called once both inputs are running.
    func begin(in dir: String) throws {
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        catch { throw Fail("cannot create the folder \(dir): \(error.localizedDescription)") }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        path = dir + "/meeting-" + stamp.string(from: Date()) + ".mp3"
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND, 0o644)
        if fd < 0 { throw Fail("cannot create \(path): \(String(cString: strerror(errno)))") }

        lame_set_in_samplerate(lame, Int32(rate)); lame_set_out_samplerate(lame, Int32(rate))
        lame_set_num_channels(lame, 2)
        lame_set_brate(lame, 128)             // constant bitrate: a cut-off file still reports its true length
        lame_set_bWriteVbrTag(lame, 0)        // no header frame that would need patching at the end
        lame_set_disable_reservoir(lame, 1)   // every frame self-contained: the file always ends on a whole frame
        if lame_init_params(lame) < 0 { close(fd); unlink(path); throw Fail("mp3 encoder failed to start") }

        t0 = CMClockGetTime(host)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { self.tick() }
        t.resume(); timer = t
    }

    /// Ends the recording (on `q`). Nothing here is needed for the file to be playable; it only adds the last half second.
    /// With `error` (the file can't be written any more) it just reports and leaves what is on disk.
    func finish(_ error: String? = nil) {
        guard !ended, fd >= 0 else { return }
        if error == nil {
            drain(to: now)
            write(Int(lame_encode_flush(lame, &mp3, Int32(mp3.count))))
            if ended { return }   // that write failed and already finished with its error
        }
        ended = true
        timer?.cancel()
        close(fd)
        lame_close(lame)
        var warn = [String]()
        for t in [mic, sys] where !t.heard { warn.append("No sound came from the \(t.name) during this recording.") }
        if !warn.isEmpty { message(warn.joined(separator: " ")) }
        DispatchQueue.main.async {
            self.session?.stopRunning()
            self.tap?.stop()
            self.onEnd(error)
        }
    }

    // MARK: inputs (started and restarted on the main thread)

    var tap: SystemTap?
    var session: AVCaptureSession?

    /// System audio, 48 kHz stereo float.
    @MainActor func startSys() throws {
        tap?.stop()
        let t = SystemTap()
        try t.start(on: q, onRateChange: { [weak self, weak t] in
            // Only the tap that is still current restarts, and only while recording.
            guard let self, let t, self.tap === t, !self.q.sync(execute: { self.ended }) else { return }
            self.message("System audio format changed - reconnecting")
            try? self.startSys()
        }) { [unowned self] buf, hostTime in
            guard let data = buf.floatChannelData else { return }
            put(Int(buf.frameLength), pts: CMClockMakeHostTimeFromSystemUnits(hostTime), on: sys) { c, i in data[c][i] }
        }
        tap = t
    }

    /// Default microphone. AVFoundation converts whatever the device delivers to 48 kHz mono float.
    @MainActor func startMic() throws {
        session?.stopRunning()
        guard let device = AVCaptureDevice.default(for: .audio) else { throw Fail("no microphone found") }
        let s = AVCaptureSession(), out = AVCaptureAudioDataOutput()
        out.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                             AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                             AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        out.setSampleBufferDelegate(self, queue: q)
        let input = try AVCaptureDeviceInput(device: device)
        guard s.canAddInput(input), s.canAddOutput(out) else { throw Fail("cannot use the microphone (\(device.localizedName))") }
        s.addInput(input)
        s.addOutput(out)
        s.startRunning()
        guard s.isRunning else { throw Fail("cannot start the microphone (\(device.localizedName))") }
        session = s
        q.sync { micClock = s.synchronizationClock }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let clock = micClock, let f = sb.formatDescription?.audioStreamBasicDescription else { return }
        guard f.mFormatID == kAudioFormatLinearPCM, f.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              f.mBitsPerChannel == 32, Int(f.mSampleRate) == rate else {
            if !mic.bad { mic.bad = true; message("The microphone arrives in an unexpected format (\(f.mSampleRate) Hz, \(f.mBitsPerChannel) bit) - not recorded") }
            return
        }
        let n = sb.numSamples
        let pts = CMSyncConvertTime(sb.presentationTimeStamp, from: clock, to: host)
        try? sb.withAudioBufferList { list, _ in
            let b = list[0], step = Int(b.mNumberChannels)   // mono; if interleaved, take the first channel
            guard let p = b.mData?.assumingMemoryBound(to: Float.self), Int(b.mDataByteSize) >= n * step * 4 else { return }
            put(n, pts: pts, on: mic) { _, i in p[i * step] }
        }
    }

    /// Checks the microphone permission, starts both inputs, and only then creates the file: no input, no file.
    /// The system audio permission is asked by macOS itself when the tap starts.
    @MainActor func start(in dir: String) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw Fail("No microphone permission. Allow MeetRec in System Settings > Privacy & Security > Microphone.")
        }
        try startSys()
        do { try startMic() } catch { tap?.stop(); throw error }
        do { try q.sync { try begin(in: dir) } } catch { session?.stopRunning(); tap?.stop(); throw error }
    }

    /// Stops the recording and waits until the file is complete.
    func stop() { q.sync { finish() } }
}

// MARK: - menu bar

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var recorder: Recorder?
    var starting = false
    var status = ""                 // shown under Start/Stop
    var lastFile: String?
    var awake: NSObjectProtocol?
    var signals: [DispatchSourceSignal] = []

    var dir: String {
        get { savedDir() }
        set { UserDefaults.standard.set(newValue, forKey: "dir") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.imagePosition = .imageLeading
        updateIcon()
        // kill / Ctrl+C on the process: end the recording cleanly, then quit.
        for s in [SIGINT, SIGTERM, SIGHUP] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
            src.setEventHandler { self.recorder?.stop(); exit(0) }
            src.resume(); signals.append(src)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        recorder?.stop()
        return .terminateNow
    }

    func updateIcon() {
        guard let b = item.button else { return }
        let on = recorder != nil
        let img = NSImage(systemSymbolName: on ? "record.circle.fill" : "record.circle", accessibilityDescription: "MeetRec")
        img?.isTemplate = !on
        b.image = img
        b.contentTintColor = on ? .systemRed : nil
        b.title = ""
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, key: String = "") -> NSMenuItem {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.target = self
            i.isEnabled = action != nil
            return i
        }
        if starting { _ = add("Starting…", nil) }
        else if recorder != nil { _ = add("Stop Recording", #selector(toggle), key: "r") }
        else { _ = add("Start Recording", #selector(toggle), key: "r") }
        if !status.isEmpty { _ = add(status, nil) }
        if lastFile != nil { _ = add("Show Last Recording", #selector(showLast)) }
        menu.addItem(.separator())
        _ = add("Save to: " + (dir as NSString).abbreviatingWithTildeInPath, nil)
        _ = add("Change Folder…", #selector(chooseDir))
        _ = add("Open Folder", #selector(openDir))
        menu.addItem(.separator())
        let login = add("Open at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        _ = add("Quit MeetRec", #selector(quit), key: "q")
    }

    /// Updates the status line, live even while the menu is open.
    func setStatus(_ s: String) {
        status = s
        if let i = menu.items.dropFirst().first, !i.isSeparatorItem, i.action == nil { i.title = s }
    }

    @objc func toggle() {
        if let r = recorder { r.stop(); return }
        let r = Recorder()
        r.onStatus = { [weak self] s in
            self?.setStatus("● " + s)
            self?.item.button?.title = " " + s.prefix(8)
        }
        r.onMessage = { [weak self] s in self?.setStatus("⚠︎ " + s) }
        r.onEnd = { [weak self, weak r] error in
            guard let self, let r, self.recorder === r else { return }
            self.recorder = nil
            if let a = self.awake { ProcessInfo.processInfo.endActivity(a); self.awake = nil }
            self.lastFile = r.path
            self.setStatus("Saved " + (r.path as NSString).lastPathComponent)
            self.updateIcon()
            if let error { self.alert("Recording stopped", error) }
        }
        starting = true
        setStatus("")
        Task { @MainActor in
            do {
                try await r.start(in: dir)
                recorder = r
                // An idle machine must not sleep mid-recording.
                awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "recording a meeting")
                setStatus("● 00:00:00   recording to " + (r.path as NSString).lastPathComponent)
            } catch {
                setStatus("")
                alert("Could not start recording", error.localizedDescription)
            }
            starting = false
            updateIcon()
        }
    }

    @objc func chooseDir() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Save Here"
        p.message = "Choose where MeetRec saves recordings"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        p.directoryURL = URL(fileURLWithPath: dir)
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, let url = p.url { dir = url.path }
    }

    @objc func openDir() {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    @objc func showLast() {
        if let f = lastFile { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f)]) }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { alert("Could not change Open at Login", error.localizedDescription) }
    }

    @objc func quit() { NSApp.terminate(nil) }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

/// The folder chosen in the menu, or ~/Desktop/meetrec.
func savedDir() -> String { UserDefaults.standard.string(forKey: "dir") ?? NSHomeDirectory() + "/Desktop/meetrec" }

// MARK: - terminal mode (./meetrec): record until Ctrl+C

func cli() -> Never {
    let tty = isatty(1) != 0
    let cr = tty ? "\r\u{1B}[K" : ""
    let env = ProcessInfo.processInfo.environment["MEETREC_DIR"] ?? ""
    let dir = env.isEmpty ? savedDir() : env
    let r = Recorder()
    r.onStatus = { s in if tty { print(cr + "recording " + s + "   (Ctrl+C to stop) ", terminator: ""); fflush(stdout) } }
    r.onMessage = { s in print(cr + s) }
    r.onEnd = { error in
        if let error { fputs(cr + "meetrec: \(error)\n", stderr) }
        let s = r.done / rate
        print(cr + String(format: "saved: %@  (%02d:%02d:%02d)", r.path, s / 3600, s / 60 % 60, s % 60))
        exit(error == nil ? 0 : 1)
    }
    // Ctrl+C, kill, closed terminal: all end the recording the same clean way.
    signal(SIGPIPE, SIG_IGN)
    var sources: [DispatchSourceSignal] = []
    for s in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(s, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
        src.setEventHandler { if r.fd >= 0 { r.stop() } else { exit(1) } }
        src.resume(); sources.append(src)
    }
    Task { @MainActor in
        do { try await r.start(in: dir) } catch { fputs("meetrec: \(error.localizedDescription)\n", stderr); exit(1) }
        print("recording to \(r.path)  (Ctrl+C to stop)")
    }
    let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "recording a meeting")
    withExtendedLifetime((sources, awake)) { RunLoop.main.run() }
    exit(0)
}

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.contains("--cli") { cli() }
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
