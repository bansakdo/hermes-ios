// 구현 목적: 작업 하나를 목록·상세에서 어떻게 보여 줄지(상태 문구·밀기 동작·지금 실행 가능 여부)와 폴링 조건을 순수 함수로 정한다.
// 디자인 패턴: 뷰는 이 값만 읽는다. Hermes는 끝난 작업을 enabled=false, state="completed"로 남기므로 일시정지와 구분한다.
import SwiftUI

struct JobPresentation: Equatable {
    enum Status: Equatable { case active, running, paused, completed }
    enum Swipe: Equatable { case pause, resume }

    let status: Status
    /// 밀기 버튼. 완료된 작업은 다시 켤 수 없어 nil.
    let swipe: Swipe?
    let canRun: Bool
    /// 지금 실행을 못 하는 이유.
    let runHint: String?

    init(_ job: CronJob) {
        let completed = job.state == "completed"
        if job.running {
            status = .running
        } else if completed {
            status = .completed
        } else if !job.enabled {
            status = .paused
        } else {
            status = .active
        }
        swipe = completed ? nil : (job.enabled ? .pause : .resume)
        canRun = job.enabled && !completed
        runHint = completed ? "완료된 작업은 다시 실행 불가"
            : !job.enabled ? "일시정지된 작업은 먼저 재개 필요" : nil
    }

    /// 상세의 `받을 곳` 줄. 서버가 이름을 주지 않았으면(옛 서버·받을 곳 없음) nil.
    static func deliverText(_ job: CronJob) -> String? {
        guard let labels = job.deliverLabels, !labels.isEmpty else { return nil }
        return labels.joined(separator: ", ")
    }

    var statusText: String? {
        switch status {
        case .active: nil
        case .running: "실행 중"
        case .paused: "일시정지됨"
        case .completed: "완료됨"
        }
    }
}

enum JobsPolling {
    /// 작업 탭이 선택돼 있고 앱이 앞에 있을 때만 폴링한다.
    static func shouldPoll(tab: AppNavigation.Tab, scenePhase: ScenePhase) -> Bool {
        tab == .jobs && scenePhase == .active
    }
}
