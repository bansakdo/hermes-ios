// 구현 목적: 설정 › 알림. 받을 알림(대화 답장·편지함 켬/끔, 작업 결과 모두/실패만/끔)과 표시(내용 미리보기, 앱 아이콘 배지).
// 값은 바로 저장하고 서버 기기 설정에 반영한다(PushNotifications.change). iPhone 알림 권한이 꺼져 있으면 warn 안내와 `설정 열기`.
// 시안: 푸시 알림 설계(2026-12-05) Settings 화면(사용자 승인). 처음 열 때 권한을 아직 묻지 않았으면 묻는다.
import SwiftUI
import UIKit

enum NotificationSettingsPresentation {
    /// 권한 꺼짐 안내: 사용자가 거절했을 때만(아직 묻지 않음·확인 전에는 숨긴다).
    static func showsPermissionWarning(_ authorization: PushAuthorization) -> Bool {
        authorization == .denied
    }

    static func jobsText(_ jobs: PushSettings.Jobs) -> String {
        switch jobs {
        case .all: "모두"
        case .failures: "실패만"
        case .off: "끔"
        }
    }
}

struct NotificationSettingsView: View {
    @Environment(PushNotifications.self) private var push
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            // 권한이 꺼져 있으면 아래 설정이 소용없으므로 맨 위에 둔다.
            if NotificationSettingsPresentation.showsPermissionWarning(push.authorization) {
                Section {
                    permissionWarning
                }
                .listRowBackground(Theme.warn.opacity(0.12))
            }
            Section {
                Toggle(isOn: binding(\.replies)) {
                    row("대화 답장", "앱을 보고 있지 않을 때 답장 완료")
                }
                .accessibilityIdentifier("notifications.replies")
                Toggle(isOn: binding(\.inbox)) {
                    row("편지함", "승인·질문 요청, 알림, 오류 분석")
                }
                .accessibilityIdentifier("notifications.inbox")
                // 고르는 화면도 앱 배경색을 쓰도록 기본 Picker(navigationLink) 대신 직접 연다.
                NavigationLink {
                    NotificationJobsPicker(selection: binding(\.jobs))
                } label: {
                    HStack {
                        row("작업 결과", "예약 작업 완료·실패")
                        Spacer()
                        Text(NotificationSettingsPresentation.jobsText(push.settings.jobs)).foregroundStyle(Theme.muted)
                    }
                }
                .accessibilityIdentifier("notifications.jobs")
            } header: {
                Text("받을 알림")
            } footer: {
                Text("같은 알림이 10분 안에 반복되면 한 번만 알림(편지함에는 모두 남음)")
                    .foregroundStyle(Theme.muted)
            }
            .listRowBackground(Theme.surface)

            Section("표시") {
                Toggle(isOn: binding(\.preview)) {
                    row("내용 미리보기", "끄면 제목만 표시")
                }
                .accessibilityIdentifier("notifications.preview")
                Toggle(isOn: binding(\.badge)) {
                    row("앱 아이콘 배지", "안 읽은 편지함 수")
                }
                .accessibilityIdentifier("notifications.badge")
            }
            .listRowBackground(Theme.surface)

        }
        .tint(Theme.accent)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("알림")
        .navigationBarTitleDisplayMode(.inline)
        // 처음 열 때 아직 묻지 않았으면 권한을 묻는다. 이미 정했으면 지금 상태만 읽는다.
        .task { await push.requestAuthorizationIfNeeded() }
        // iPhone 설정에서 알림을 켜고 돌아오면 안내를 다시 판정한다.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await push.refreshAuthorization() } }
        }
    }

    private var permissionWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("iPhone 알림 꺼짐")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.warn)
            Text("iPhone 설정에서 Hermes 알림 허용 필요")
                .font(.footnote)
                .foregroundStyle(Theme.strong)
            Button("설정 열기") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .buttonStyle(.borderless)
            .accessibilityIdentifier("notifications.openSettings")
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }

    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(.footnote)
                .foregroundStyle(Theme.muted)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<PushSettings, Value>) -> Binding<Value> {
        Binding {
            push.settings[keyPath: keyPath]
        } set: { value in
            var next = push.settings
            next[keyPath: keyPath] = value
            push.change(next)
        }
    }
}

/// 설정 › 알림 › 작업 결과: 모두 / 실패만 / 끔 중 하나. 고르면 바로 저장된다.
struct NotificationJobsPicker: View {
    @Binding var selection: PushSettings.Jobs

    var body: some View {
        Form {
            Section {
                ForEach(PushSettings.Jobs.allCases, id: \.self) { jobs in
                    Button {
                        selection = jobs
                    } label: {
                        HStack {
                            Text(NotificationSettingsPresentation.jobsText(jobs)).foregroundStyle(Theme.strong)
                            Spacer()
                            if selection == jobs {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selection == jobs ? .isSelected : [])
                    .accessibilityIdentifier("notifications.jobs.\(jobs.rawValue)")
                }
            }
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("작업 결과")
        .navigationBarTitleDisplayMode(.inline)
    }
}
