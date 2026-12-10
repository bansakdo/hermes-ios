// 구현 목적: 통화의 `생각 중 소리`(call-sync). 말을 보낸 뒤 답의 첫 소리가 나기까지(또 답 중간에 2초 넘게 조용히 기다릴 때) 작게 되풀이하는 소리.
//   그리고 `통화 시작 소리`(CallStartSound): 통화가 열려 듣기 시작할 때 한 번 나는 짧은 소리(Resources/Sounds/start-<이름>.wav, 기본 올라가는 두 음).
// 설계: 소리 파일은 Resources/Sounds/cue-<이름>.wav(44.1kHz 모노, 한 파일에 같은 무늬 3번). 파일 전체를 되풀이한다.
//       고른 값은 AppSettings.thinkingCue(nil = 끔)에 저장하고, 통화를 열 때 엔진에 넘긴다. 아직 사용자가 소리를 정하지 않아
//       후보 8개를 모두 넣어 두고 설정 › 음성 통화 › `생각 중 소리`에서 골라 들어 보게 한다(기본 울림).
import Foundation

enum ThinkingCue: String, CaseIterable, Identifiable, Sendable {
    case ticks, pulse, ping, dots, drop, hmm, keys, hum

    static let `default`: ThinkingCue = .pulse
    /// 설정에 저장하는 `끔` 값.
    static let offValue = "off"

    var id: String { rawValue }

    /// 설정 화면 이름(명사형).
    var title: String {
        switch self {
        case .ticks: "똑딱"
        case .pulse: "울림"
        case .ping: "두 음"
        case .dots: "점 세 개"
        case .drop: "물방울"
        case .hmm: "음…"
        case .keys: "키보드"
        case .hum: "허밍"
        }
    }

    var fileName: String { "cue-\(rawValue)" }

    /// 앱에 들어 있는 소리 파일.
    func url(in bundle: Bundle = .main) -> URL? { bundle.url(forResource: fileName, withExtension: "wav") }

    /// 저장 값 → 소리(nil = 끔). 값이 없거나 모르는 값이면 기본.
    static func stored(_ raw: String?) -> ThinkingCue? {
        guard let raw else { return .default }
        if raw == offValue { return nil }
        return ThinkingCue(rawValue: raw) ?? .default
    }

    /// 소리 → 저장 값.
    static func storedValue(_ cue: ThinkingCue?) -> String { cue?.rawValue ?? offValue }
}

/// 통화가 열려 듣기 시작할 때 한 번 나는 소리. nil = 끔.
enum CallStartSound: String, CaseIterable, Identifiable, Sendable {
    case chime, arp, boop, bell, swell

    static let `default`: CallStartSound = .chime

    var id: String { rawValue }

    /// 설정 화면 이름(명사형).
    var title: String {
        switch self {
        case .chime: "올라가는 두 음"
        case .arp: "도미솔"
        case .boop: "뿝삡"
        case .bell: "종소리"
        case .swell: "차오르는 울림"
        }
    }

    var fileName: String { "start-\(rawValue)" }

    func url(in bundle: Bundle = .main) -> URL? { bundle.url(forResource: fileName, withExtension: "wav") }

    /// 저장 값 → 소리(nil = 끔). 값이 없거나 모르는 값이면 기본. 끔은 ThinkingCue.offValue와 같은 값.
    static func stored(_ raw: String?) -> CallStartSound? {
        guard let raw else { return .default }
        if raw == ThinkingCue.offValue { return nil }
        return CallStartSound(rawValue: raw) ?? .default
    }

    static func storedValue(_ sound: CallStartSound?) -> String { sound?.rawValue ?? ThinkingCue.offValue }
}
