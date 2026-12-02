import SwiftUI
import UIKit

// Transient interaction state for the Shade surface. Ports the prototype's
// component logic: feed paging, photo paging, the Shade pull-to-judge gesture,
// the list pull-down, the dossier throw-to-close, and the toast/burst/coach-mark
// choreography. Pure UI state — persistence is delegated to `persist`.

enum DragMode { case cars, photos, shade, list }

enum ReviewSwipeIntent { case undecided, vertical, horizontal }

enum ReviewSwipeStage: Equatable { case resting, preview, primary, strong }

struct ReviewDragOutcome {
  let direction: String
  let maximumStage: ReviewSwipeStage
  let action: FeedbackAction?
  let duration: TimeInterval
}

enum ReviewCoachStage: Equatable {
  case new
  case primaryLearned
  case mastered
}

struct ToastState: Equatable {
  let action: FeedbackAction
  let id: Int
}

@MainActor
final class ShadeController: ObservableObject {
  // Paging
  @Published var idx = 0
  @Published var photoIndex: [String: Int] = [:]

  // Live drag
  @Published var dragging = false
  @Published var mode: DragMode?
  @Published var translation: CGSize = .zero
  @Published var shade: CGFloat = 0          // 0…1 Shade pull amount
  @Published var shadeAction: FeedbackAction?
  @Published var listPull: CGFloat = 0       // 0…1 list pull amount

  // Overlays
  @Published var dossierOpen = false
  @Published var dThrow: CGSize = .zero      // live dossier drag offset
  @Published var dDragging = false
  @Published var dFly: CGSize?               // dossier exit vector
  @Published var dFlyRotation: Double = 0
  @Published var listOpen = false
  @Published var listFilter: ListFilter = .all
  @Published var listSort: ListSort = .rank
  @Published var listSearch = ""
  @Published var listSource = "all"
  @Published var listIncludeHidden = false

  // Ephemerals
  @Published var toast: ToastState?
  @Published var burst = 0
  @Published var showHint = true
  @Published var coachStage: ReviewCoachStage = .new
  @Published var coachOffset: CGFloat = 0
  @Published var note = ""

  // Scrolling dossier review
  @Published var reviewOffset: CGFloat = 0
  @Published var reviewRawOffset: CGFloat = 0
  @Published var reviewIntent: ReviewSwipeIntent = .undecided
  @Published var reviewStage: ReviewSwipeStage = .resting
  @Published var reviewAction: FeedbackAction?
  @Published var completionOpen = false
  @Published var galleryOpen = false
  @Published var galleryIndex = 0
  @Published var gesturesHelpOpen = false
  @Published var tweaksOpen = false
  @Published var scrollResetID = 0

  // Config (design defaults)
  var commitThreshold: CGFloat = 0.6
  var celebrate = true
  var trayLabels = true
  private(set) var tuningProfile = InteractionTuningProfile.balanced

  /// Persist a judgement for the current car. Set by the host view.
  var persist: ((FeedbackAction) -> Void)?
  /// Records gesture learning separately from menu and accessibility actions.
  var onSwipeCompleted: ((FeedbackAction) -> Void)?
  var onReviewDragEnded: ((ReviewDragOutcome) -> Void)?
  var onGalleryOpened: ((Int, Int) -> Void)?
  var onCoachInteraction: (() -> Void)?
  var carCount = 0

  private var toastWork: DispatchWorkItem?
  private var advanceWork: DispatchWorkItem?
  private var coachTask: Task<Void, Never>?
  private var flyWork: DispatchWorkItem?
  private var dossierTapWork: DispatchWorkItem?
  private var lastTap: Date = .distantPast
  private var lastDossierTap: Date = .distantPast
  private var dossierBodyThrowing = false
  private var reviewOrder: [String] = []
  private var reviewedKeys: Set<String> = []
  private var crossedPrimary = false
  private var crossedStrong = false
  private var reviewDragStartedAt: Date?
  private var maximumReviewStage: ReviewSwipeStage = .resting

  let trayActions: [FeedbackAction] = [.hide, .avoid, .like, .star]

  // MARK: lifecycle

  func configureCoach(stage: ReviewCoachStage, reduceMotion: Bool) {
    coachTask?.cancel()
    coachStage = stage
    coachOffset = 0
    showHint = true

    guard ReviewCoachPolicy.shouldGhost(stage: coachStage, reduceMotion: reduceMotion, sessionInteracted: false),
          !AppEnv.isUITesting else { return }

    coachTask = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(1.5))
        guard let self, self.showHint else { return }
        withAnimation(.easeInOut(duration: 0.34)) { self.coachOffset = 44 }
        try await Task.sleep(for: .seconds(0.5))
        guard self.showHint else { return }
        withAnimation(.easeInOut(duration: 0.3)) { self.coachOffset = 0 }
        try await Task.sleep(for: .seconds(0.28))
        guard self.showHint else { return }
        withAnimation(.easeInOut(duration: 0.34)) { self.coachOffset = -44 }
        try await Task.sleep(for: .seconds(0.5))
        guard self.showHint else { return }
        withAnimation(.easeInOut(duration: 0.3)) { self.coachOffset = 0 }
      } catch {
        return
      }
    }
  }

  func updateCoachStage(_ stage: ReviewCoachStage) { coachStage = stage }

  func configureTuning(_ profile: InteractionTuningProfile) {
    tuningProfile = profile.normalized()
  }

  func updateReduceMotion(_ reduceMotion: Bool) {
    guard reduceMotion else { return }
    coachTask?.cancel()
    coachOffset = 0
  }

  func noteCoachInteraction() {
    guard showHint || coachOffset != 0 else { return }
    if tuningProfile.coaching == .alwaysExplain {
      onCoachInteraction?()
      return
    }
    coachTask?.cancel()
    coachOffset = 0
    showHint = false
    onCoachInteraction?()
  }

  func endCoachSession() {
    coachTask?.cancel()
    coachOffset = 0
  }

  func photo(for key: String) -> Int { photoIndex[key] ?? 0 }

  // MARK: scrolling review session

  func configureReview(keys: [String], reviewed: Set<String>) {
    let currentKey = reviewOrder.indices.contains(idx) ? reviewOrder[idx] : nil
    reviewOrder = keys
    reviewedKeys.formUnion(reviewed)
    carCount = keys.count

    if let currentKey, let preserved = keys.firstIndex(of: currentKey) {
      idx = preserved
    } else if let next = keys.indices.first(where: { !reviewedKeys.contains(keys[$0]) }) {
      idx = next
    } else {
      idx = min(idx, max(keys.count - 1, 0))
      completionOpen = !keys.isEmpty
    }

    // A refresh can bring new picks in after completion; don't leave them
    // stuck behind the completion screen.
    if completionOpen, let next = keys.indices.first(where: { !reviewedKeys.contains(keys[$0]) }) {
      completionOpen = false
      idx = next
    }
  }

  func reviewDragChanged(_ value: DragGesture.Value, width: CGFloat) {
    guard !listOpen, !galleryOpen, !completionOpen else { return }
    noteCoachInteraction()
    let dx = value.translation.width
    let dy = value.translation.height

    if reviewIntent == .undecided, max(abs(dx), abs(dy)) >= 12 {
      if abs(dx) > abs(dy) * 1.35 {
        reviewIntent = .horizontal
      } else if abs(dy) > abs(dx) * 1.15 {
        reviewIntent = .vertical
      }
    }

    guard reviewIntent == .horizontal else { return }
    if reviewDragStartedAt == nil { reviewDragStartedAt = Date() }
    reviewRawOffset = dx
    let primary = ReviewSwipeDecision.primaryDistance(for: width, profile: tuningProfile)
    reviewOffset = ReviewSwipeDecision.displayOffset(for: dx, primary: primary, profile: tuningProfile)
    updateReviewStage(width: width)
  }

  func reviewDragEnded(_ value: DragGesture.Value, width: CGFloat, reduceMotion: Bool) {
    guard reviewIntent == .horizontal else {
      resetReviewDrag(animated: false)
      return
    }

    let action = ReviewSwipeDecision.action(
      translation: reviewRawOffset,
      predicted: value.predictedEndTranslation.width,
      velocity: value.velocity.width,
      width: width,
      profile: tuningProfile
    )
    let outcome = ReviewDragOutcome(
      direction: reviewRawOffset < 0 ? "left" : "right",
      maximumStage: maximumReviewStage,
      action: action,
      duration: Date().timeIntervalSince(reviewDragStartedAt ?? Date())
    )
    onReviewDragEnded?(outcome)
    guard let action else {
      resetReviewDrag(animated: true)
      return
    }

    onSwipeCompleted?(action)
    InteractionHaptics.fire(.committed(strong: action == .star || action == .avoid), style: tuningProfile.haptics)
    let direction: CGFloat = reviewRawOffset < 0 ? -1 : 1
    let animation = reduceMotion ? Animation.easeOut(duration: 0.14) : .timingCurve(0.2, 0.9, 0.24, 1, duration: 0.28)
    withAnimation(animation) { reviewOffset = direction * (width + 80) }
    doAction(action, advance: true)
  }

  private func updateReviewStage(width: CGFloat) {
    let distance = abs(reviewRawOffset)
    let primary = ReviewSwipeDecision.primaryDistance(for: width, profile: tuningProfile)
    let strong = ReviewSwipeDecision.strongDistance(for: width, profile: tuningProfile)
    let stage: ReviewSwipeStage = distance >= strong ? .strong : (distance >= primary ? .primary : .preview)
    reviewStage = stage
    if reviewStageRank(stage) > reviewStageRank(maximumReviewStage) { maximumReviewStage = stage }
    reviewAction = ReviewSwipeDecision.previewAction(offset: reviewRawOffset, strong: stage == .strong)

    if distance >= primary, !crossedPrimary {
      InteractionHaptics.fire(.primaryGate, style: tuningProfile.haptics)
      crossedPrimary = true
    } else if distance < primary {
      crossedPrimary = false
    }
    if distance >= strong, !crossedStrong {
      InteractionHaptics.fire(.strongGate, style: tuningProfile.haptics)
      crossedStrong = true
    } else if distance < strong {
      crossedStrong = false
    }
  }

  func openGallery(at index: Int? = nil) {
    let remembered = currentCarInfo?().map { photo(for: $0.key) } ?? 0
    galleryIndex = max(index ?? remembered, 0)
    galleryOpen = true
    onGalleryOpened?(currentCarInfo?()?.count ?? 0, galleryIndex)
    noteCoachInteraction()
  }

  func closeGallery() { galleryOpen = false }

  func selectGalleryPhoto(_ index: Int, for key: String, count: Int) {
    let upperBound = max(count - 1, 0)
    photoIndex[key] = clamp(index, 0, upperBound)
  }

  func reviewAgain() {
    completionOpen = false
    if !reviewOrder.isEmpty { idx = 0 }
    scrollResetID += 1
  }

  private func advanceToNextUnreviewed() {
    guard !reviewOrder.isEmpty else { return }
    let trailing = idx + 1 < reviewOrder.count ? Array((idx + 1)..<reviewOrder.count) : []
    let leading = idx > 0 ? Array(0..<idx) : []
    if let next = (trailing + leading).first(where: { !reviewedKeys.contains(reviewOrder[$0]) }) {
      withAnimation(.reviewTransition) { idx = next }
      scrollResetID += 1
      resetReviewDrag(animated: false)
    } else {
      resetReviewDrag(animated: false)
      withAnimation(.reviewTransition) { completionOpen = true }
    }
  }

  private func resetReviewDrag(animated: Bool) {
    let reset = {
      self.reviewOffset = 0
      self.reviewRawOffset = 0
      self.reviewIntent = .undecided
      self.reviewStage = .resting
      self.reviewAction = nil
      self.crossedPrimary = false
      self.crossedStrong = false
      self.reviewDragStartedAt = nil
      self.maximumReviewStage = .resting
    }
    if animated { withAnimation(.spring(response: 0.3, dampingFraction: 0.84), reset) }
    else { reset() }
  }

  private func reviewStageRank(_ stage: ReviewSwipeStage) -> Int {
    switch stage {
    case .resting: 0
    case .preview: 1
    case .primary: 2
    case .strong: 3
    }
  }

  // MARK: feed drag

  func dragChanged(_ value: DragGesture.Value, geo: FeedGeometry) {
    guard !dossierOpen, !listOpen else { return }
    let dx = value.translation.width
    let dy = value.translation.height
    translation = value.translation
    if !dragging { dragging = true }

    if mode == nil, abs(dx) > 6 || abs(dy) > 6 {
      mode = resolveMode(start: value.startLocation, dx: dx, dy: dy, geo: geo)
    }

    switch mode {
    case .shade:
      shade = clamp(dy / 170, 0, 1)
      let col = Int(clamp(value.location.x / (geo.width / 4), 0, 3))
      shadeAction = trayActions[col]
    case .list:
      listPull = clamp(dy / 180, 0, 1)
    default:
      break
    }
  }

  func dragEnded(_ value: DragGesture.Value, geo: FeedGeometry) {
    guard !dossierOpen, !listOpen else { return }
    defer { resetDrag() }
    guard mode != nil else { return }   // taps are handled by the spatial-tap gesture
    let dx = value.translation.width
    let dy = value.translation.height
    let vx = value.velocity.width
    let vy = value.velocity.height

    switch mode {
    case .cars:
      if dy < -90 || vy < -650 { pageCar(+1) }
      else if dy > 90 || vy > 650 { pageCar(-1) }
    case .photos:
      if dx < -55 || vx < -500 { pagePhoto(+1) }
      else if dx > 55 || vx > 500 { pagePhoto(-1) }
    case .shade:
      if shade >= commitThreshold, let action = shadeAction {
        doAction(action, advance: true)
      }
    case .list:
      if listPull >= 0.4 || vy > 600 { openList() }
    case nil:
      break
    }
  }

  private func resolveMode(start: CGPoint, dx: CGFloat, dy: CGFloat, geo: FeedGeometry) -> DragMode {
    let horizontal = abs(dx) > abs(dy)
    let y = start.y
    if y < geo.listEdge {
      return dy > 0 ? .list : .cars
    }
    if y < geo.photoTop {                       // chrome band
      return dy > 0 ? .shade : .cars
    }
    if y < geo.photoBottom {                     // on the photo
      if horizontal { return .photos }
      if dy > 0, y < geo.shadeBottom { return .shade }
      return .cars
    }
    return .cars                                  // info sheet
  }

  private func resetDrag() {
    dragging = false
    mode = nil
    translation = .zero
    withAnimation(.easeOut(duration: 0.18)) {
      shade = 0
      listPull = 0
    }
    shadeAction = nil
  }

  // MARK: paging

  private func pageCar(_ delta: Int) {
    let next = idx + delta
    guard next >= 0, next < carCount else { return }   // clamp; rubber-band already signalled ends
    withAnimation(.feedSpring) { idx = next }
  }

  /// Wrapping advance used after a judgement so the daily loop continues at the end.
  func advanceWrapping() {
    guard carCount > 0 else { return }
    withAnimation(.feedSpring) { idx = (idx + 1) % carCount }
  }

  func jump(to index: Int) {
    withAnimation(.feedSpring) {
      idx = index
      listOpen = false
      completionOpen = false
    }
    scrollResetID += 1
  }

  private func pagePhoto(_ delta: Int) {
    setPhoto(delta)
  }

  /// Host injects current car identity so paging/taps can resolve photos.
  var currentCarInfo: (() -> (key: String, count: Int)?)?

  func setPhoto(_ delta: Int) {
    guard let info = currentCarInfo?() else { return }
    let next = clamp(CGFloat((photoIndex[info.key] ?? 0) + delta), 0, CGFloat(info.count - 1))
    withAnimation(.photoSpring) { photoIndex[info.key] = Int(next) }
  }

  // MARK: taps (driven by a spatial-tap gesture on the feed)

  func feedTap(at point: CGPoint, geo: FeedGeometry) {
    guard !dossierOpen, !listOpen else { return }
    // Ignore taps that land on the chrome buttons row.
    if point.y < geo.photoTop { return }
    let now = Date()
    if now.timeIntervalSince(lastTap) < 0.3 {
      lastTap = .distantPast
      dossierTapWork?.cancel()
      doAction(.like, advance: false)
      return
    }
    lastTap = now
    let third = geo.width / 3
    if point.x < third { setPhoto(-1); return }
    if point.x > geo.width - third { setPhoto(+1); return }

    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if Date().timeIntervalSince(self.lastTap) >= 0.28 { self.openDossier() }
    }
    dossierTapWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.29, execute: work)
  }

  // MARK: judging

  func doAction(_ action: FeedbackAction, advance: Bool) {
    if let key = currentCarInfo?()?.key { reviewedKeys.insert(key) }
    persist?(action)
    noteCoachInteraction()
    let id = (toast?.id ?? 0) + 1
    withAnimation(.spring(duration: 0.3)) { toast = ToastState(action: action, id: id) }
    if celebrate, action == .like || action == .star { burst += 1 }

    toastWork?.cancel()
    let tw = DispatchWorkItem { [weak self] in
      withAnimation(.easeOut(duration: 0.3)) { self?.toast = nil }
    }
    toastWork = tw
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: tw)

    if advance {
      advanceWork?.cancel()
      let aw = DispatchWorkItem { [weak self] in self?.advanceToNextUnreviewed() }
      advanceWork = aw
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: aw)
    }
  }

  // MARK: dossier

  func openDossier() {
    dossierTapWork?.cancel()
    dFly = nil
    dFlyRotation = 0
    dThrow = .zero
    dDragging = false
    dossierBodyThrowing = false
    noteCoachInteraction()
    withAnimation(.spring(duration: 0.3)) { dossierOpen = true }
  }

  func closeDossier() {
    flyWork?.cancel()
    withAnimation(.spring(duration: 0.28)) {
      dossierOpen = false
      dFly = nil
      dFlyRotation = 0
      dThrow = .zero
      dDragging = false
      dossierBodyThrowing = false
    }
  }

  func dossierDragChanged(_ value: DragGesture.Value) {
    dDragging = true
    dThrow = value.translation
  }

  func dossierDragEnded(_ value: DragGesture.Value) {
    dDragging = false
    let intent = dossierThrowIntent(value)
    if intent.shouldClose {
      throwClose(ux: intent.ux, uy: intent.uy, dx: intent.dx)
    } else {
      withAnimation(.spring(duration: 0.3)) { dThrow = .zero }
    }
  }

  func dossierBodyDragChanged(_ value: DragGesture.Value) {
    if !dossierBodyThrowing {
      guard dossierBodyThrowIntent(value).isCandidate else {
        dDragging = false
        dThrow = .zero
        return
      }
      dossierBodyThrowing = true
    }
    dossierDragChanged(value)
  }

  func dossierBodyDragEnded(_ value: DragGesture.Value) {
    guard dossierBodyThrowing else {
      dDragging = false
      withAnimation(.spring(duration: 0.24)) { dThrow = .zero }
      return
    }
    dossierBodyThrowing = false
    dDragging = false
    let intent = dossierBodyThrowIntent(value)
    if intent.shouldClose {
      throwClose(ux: intent.ux, uy: intent.uy, dx: intent.dx)
    } else {
      withAnimation(.spring(duration: 0.3)) { dThrow = .zero }
    }
  }

  func dossierBodyTap() {
    let now = Date()
    if now.timeIntervalSince(lastDossierTap) < 0.32 {
      lastDossierTap = .distantPast
      throwClose(ux: 0, uy: -1, dx: 0)
    } else {
      lastDossierTap = now
    }
  }

  func throwClose(ux: CGFloat, uy: CGFloat, dx: CGFloat) {
    var nx = ux, ny = uy
    if abs(ny) > 0.9, abs(nx) < 0.25 {            // near-vertical → bias to a diagonal corner
      nx = dx >= 0 ? 0.5 : -0.5
      ny = ny < 0 ? -0.88 : 0.88
      let m = hypot(nx, ny); nx /= m; ny /= m
    }
    let target = CGSize(width: nx * 640, height: ny * 860)
    let rot = Double(nx) * 20 * (ny < 0 ? 1 : -1)
    withAnimation(.timingCurve(0.4, 0, 0.6, 1, duration: 0.3)) {
      dFly = target
      dFlyRotation = rot
      dThrow = .zero
    }
    flyWork?.cancel()
    let fw = DispatchWorkItem { [weak self] in
      self?.dossierOpen = false
      self?.dFly = nil
      self?.dFlyRotation = 0
      self?.dossierBodyThrowing = false
    }
    flyWork = fw
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: fw)
  }

  private func dossierThrowIntent(_ value: DragGesture.Value) -> (shouldClose: Bool, ux: CGFloat, uy: CGFloat, dx: CGFloat) {
    let translation = value.translation
    let predicted = value.predictedEndTranslation
    let velocity = value.velocity
    let dist = hypot(translation.width, translation.height)
    let predictedDist = hypot(predicted.width, predicted.height)
    let speed = hypot(velocity.width, velocity.height)
    let shouldClose = dist > 110 || predictedDist > 185 || speed > 720

    let direction: CGSize
    if predictedDist > max(dist + 28, 48) {
      direction = predicted
    } else if dist > 10 {
      direction = translation
    } else {
      direction = velocity
    }

    let directionDist = max(hypot(direction.width, direction.height), 1)
    return (
      shouldClose: shouldClose,
      ux: direction.width / directionDist,
      uy: direction.height / directionDist,
      dx: direction.width
    )
  }

  private func dossierBodyThrowIntent(_ value: DragGesture.Value) -> (isCandidate: Bool, shouldClose: Bool, ux: CGFloat, uy: CGFloat, dx: CGFloat) {
    let translation = value.translation
    let predicted = value.predictedEndTranslation
    let velocity = value.velocity
    let dist = hypot(translation.width, translation.height)
    let predictedDist = hypot(predicted.width, predicted.height)
    let speed = hypot(velocity.width, velocity.height)

    let direction: CGSize
    if predictedDist > max(dist + 48, 140) {
      direction = predicted
    } else if dist > 1 {
      direction = translation
    } else {
      direction = velocity
    }

    let horizontal = abs(direction.width)
    let upward = -direction.height
    let actualHorizontal = abs(translation.width)
    let actualUpward = -translation.height
    let diagonalEnough = upward > horizontal * 0.28 && horizontal > upward * 0.85
    let committedAngle = horizontal >= 86 && upward >= 42 && actualHorizontal >= 48 && actualUpward >= 20
    let fastDiagonal = speed > 900 && abs(velocity.width) >= 520 && velocity.height < -420
    let isCandidate = diagonalEnough && (committedAngle || fastDiagonal)
    let shouldClose = isCandidate && (dist > 142 || predictedDist > 240 || fastDiagonal)

    let directionDist = max(hypot(direction.width, direction.height), 1)
    return (
      isCandidate: isCandidate,
      shouldClose: shouldClose,
      ux: direction.width / directionDist,
      uy: direction.height / directionDist,
      dx: direction.width
    )
  }

  // MARK: list

  func openList() {
    noteCoachInteraction()
    withAnimation(.overlaySpring) {
      listOpen = true
      listPull = 0
    }
  }

  func closeList() {
    withAnimation(.overlaySpring) { listOpen = false }
  }
}

// MARK: - Geometry + helpers

struct FeedGeometry {
  let size: CGSize
  let safeTop: CGFloat
  let safeBottom: CGFloat
  var width: CGFloat { size.width }
  var height: CGFloat { size.height }

  let chromeHeight: CGFloat = 50
  var photoHeight: CGFloat { clamp(size.height * 0.31, 238, 310) }

  var photoTop: CGFloat { safeTop + chromeHeight }
  var photoBottom: CGFloat { photoTop + photoHeight }
  var listEdge: CGFloat { safeTop + 14 }
  var shadeBottom: CGFloat { photoTop + photoHeight * 0.5 }
}

func clamp<T: Comparable>(_ v: T, _ lo: T, _ hi: T) -> T { min(hi, max(lo, v)) }

enum ReviewSwipeDecision {
  static func primaryDistance(
    for width: CGFloat,
    profile: InteractionTuningProfile = .balanced
  ) -> CGFloat {
    if profile.preset == .balanced { return clamp(width * 0.32, 118, 160) }
    return clamp(width * profile.primaryCommitFraction, 96, 170)
  }

  static func strongDistance(
    for width: CGFloat,
    profile: InteractionTuningProfile = .balanced
  ) -> CGFloat {
    if profile.preset == .balanced { return clamp(width * 0.72, 270, 340) }
    return clamp(width * profile.strongCommitFraction, 210, 380)
  }

  static func displayOffset(
    for raw: CGFloat,
    primary: CGFloat,
    profile: InteractionTuningProfile = .balanced
  ) -> CGFloat {
    let distance = abs(raw)
    guard distance > primary else { return raw }
    let resistanceFactor: CGFloat = switch profile.preset {
    case .quick: 0.82
    case .balanced: 0.72
    case .deliberate: 0.62
    case .custom: clamp(0.82 - CGFloat((profile.strongCommitFraction - 0.64) / 0.16) * 0.2, 0.62, 0.82)
    }
    let resisted = primary + (distance - primary) * resistanceFactor
    return raw < 0 ? -resisted : resisted
  }

  static func previewAction(offset: CGFloat, strong: Bool) -> FeedbackAction? {
    guard abs(offset) > 1 else { return nil }
    if offset > 0 { return strong ? .star : .like }
    return strong ? .avoid : .hide
  }

  static func action(
    translation: CGFloat,
    predicted: CGFloat,
    velocity: CGFloat,
    width: CGFloat,
    profile: InteractionTuningProfile = .balanced
  ) -> FeedbackAction? {
    let distance = abs(translation)
    let primary = primaryDistance(for: width, profile: profile)
    let strong = strongDistance(for: width, profile: profile)
    if distance >= strong { return translation > 0 ? .star : .avoid }

    let predictedPrimary = abs(predicted) >= primary && abs(translation) >= width * 0.18 && abs(velocity) >= 700
    if distance >= primary || predictedPrimary { return translation > 0 ? .like : .hide }
    return nil
  }
}

enum ReviewCoachPolicy {
  static func shouldGhost(stage: ReviewCoachStage, reduceMotion: Bool, sessionInteracted: Bool) -> Bool {
    stage == .new && !reduceMotion && !sessionInteracted
  }

  static func prompt(
    for action: FeedbackAction,
    reviewStage: ReviewSwipeStage,
    coachStage: ReviewCoachStage
  ) -> String? {
    if reviewStage == .strong { return "Release to commit" }
    guard reviewStage == .primary, coachStage != .mastered else { return nil }
    switch action {
    case .like: return "Keep going for Love it"
    case .hide: return "Keep going for Never again"
    case .star, .avoid: return nil
    }
  }
}

enum GalleryDismissDecision {
  static func distance(
    for height: CGFloat,
    profile: InteractionTuningProfile = .balanced
  ) -> CGFloat {
    if profile.preset == .balanced { return clamp(height * 0.13, 96, 132) }
    return clamp(height * profile.galleryDismissFraction, 72, 150)
  }

  static func displayOffset(
    for translation: CGSize,
    height: CGFloat = 844,
    profile: InteractionTuningProfile = .balanced
  ) -> CGFloat {
    guard isVerticallyDominant(translation) else { return 0 }
    let limit = min(height * 0.28, 240)
    return clamp(translation.height * 0.52, -limit, limit)
  }

  static func progress(offset: CGFloat, height: CGFloat) -> CGFloat {
    let revealDistance = max(min(height * 0.28, 240), 1)
    return clamp(abs(offset) / revealDistance, 0, 1)
  }

  static func shouldDismiss(
    translation: CGSize,
    predictedEndTranslation: CGSize,
    height: CGFloat,
    profile: InteractionTuningProfile = .balanced
  ) -> Bool {
    let actualY = abs(translation.height)
    guard actualY >= 44, isVerticallyDominant(translation) else { return false }

    let threshold = distance(for: height, profile: profile)
    if actualY >= threshold { return true }

    return isVerticallyDominant(predictedEndTranslation)
      && abs(predictedEndTranslation.height) >= threshold * 1.8
  }

  private static func isVerticallyDominant(_ translation: CGSize) -> Bool {
    abs(translation.height) > max(abs(translation.width) * 1.25, 20)
  }
}

extension Animation {
  static let feedSpring = Animation.timingCurve(0.2, 0.9, 0.24, 1, duration: 0.52)
  static let photoSpring = Animation.timingCurve(0.2, 0.9, 0.24, 1, duration: 0.42)
  static let overlaySpring = Animation.timingCurve(0.2, 0.85, 0.22, 1, duration: 0.42)
  static let reviewTransition = Animation.timingCurve(0.2, 0.9, 0.24, 1, duration: 0.34)
  static let galleryTransition = Animation.timingCurve(0.2, 0.86, 0.22, 1, duration: 0.34)
}
