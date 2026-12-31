// 구현 목적: 단체방 화면이 쓰는 서버 기능. 실제 구현은 APIClient 확장.
// 디자인 패턴: ToolConnectionsAPI처럼 HermesAPI와 떼어 RoomStore 테스트에서 가짜로 바꾼다.
import Foundation

protocol RoomsAPI: Sendable {
    /// 옛 플러그인(/rooms 없음)이면 .notFound.
    func rooms() async throws -> RoomsEnvelope
    func room(id: String) async throws -> RoomDetail
    /// 만들 권한이 없으면 .server(403).
    func createRoom(clientId: String, profiles: [String], lead: String, name: String?) async throws -> Room
    /// nil인 필드는 보내지 않는다. 진행 중 참여자·대장 변경은 .roomConflict.
    func updateRoom(id: String, name: String?, leadMemberId: String?, addProfiles: [String]?, conclusionBy: RoomConclusionBy?) async throws -> Room
    func deleteRoom(id: String) async throws
    /// 같은 clientId와 내용은 몇 번 보내도 한 번만 남는다. 내용이 다르거나 이미 취소한 글("cancelled")이면 .roomConflict. cardId nil = 새 질문.
    func sendRoomMessage(roomId: String, clientId: String, text: String, to: String?, cardId: String?) async throws -> RoomPending
    /// 이미 보냈거나 보내는 중이면 .roomConflict.
    func cancelRoomMessage(roomId: String, clientId: String) async throws
    func concludeRoomCard(roomId: String, cardId: String) async throws
    /// 거절은 .roomConflict("not_paused" | "used_up" | "superseded").
    func continueRoomCard(roomId: String, cardId: String) async throws
    func stopRoom(id: String) async throws
    /// 실행 여부를 모르는 작업: retry면 다시 실행, 아니면 그대로 둔다.
    func resolveRoomTask(roomId: String, task: RoomCard.UncertainTask, retry: Bool) async throws
    /// choice는 once | deny. 이미 끝난 승인이면 .roomConflict("no_longer_pending").
    func approveRoomCommand(roomId: String, approval: RoomCard.Approval, choice: String) async throws
    /// 보고 있는 방의 알림을 서버가 건너뛰게 한다(60초 뒤 만료).
    func setRoomViewing(roomId: String, viewing: Bool) async throws
}
