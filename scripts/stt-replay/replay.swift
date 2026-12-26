import AVFoundation
import Foundation
import Speech

// Replays a recorded take through SFSpeechRecognizer with the same request
// settings as ios/Runner/AppleSttPlugin.swift, in real time, and prints every
// callback so a mid-task transcript reset is visible.
//
// macOS only grants speech recognition to an app bundle, and asks again
// after every rebuild (an ad-hoc signature is a new identity):
//
//   swiftc -O replay.swift -o replay
//   mkdir -p SttReplay.app/Contents/MacOS && cp replay SttReplay.app/Contents/MacOS/
//   # SttReplay.app/Contents/Info.plist needs CFBundleIdentifier,
//   # CFBundleExecutable=replay, CFBundlePackageType=APPL and
//   # NSSpeechRecognitionUsageDescription.
//   codesign --force --sign - SttReplay.app
//   afconvert -f WAVE -d LEI16@16000 -c 1 take.m4a take.wav
//   open -W -n --stdout out.txt SttReplay.app --args "$PWD/take.wav" "$PWD/line.txt" en-US
//
// line.txt holds the script line, used for the same vocabulary hints the app
// passes. Lines starting "JSON" carry the full text of each result.
let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: replay <wav> <line.txt> [locale]"); exit(2) }
let url = URL(fileURLWithPath: args[1])
let lineText = try! String(contentsOfFile: args[2], encoding: .utf8)
let locale = args.count > 3 ? args[3] : "en-US"

func log(_ s: String) { print(s); fflush(stdout) }

let status = SFSpeechRecognizer.authorizationStatus()
log("auth status raw=\(status.rawValue)")
if status == .notDetermined {
    let sem = DispatchSemaphore(value: 0)
    SFSpeechRecognizer.requestAuthorization { s in log("requested → \(s.rawValue)"); sem.signal() }
    if sem.wait(timeout: .now() + 1500) == .timedOut { log("authorization timed out"); exit(3) }
}
guard SFSpeechRecognizer.authorizationStatus() == .authorized else { log("not authorized"); exit(4) }

guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)), recognizer.isAvailable else {
    log("recognizer unavailable"); exit(5)
}
log("onDevice supported=\(recognizer.supportsOnDeviceRecognition)")

let clean = lineText.replacingOccurrences(of: "[^\\w\\s']", with: "", options: .regularExpression)
    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    .trimmingCharacters(in: .whitespaces)
var seen = Set<String>(); var words: [String] = []
for w in clean.split(separator: " ").map(String.init) where w.count > 1 {
    if seen.insert(w).inserted { words.append(w) }
}
let hints = [clean] + words

let file = try! AVAudioFile(forReading: url)
let format = file.processingFormat
let start = Date()
var sessions = 0
var done = false

func t() -> String { String(format: "%6.2f", Date().timeIntervalSince(start)) }

func startSession() -> SFSpeechAudioBufferRecognitionRequest {
    sessions += 1
    let n = sessions
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.taskHint = .dictation
    if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
    request.contextualStrings = hints
    request.addsPunctuation = false
    var lastCount = 0
    _ = recognizer.recognitionTask(with: request) { result, error in
        if let r = result {
            let text = r.bestTranscription.formattedString
            let ws = text.split(separator: " ")
            let flag = ws.count < lastCount - 2 ? "  <<< SHRANK from \(lastCount)" : ""
            lastCount = ws.count
            let head = ws.prefix(4).joined(separator: " ")
            let tail = ws.suffix(5).joined(separator: " ")
            log("\(t()) s\(n) words=\(ws.count) final=\(r.isFinal) meta=\(r.speechRecognitionMetadata != nil) [\(head) … \(tail)]\(flag)")
            if let data = try? JSONSerialization.data(withJSONObject: ["text": text, "final": r.isFinal, "meta": r.speechRecognitionMetadata != nil]), let line = String(data: data, encoding: .utf8) { log("JSON " + line) }
            if r.isFinal { log("\(t()) s\(n) FINAL text: \(text)") }
        }
        if let e = error as NSError? {
            log("\(t()) s\(n) ERROR \(e.domain) \(e.code) \(e.localizedDescription)")
        }
    }
    return request
}

var request = startSession()
let chunk: AVAudioFrameCount = 4096
let queue = DispatchQueue(label: "feed")
queue.async {
    var fed: Double = 0
    while true {
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
        do { try file.read(into: buf, frameCount: chunk) } catch { break }
        if buf.frameLength == 0 { break }
        request.append(buf)
        fed += Double(buf.frameLength) / format.sampleRate
        let ahead = fed - Date().timeIntervalSince(start)
        if ahead > 0 { Thread.sleep(forTimeInterval: ahead) }
    }
    // Trailing silence like the phone's 7 s wait.
    let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk)!
    silent.frameLength = chunk
    for _ in 0..<Int(4 * format.sampleRate / Double(chunk)) {
        request.append(silent)
        Thread.sleep(forTimeInterval: Double(chunk) / format.sampleRate)
    }
    log("\(t()) feed finished, ending audio")
    request.endAudio()
    Thread.sleep(forTimeInterval: 3)
    done = true
}
while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
