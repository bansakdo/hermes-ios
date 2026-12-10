// 구현 목적: 대화 목록 스크롤 뷰. 저절로 오프셋을 쓰는 곳은 layoutSubviews 끝의 보정 한 곳뿐이다(설계 §3.4).
// 보정 값은 Coordinator가 정하고(따라가기면 맨 아래, 사용자가 둔 자리면 앵커 복원, 언제나 끝 너머 금지), 여기서는 쓰기만 한다.
// 쓰는 동안 isAdjusting이라 scrollViewDidScroll이 그 변화를 사용자 스크롤로 보지 않는다. 쓴 뒤 같은 패스에서 셀을 다시 배치해
// 새 위치에 셀이 없는 프레임(빈 화면)이 그려지지 않게 한다. 보정은 레이아웃을 무효화하지 않으므로 되풀이되지 않는다.
import SwiftUI
import UIKit

final class ChatCollectionView: UICollectionView {
    /// 보정이 오프셋·인셋을 쓰는 중.
    private(set) var isAdjusting = false
    /// 스냅숏을 적용하는 중(UIKit이 옮긴 오프셋으로 앵커를 다시 재지 않는다).
    var isApplying = false
    /// 보정할 인셋과 오프셋을 돌려준다(Coordinator). 오프셋 nil이면 그대로 둔다.
    var correction: ((ChatCollectionView) -> (insets: UIEdgeInsets, offset: CGFloat?))?
    /// 보정이 끝난 뒤(앵커 기록·버튼 판단).
    var didCorrect: ((ChatCollectionView) -> Void)?
    /// 창에 붙었거나 떨어졌다(떨어지면 스크롤 애니메이션의 끝 알림이 오지 않는다).
    var windowChanged: ((ChatCollectionView) -> Void)?
    #if DEBUG
    private var correctionTimes: [CFTimeInterval] = []
    private var lastWarning: CFTimeInterval = 0
    #endif

    /// 접기·펼치기처럼 일부러 애니메이션하는 스냅숏 적용 중(그때만 셀 크기 변화를 애니메이션한다).
    var allowsAnimatedLayout = false

    override func layoutSubviews() {
        layoutCells()
        guard !isAdjusting, let correction else { return }
        // 새 위치에서 셀이 실측되며 높이가 또 바뀔 수 있어 몇 번까지 되풀이한다(대개 0~1번).
        for _ in 0..<3 {
            let (insets, offset) = correction(self)
            var changed = false
            if contentInset != insets {
                adjust {
                    contentInset = insets
                    verticalScrollIndicatorInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
                }
                changed = true
            }
            if let offset, abs(offset - contentOffset.y) > 0.5 {
                adjust { contentOffset.y = offset }
                countCorrection()
                changed = true
            }
            guard changed else { break }
            layoutCells()
        }
        didCorrect?(self)
    }

    /// 셀 배치. UIKit은 셀 실측 크기 변화(self-sizing)를 0.44초 애니메이션 안에서 반영하는데, 보정은 오프셋을 바로 옮기므로
    /// 셀만 미끄러지며 화면이 어긋나고 스트리밍 동안 애니메이션이 끊이지 않는다: 일부러 애니메이션할 때가 아니면 끈다.
    private func layoutCells() {
        if allowsAnimatedLayout { super.layoutSubviews() } else { UIView.performWithoutAnimation { super.layoutSubviews() } }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowChanged?(self)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    func adjust(_ body: () -> Void) {
        let was = isAdjusting
        isAdjusting = true
        body()
        isAdjusting = was
    }

    /// DEBUG: 초당 보정이 60번을 넘으면(루프 의심) 알린다.
    private func countCorrection() {
        #if DEBUG
        let now = CACurrentMediaTime()
        correctionTimes.append(now)
        correctionTimes.removeAll { now - $0 > 1 }
        if correctionTimes.count > 60, now - lastWarning > 1 {
            lastWarning = now
            NSLog("%@", "[DEBUG-list] corrections/s=\(correctionTimes.count) offset=\(contentOffset.y) content=\(contentSize.height)")
        }
        #endif
    }
}

/// 행 하나를 담는 셀. SwiftUI 행을 UIHostingConfiguration으로 그리고, 실측 높이를 레이아웃에 알린다.
final class ChatHostingCell: UICollectionViewCell {
    override init(frame: CGRect) {
        super.init(frame: frame)
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false
        backgroundConfiguration = .clear()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// 셀 안에는 안전 영역이 없다. 목록이 내비 막대·홈 표시 밑까지 깔려 있어(contentInsetAdjustmentBehavior = .never) 그 밑을 지나는
    /// 셀은 겹친 만큼 안전 영역을 받는데, 호스팅 뷰는 실측 높이에 그만큼을 더한다(`.ignoresSafeArea()`로도 막지 못한다)(다시 쓰는 셀은
    /// 지난 자리의 값까지 들고 온다). 그러면 같은 행이 자리에 따라 다른 높이로 재어져, 앞 페이지가 붙을 때 보던 행이 밀린다.
    override var safeAreaInsets: UIEdgeInsets { .zero }

    /// 행 뷰를 셀에 그린다. 가로 16·세로 5 여백(LazyVStack(spacing: 10) 재현), 바탕 투명.
    func host(_ content: AnyView, environment: ChatRowEnvironment?, id: String) {
        contentConfiguration = UIHostingConfiguration {
            // 셀을 다른 행에 다시 쓸 때 카드의 펼침 같은 SwiftUI 상태가 따라가지 않게 행 id를 정체성으로 둔다.
            Group {
                if let environment { content.modifier(environment) } else { content }
            }
            .id(id)
        }
        .margins(.horizontal, 16)
        .margins(.vertical, 5)
        .background(.clear)
    }

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let fitted = attributes.copy() as! UICollectionViewLayoutAttributes
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: attributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        fitted.size.height = ceil(size.height)
        return fitted
    }
}
