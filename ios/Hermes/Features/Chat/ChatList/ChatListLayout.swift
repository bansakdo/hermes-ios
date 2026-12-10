// 구현 목적: 대화 목록의 세로 쌓기 레이아웃(설계 §2 A-2, §3.1). 행 높이는 실측 캐시(키 = id + 폭 + 내용 버전 + 글자 크기)를 쓰고,
// 없으면 같은 행의 이전 실측, 그것도 없으면 역할별 짐작값을 쓴다. 셀이 실측한 높이가 다르면 그 행이 앵커(보던 행)보다 위에 있을 때만
// 차이를 같은 패스의 contentOffsetAdjustment로 상쇄한다: 위쪽 실측은 화면을 움직이지 않는다(끄는 중에도).
// 오프셋을 정하는 것은 여기가 아니라 ChatCollectionView.layoutSubviews의 보정 한 곳이다.
import UIKit

/// 순수 계산(단위 테스트): 쌓기 좌표, 맨 위·아래 위치, 범위 제한, 위쪽 실측 보정.
enum ChatListGeometry {
    /// 행 높이를 위에서부터 쌓는다: 각 행의 위끝(minY)과 전체 높이.
    static func stack(_ heights: [CGFloat]) -> (minYs: [CGFloat], total: CGFloat) {
        var y: CGFloat = 0
        var minYs: [CGFloat] = []
        minYs.reserveCapacity(heights.count)
        for h in heights {
            minYs.append(y)
            y += h
        }
        return (minYs, y)
    }

    /// 맨 위(첫 행이 내비 막대 아래에 닿는 위치).
    static func minOffset(insets: UIEdgeInsets) -> CGFloat { -insets.top }

    /// 맨 아래(마지막 행이 입력창 위에 닿는 위치). 내용이 화면보다 짧으면 맨 위.
    static func maxOffset(contentHeight: CGFloat, boundsHeight: CGFloat, insets: UIEdgeInsets) -> CGFloat {
        max(-insets.top, contentHeight - boundsHeight + insets.bottom)
    }

    /// 짧은 대화는 아래에 붙인다(예전 목록과 같다): 내용이 보이는 높이보다 짧으면 그만큼 위 인셋을 더한다.
    /// 그러면 맨 위 = 맨 아래 위치라 마지막 행이 입력창 바로 위에 있고, 끌었다 놓아도 UIKit이 같은 자리로 돌려놓는다.
    static func bottomAligned(_ insets: UIEdgeInsets, contentHeight: CGFloat, boundsHeight: CGFloat) -> UIEdgeInsets {
        let visible = boundsHeight - insets.top - insets.bottom
        guard contentHeight < visible else { return insets }
        var aligned = insets
        aligned.top += visible - contentHeight
        return aligned
    }

    /// 끝 너머(빈 바탕)로 나간 위치를 안으로 들인다.
    static func clamp(_ y: CGFloat, contentHeight: CGFloat, boundsHeight: CGFloat, insets: UIEdgeInsets) -> CGFloat {
        min(max(y, minOffset(insets: insets)),
            maxOffset(contentHeight: contentHeight, boundsHeight: boundsHeight, insets: insets))
    }

    /// 한 행의 높이가 delta만큼 바뀔 때 화면(contentOffset)을 옮길 양: 앵커보다 위에 있는 행이면 delta, 앵커 자신이나 아래면 0.
    static func offsetAdjustment(itemMinY: CGFloat, anchorMinY: CGFloat?, delta: CGFloat) -> CGFloat {
        guard let anchorMinY, itemMinY < anchorMinY else { return 0 }
        return delta
    }

    /// 행의 가로 자리: 최대 폭(넓은 화면의 읽기 폭)이 있고 목록이 더 넓으면 그 폭으로 가운데 둔다. 없거나 좁으면 목록 폭 전체.
    static func itemSpan(boundsWidth: CGFloat, maxWidth: CGFloat?) -> (x: CGFloat, width: CGFloat) {
        guard let maxWidth, boundsWidth > maxWidth else { return (0, boundsWidth) }
        return (((boundsWidth - maxWidth) / 2).rounded(.down), maxWidth)
    }

    /// 보이는 영역 위끝(visibleTop)에 걸친 첫 행의 번호. 없으면 nil.
    static func firstVisible(minYs: [CGFloat], heights: [CGFloat], visibleTop: CGFloat) -> Int? {
        minYs.indices.first { minYs[$0] + heights[$0] > visibleTop }
    }
}

/// 실측 높이 캐시의 키. 폭·내용 버전·글자 크기가 다르면 같은 행이어도 다른 높이다.
struct ChatHeightKey: Hashable {
    let id: String
    let width: CGFloat
    let version: Int
    let sizeCategory: String
}

struct ChatHeightCache {
    /// 행·폭·글자 크기마다 한 칸(가장 최근 내용 버전의 실측). 스트리밍으로 버전이 바뀌어도 칸이 늘지 않는다.
    private struct Slot: Hashable {
        let id: String
        let width: CGFloat
        let sizeCategory: String
    }

    private var slots: [Slot: (version: Int, height: CGFloat)] = [:]

    private func slot(_ key: ChatHeightKey) -> Slot { Slot(id: key.id, width: key.width, sizeCategory: key.sizeCategory) }

    mutating func store(_ height: CGFloat, for key: ChatHeightKey) {
        slots[slot(key)] = (key.version, height)
    }

    /// 같은 행·폭·글자 크기의 가장 최근 실측(내용 버전이 달라도: 스트리밍으로 자라는 답은 지난 실측에서 시작). 없으면 nil.
    func height(for key: ChatHeightKey) -> CGFloat? { slots[slot(key)]?.height }

    /// 이 내용 버전 그대로 잰 적이 있는지.
    func isMeasured(_ key: ChatHeightKey) -> Bool { slots[slot(key)]?.version == key.version }

    var count: Int { slots.count }

    /// 목록에서 빠진 행의 값을 버린다(창이 바뀌어도 캐시가 끝없이 자라지 않게).
    mutating func retain(ids: Set<String>) {
        slots = slots.filter { ids.contains($0.key.id) }
    }
}

/// 레이아웃이 행 정보를 묻는 쪽(ChatListCoordinator).
@MainActor
protocol ChatListLayoutSource: AnyObject {
    func itemId(at index: Int) -> String?
    func contentVersion(of id: String) -> Int
    func estimatedHeight(of id: String) -> CGFloat
    /// 화면을 지킬 행(앵커). nil이면 보이는 영역 위끝에 걸친 첫 행.
    var anchorId: String? { get }
}

final class ChatListLayout: UICollectionViewLayout {
    weak var source: ChatListLayoutSource?
    private(set) var cache = ChatHeightCache()
    private var ids: [String] = []
    private var indexById: [String: Int] = [:]
    private var heights: [CGFloat] = []
    private var minYs: [CGFloat] = []
    private var total: CGFloat = 0
    private var width: CGFloat = 0
    /// 행의 가로 자리(itemSpan). 실측 캐시 키의 폭은 행 폭이라, 넓은 화면에서 칸 폭이 읽기 폭보다 넓은 채로 바뀌면 다시 재지 않는다.
    private var itemX: CGFloat = 0
    private var itemWidth: CGFloat = 0
    /// 행 최대 폭(넓은 화면 오른쪽 칸의 읽기 폭). nil이면 목록 폭 전체(한 칸 화면).
    var maxItemWidth: CGFloat? {
        didSet { if oldValue != maxItemWidth { invalidateLayout() } }
    }

    private var sizeCategory: String { collectionView?.traitCollection.preferredContentSizeCategory.rawValue ?? "" }

    private func key(_ id: String) -> ChatHeightKey {
        ChatHeightKey(id: id, width: itemWidth, version: source?.contentVersion(of: id) ?? 0, sizeCategory: sizeCategory)
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        width = cv.bounds.width
        (itemX, itemWidth) = ChatListGeometry.itemSpan(boundsWidth: width, maxWidth: maxItemWidth)
        let n = cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0
        ids = (0..<n).map { source?.itemId(at: $0) ?? "" }
        indexById = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        heights = ids.map { cache.height(for: key($0)) ?? source?.estimatedHeight(of: $0) ?? 44 }
        (minYs, total) = ChatListGeometry.stack(heights)
    }

    override var collectionViewContentSize: CGSize { CGSize(width: width, height: total) }

    private func attributes(_ i: Int) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: i, section: 0))
        a.frame = CGRect(x: itemX, y: minYs[i], width: itemWidth, height: heights[i])
        return a
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !minYs.isEmpty else { return [] }
        // 위끝이 정렬돼 있으니 rect 위끝에 걸친 첫 행부터 rect 아래끝을 넘을 때까지.
        var lo = 0, hi = minYs.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if minYs[mid] + heights[mid] <= rect.minY { lo = mid + 1 } else { hi = mid }
        }
        var out: [UICollectionViewLayoutAttributes] = []
        var i = lo
        while i < minYs.count, minYs[i] < rect.maxY {
            out.append(attributes(i))
            i += 1
        }
        return out
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item < minYs.count else { return nil }
        return attributes(indexPath.item)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != width
    }

    override func shouldInvalidateLayout(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                         withOriginalAttributes original: UICollectionViewLayoutAttributes) -> Bool {
        let i = original.indexPath.item
        guard i < ids.count else { return false }
        let measured = preferred.frame.height
        if abs(measured - heights[i]) <= 0.5 {
            cache.store(measured, for: key(ids[i]))  // 짐작이 맞았어도 실측으로 남긴다
            return false
        }
        return true
    }

    override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                      withOriginalAttributes original: UICollectionViewLayoutAttributes)
        -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
        let i = original.indexPath.item
        guard i < ids.count else { return context }
        let measured = preferred.frame.height
        let delta = measured - heights[i]
        cache.store(measured, for: key(ids[i]))
        let adjustment = ChatListGeometry.offsetAdjustment(itemMinY: minYs[i], anchorMinY: anchorMinY(), delta: delta)
        context.contentSizeAdjustment = CGSize(width: 0, height: delta)
        context.contentOffsetAdjustment = CGPoint(x: 0, y: adjustment)
        // 다음 prepare까지 기다리지 않고 바로 반영한다(같은 패스에서 다른 행이 또 실측될 수 있다).
        heights[i] = measured
        (minYs, total) = ChatListGeometry.stack(heights)
        return context
    }

    /// 앵커 행의 위끝. 앵커를 모르면 보이는 영역 위끝에 걸친 첫 행.
    private func anchorMinY() -> CGFloat? {
        if let id = source?.anchorId, let i = indexById[id] { return minYs[i] }
        guard let cv = collectionView else { return nil }
        let top = cv.contentOffset.y + cv.adjustedContentInset.top
        return ChatListGeometry.firstVisible(minYs: minYs, heights: heights, visibleTop: top).map { minYs[$0] }
    }

    /// 행의 지금 프레임(레이아웃 좌표). 없으면 nil.
    func frame(of id: String) -> CGRect? {
        guard let i = indexById[id] else { return nil }
        return CGRect(x: itemX, y: minYs[i], width: itemWidth, height: heights[i])
    }

    /// 지금 쌓인 행 id 순서(prepare 기준).
    var orderedIds: [String] { ids }

    func pruneCache(keeping ids: Set<String>) { cache.retain(ids: ids) }
}
