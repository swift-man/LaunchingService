//
//  FetchDeadline.swift
//

import Foundation

/// 조회가 끝나거나 제한 시간이 지나면 돌아옵니다. 둘 중 먼저 일어난 쪽이 이깁니다.
///
/// 조회를 취소하지도, 끝나기를 기다리지도 않습니다. Firebase 의 조회는 취소에 반응하지 않고
/// 설치 등록 요청에는 `fetchTimeout` 이 적용되지 않으므로, 기다리면 느린 네트워크에서 앱의 시작
/// 화면이 그만큼 붙잡힙니다. 늦게 끝난 조회의 결과는 Remote Config 에 활성화되어 다음 조회에 쓰입니다.
struct FetchDeadline: Sendable {
  typealias Sleep = @Sendable (TimeInterval) async throws -> Void

  let timeout: TimeInterval
  let sleep: Sleep

  init(timeout: TimeInterval, sleep: @escaping Sleep = FetchDeadline.taskSleep) {
    self.timeout = timeout
    self.sleep = sleep
  }

  static let taskSleep: Sleep = { seconds in
    try await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
  }

  func wait(for operation: @escaping @Sendable () async -> Void) async {
    let gate = Gate()
    let timeout = self.timeout
    let sleep = self.sleep

    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        gate.wait(continuation)

        let timer = Task {
          // 취소된 타이머는 조회가 먼저 끝났다는 뜻입니다.
          guard (try? await sleep(timeout)) != nil else { return }
          gate.open()
        }
        Task {
          await operation()
          timer.cancel()
          gate.open()
        }
      }
    } onCancel: {
      gate.open()
    }
  }
}

/// 한 번만 열립니다. 조회, 타이머, 취소 가운데 먼저 온 쪽이 기다리던 호출을 깨웁니다.
private final class Gate: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Never>?
  private var isOpen = false

  func wait(_ continuation: CheckedContinuation<Void, Never>) {
    lock.lock()
    let alreadyOpen = isOpen
    if !alreadyOpen { self.continuation = continuation }
    lock.unlock()
    if alreadyOpen { continuation.resume() }
  }

  func open() {
    lock.lock()
    let waiting = continuation
    continuation = nil
    isOpen = true
    lock.unlock()
    waiting?.resume()
  }
}
