// 구현 목적: 대화 목록 레이아웃(ChatListLayout·ChatListGeometry·ChatHeightCache) 단위 테스트: 쌓기 좌표, 앵커 위/아래 실측 차이의
// contentOffsetAdjustment, 높이 캐시 키(폭·내용 버전·글자 크기), 맨 위·아래 위치와 끝 너머 막기(인셋 포함).
// 인셋 예시는 iPhone Duo에서 잰 값이다: 위 82+8, 아래 입력창 103 + 홈 표시 34 + 8, 키보드가 있으면 아래 103 + 8.
import UIKit
import XCTest
@testable import Hermes

@MainActor
final class ChatListLayoutTests: XCTestCase {
    // MARK: - 쌓기

    func testStacksRowsTopToBottom() {
        let (minYs, total) = ChatListGeometry.stack([60, 44, 240])
        XCTAssertEqual(minYs, [0, 60, 104])
        XCTAssertEqual(total, 344)
        XCTAssertEqual(ChatListGeometry.stack([]).total, 0)
    }

    func testFirstVisibleRowStraddlesTheTopEdge() {
        let minYs: [CGFloat] = [0, 60, 104], heights: [CGFloat] = [60, 44, 240]
        XCTAssertEqual(ChatListGeometry.firstVisible(minYs: minYs, heights: heights, visibleTop: 0), 0)
        XCTAssertEqual(ChatListGeometry.firstVisible(minYs: minYs, heights: heights, visibleTop: 60), 1, "끝이 위끝에 닿은 행은 안 보인다")
        XCTAssertEqual(ChatListGeometry.firstVisible(minYs: minYs, heights: heights, visibleTop: 200), 2)
        XCTAssertNil(ChatListGeometry.firstVisible(minYs: minYs, heights: heights, visibleTop: 400))
    }

    // MARK: - 맨 위·아래, 끝 너머

    private let duo = UIEdgeInsets(top: 90, left: 0, bottom: 145, right: 0)
    private let duoKeyboard = UIEdgeInsets(top: 90, left: 0, bottom: 111, right: 0)

    func testMaxOffsetPutsTheLastRowAboveTheComposer() {
        // 내용 7771, 높이 678: 마지막 줄이 입력창 위(아래 인셋 145)에 닿는 위치.
        XCTAssertEqual(ChatListGeometry.maxOffset(contentHeight: 7771, boundsHeight: 678, insets: duo), 7238)
        // 키보드가 올라오면 목록 높이가 374로 줄고 아래 인셋은 입력창만.
        XCTAssertEqual(ChatListGeometry.maxOffset(contentHeight: 7771, boundsHeight: 374, insets: duoKeyboard), 7508)
        XCTAssertEqual(ChatListGeometry.maxOffset(contentHeight: 200, boundsHeight: 678, insets: duo), -90, "짧은 대화는 맨 위")
        XCTAssertEqual(ChatListGeometry.minOffset(insets: duo), -90)
    }

    func testClampKeepsTheOffsetInsideTheContent() {
        // 턴이 접혀 내용이 8221 → 4093으로 줄었는데 위치가 7000에 남았다: 맨 아래로 들인다(빈 바탕 금지).
        XCTAssertEqual(ChatListGeometry.clamp(7000, contentHeight: 4093, boundsHeight: 678, insets: duo), 3560)
        XCTAssertEqual(ChatListGeometry.clamp(-300, contentHeight: 4093, boundsHeight: 678, insets: duo), -90, "맨 위 너머")
        XCTAssertEqual(ChatListGeometry.clamp(1200, contentHeight: 4093, boundsHeight: 678, insets: duo), 1200, "안쪽은 그대로")
    }

    /// 짧은 대화는 예전 목록처럼 아래에 붙는다: 보이는 높이보다 짧은 만큼 위 인셋을 더해 마지막 행이 입력창 바로 위에 온다.
    func testShortContentHugsTheBottom() {
        // Duo: 높이 678, 위 90, 아래 145 → 보이는 높이 443. 내용 200이면 위 인셋 90 + 243.
        let insets = ChatListGeometry.bottomAligned(duo, contentHeight: 200, boundsHeight: 678)
        XCTAssertEqual(insets.top, 333)
        XCTAssertEqual(insets.bottom, 145)
        let offset = ChatListGeometry.maxOffset(contentHeight: 200, boundsHeight: 678, insets: insets)
        XCTAssertEqual(offset, -333)
        XCTAssertEqual(200 - offset, 678 - 145, "마지막 행 아래끝이 입력창 위끝(화면 y 533)")
        XCTAssertEqual(ChatListGeometry.minOffset(insets: insets), offset, "맨 위 = 맨 아래: 끌었다 놓으면 같은 자리")
        XCTAssertEqual(ChatListGeometry.clamp(-90, contentHeight: 200, boundsHeight: 678, insets: insets), -333,
                       "끝 너머 막기는 그대로")
    }

    func testContentTallerThanTheViewKeepsItsInsets() {
        XCTAssertEqual(ChatListGeometry.bottomAligned(duo, contentHeight: 443, boundsHeight: 678), duo, "딱 맞으면 그대로")
        XCTAssertEqual(ChatListGeometry.bottomAligned(duo, contentHeight: 7771, boundsHeight: 678), duo)
        XCTAssertEqual(ChatListGeometry.bottomAligned(duoKeyboard, contentHeight: 150, boundsHeight: 374).top, 90 + 23,
                       "키보드: 보이는 높이 173")
    }

    // MARK: - 위쪽 실측 보정

    func testMeasuringARowAboveTheAnchorMovesTheOffsetByTheSameAmount() {
        XCTAssertEqual(ChatListGeometry.offsetAdjustment(itemMinY: 100, anchorMinY: 500, delta: 180), 180)
        XCTAssertEqual(ChatListGeometry.offsetAdjustment(itemMinY: 100, anchorMinY: 500, delta: -196), -196)
    }

    func testMeasuringTheAnchorOrRowsBelowDoesNotMoveTheOffset() {
        XCTAssertEqual(ChatListGeometry.offsetAdjustment(itemMinY: 500, anchorMinY: 500, delta: 180), 0, "앵커 자신은 아래로 자란다")
        XCTAssertEqual(ChatListGeometry.offsetAdjustment(itemMinY: 900, anchorMinY: 500, delta: 180), 0)
        XCTAssertEqual(ChatListGeometry.offsetAdjustment(itemMinY: 100, anchorMinY: nil, delta: 180), 0, "앵커를 모르면 옮기지 않는다")
    }

    /// 실제 레이아웃: 앵커(b) 위의 a가 실측되면 a의 차이만큼 contentOffsetAdjustment, 아래의 c는 0. 둘 다 내용 높이는 차이만큼.
    func testLayoutInvalidationAdjustsOffsetOnlyAboveTheAnchor() {
        let (layout, cv, source) = makeLayout(ids: ["a", "b", "c"], anchor: "b")
        XCTAssertEqual(cv.collectionViewLayout.collectionViewContentSize.height, 60 + 240 + 44)
        let above = layout.invalidationContext(forPreferredLayoutAttributes: preferred(0, height: 240, in: layout),
                                               withOriginalAttributes: layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))!)
        XCTAssertEqual(above.contentOffsetAdjustment.y, 180)
        XCTAssertEqual(above.contentSizeAdjustment.height, 180)
        XCTAssertEqual(layout.frame(of: "b")?.minY, 240, "앵커가 차이만큼 내려간다(화면에서는 오프셋이 같이 내려가 그대로)")
        let below = layout.invalidationContext(forPreferredLayoutAttributes: preferred(2, height: 144, in: layout),
                                               withOriginalAttributes: layout.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))!)
        XCTAssertEqual(below.contentOffsetAdjustment.y, 0)
        XCTAssertEqual(below.contentSizeAdjustment.height, 100)
        _ = source
    }

    /// 실측은 캐시에 남아 다시 짐작으로 돌아가지 않는다. 내용 버전이 바뀌면(스트리밍) 같은 폭의 최근 실측을 쓴다.
    func testLayoutKeepsMeasuredHeightsAcrossPreparesAndVersions() {
        let (layout, cv, source) = makeLayout(ids: ["a", "b"], anchor: nil)
        let original = layout.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))!
        XCTAssertEqual(original.frame.height, 240, "답의 짐작 높이")
        _ = layout.invalidationContext(forPreferredLayoutAttributes: preferred(1, height: 900, in: layout), withOriginalAttributes: original)
        layout.invalidateLayout()
        cv.layoutIfNeeded()
        XCTAssertEqual(layout.frame(of: "b")?.height, 900)
        source.versions["b"] = 1
        layout.invalidateLayout()
        cv.layoutIfNeeded()
        XCTAssertEqual(layout.frame(of: "b")?.height, 900, "새 버전은 아직 못 잼: 짐작(240)이 아니라 지난 실측")
    }

    // MARK: - 넓은 화면 읽기 폭

    func testItemSpanCentersAtTheReadableWidthOnlyWhenWider() {
        XCTAssertEqual(ChatListGeometry.itemSpan(boundsWidth: 390, maxWidth: nil).width, 390, "한 칸 화면은 목록 폭 전체")
        XCTAssertEqual(ChatListGeometry.itemSpan(boundsWidth: 390, maxWidth: nil).x, 0)
        XCTAssertEqual(ChatListGeometry.itemSpan(boundsWidth: 600, maxWidth: 680).width, 600, "칸이 읽기 폭보다 좁으면 그대로")
        let wide = ChatListGeometry.itemSpan(boundsWidth: 1000, maxWidth: 680)
        XCTAssertEqual(wide.x, 160)
        XCTAssertEqual(wide.width, 680)
        XCTAssertEqual(ChatListGeometry.itemSpan(boundsWidth: 821, maxWidth: 680).x, 70, "가운데 자리는 내림(반 점 없음)")
    }

    /// 넓은 화면: 행은 읽기 폭으로 가운데 놓이고, 칸 폭이 읽기 폭보다 넓은 채로 바뀌면(목록 칸 접기·분할 크기 변경)
    /// 행 폭이 같아 실측이 그대로 쓰인다(다시 짐작으로 돌아가 화면이 튀지 않는다).
    func testReadableWidthKeepsMeasurementsWhenTheColumnResizes() {
        let (layout, cv, source) = makeLayout(ids: ["a", "b"], anchor: nil, width: 1000, maxItemWidth: 680)
        let original = layout.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))!
        XCTAssertEqual(original.frame.minX, 160)
        XCTAssertEqual(original.frame.width, 680)
        XCTAssertEqual(cv.collectionViewLayout.collectionViewContentSize.width, 1000, "목록 자체는 칸 전체 폭(어디서나 끌기)")
        _ = layout.invalidationContext(forPreferredLayoutAttributes: preferred(1, height: 900, in: layout), withOriginalAttributes: original)
        cv.frame.size.width = 820
        cv.layoutIfNeeded()
        XCTAssertEqual(layout.frame(of: "b")?.minX, 70)
        XCTAssertEqual(layout.frame(of: "b")?.height, 900, "같은 행 폭의 실측")
        cv.frame.size.width = 600
        cv.layoutIfNeeded()
        XCTAssertEqual(layout.frame(of: "b")?.width, 600)
        XCTAssertEqual(layout.frame(of: "b")?.height, 240, "다른 행 폭은 아직 못 잼: 짐작")
        _ = source
    }

    // MARK: - 높이 캐시 키

    private func key(_ id: String, width: CGFloat = 390, version: Int = 0, size: String = "L") -> ChatHeightKey {
        ChatHeightKey(id: id, width: width, version: version, sizeCategory: size)
    }

    func testCacheReturnsTheExactMeasurement() {
        var cache = ChatHeightCache()
        cache.store(312, for: key("m1"))
        XCTAssertEqual(cache.height(for: key("m1")), 312)
        XCTAssertTrue(cache.isMeasured(key("m1")))
        XCTAssertNil(cache.height(for: key("m2")))
    }

    func testNewContentVersionFallsBackToTheLatestMeasurementOfTheSameRow() {
        var cache = ChatHeightCache()
        cache.store(312, for: key("m1", version: 3))
        XCTAssertEqual(cache.height(for: key("m1", version: 4)), 312, "스트리밍으로 자라는 답: 지난 실측에서 시작")
        XCTAssertFalse(cache.isMeasured(key("m1", version: 4)))
    }

    /// 행·폭·글자 크기마다 한 칸만 둔다: 스트리밍으로 버전이 수백 번 바뀌어도 캐시가 자라지 않는다.
    func testOneEntryPerRowWidthAndTextSize() {
        var cache = ChatHeightCache()
        for v in 0..<200 { cache.store(CGFloat(100 + v), for: key("m1", version: v)) }
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.height(for: key("m1", version: 199)), 299)
        XCTAssertTrue(cache.isMeasured(key("m1", version: 199)))
        XCTAssertFalse(cache.isMeasured(key("m1", version: 3)), "지난 버전은 실측으로 치지 않는다")
        cache.store(80, for: key("m1", width: 320))
        XCTAssertEqual(cache.count, 2, "폭이 다르면 다른 칸")
        XCTAssertEqual(cache.height(for: key("m1")), 299, "폭 390 칸은 그대로")
    }

    func testWidthOrTextSizeChangeNeedsAFreshMeasurement() {
        var cache = ChatHeightCache()
        cache.store(312, for: key("m1"))
        XCTAssertNil(cache.height(for: key("m1", width: 320)), "폭이 바뀌면 줄바꿈이 달라진다")
        XCTAssertNil(cache.height(for: key("m1", size: "XXL")), "글자 크기가 바뀌면 다시 잰다")
    }

    func testRetainDropsRowsThatLeftTheList() {
        var cache = ChatHeightCache()
        cache.store(100, for: key("keep"))
        cache.store(200, for: key("gone"))
        cache.retain(ids: ["keep"])
        XCTAssertEqual(cache.height(for: key("keep")), 100)
        XCTAssertNil(cache.height(for: key("gone")))
    }

    // MARK: - 도우미

    private final class Source: NSObject, ChatListLayoutSource, UICollectionViewDataSource {
        var ids: [String]
        var estimates: [String: CGFloat]
        var versions: [String: Int] = [:]
        var anchorId: String?

        init(ids: [String], estimates: [String: CGFloat], anchor: String?) {
            self.ids = ids
            self.estimates = estimates
            anchorId = anchor
        }

        func itemId(at index: Int) -> String? { index < ids.count ? ids[index] : nil }
        func contentVersion(of id: String) -> Int { versions[id] ?? 0 }
        func estimatedHeight(of id: String) -> CGFloat { estimates[id] ?? 44 }
        func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { ids.count }
        func collectionView(_ cv: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            cv.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath)
        }
    }

    private func makeLayout(ids: [String], anchor: String?, width: CGFloat = 390,
                            maxItemWidth: CGFloat? = nil) -> (ChatListLayout, UICollectionView, Source) {
        let layout = ChatListLayout()
        layout.maxItemWidth = maxItemWidth
        let source = Source(ids: ids, estimates: ["a": 60, "b": 240, "c": 44], anchor: anchor)
        layout.source = source
        let cv = UICollectionView(frame: CGRect(x: 0, y: 0, width: width, height: 600), collectionViewLayout: layout)
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "cell")
        cv.dataSource = source
        cv.reloadData()
        cv.layoutIfNeeded()
        return (layout, cv, source)
    }

    private func preferred(_ item: Int, height: CGFloat, in layout: ChatListLayout) -> UICollectionViewLayoutAttributes {
        let a = layout.layoutAttributesForItem(at: IndexPath(item: item, section: 0))!.copy() as! UICollectionViewLayoutAttributes
        a.size.height = height
        return a
    }
}
