//
//  FetchDeadlineTests.swift
//

import Foundation
import Testing
@testable import LaunchingService

// 신호를 기다리는 테스트는 회귀가 생기면 끝나지 않으므로 제한 시간으로 실패하게 합니다.
@Suite("FetchDeadline", .timeLimit(.minutes(1)))
struct FetchDeadlineTests {
  private static let forceUpdate = [
    "forceUpdateAppVersionKey": "2.0.0",
    "forceUpdateAlertTitleKey": "Update",
    "forceUpdateAlertMessageKey": "Please update",
    "forceUpdateAlertDoneLinkURLKey": "https://example.com/update"
  ]

  @Test func defaultTimeoutIsSevenSeconds() {
    #expect(LaunchingService.defaultFetchTimeout == 7)
  }

  /// 연결은 됐지만 응답이 오지 않는 네트워크: 조회가 끝나지 않아도 활성값으로 판단합니다.
  @Test func returnsActiveValuesWhenTheFetchNeverFinishes() async throws {
    let client = StalledRemoteConfigClient(strings: Self.forceUpdate)
    defer { client.release() }
    let service = LaunchingService(
      remoteConfigClient: client,
      appVersionProvider: FixedReleaseVersion(version: "1.0.0"),
      // 조회가 시작된 뒤에 제한 시간이 지나게 해 두 작업의 순서를 고정합니다.
      deadline: FetchDeadline(timeout: 7, sleep: { _ in await client.started.wait() })
    )

    let status = try await service.fetchAppUpdateStatus()

    guard case .forcedUpdateRequired = status else {
      Issue.record("expected the active force update, got \(status)")
      return
    }
    #expect(await client.started.value)
  }

  /// 조회가 제때 끝나면 타이머를 기다리지 않고, 남은 타이머를 멈춥니다.
  @Test func returnsAsSoonAsTheFetchFinishesAndStopsTheTimer() async {
    let finished = Flag()
    let timer = EndlessSleep()
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in try await timer.sleep() })

    await deadline.wait { await finished.set() }

    #expect(await finished.value)
    await timer.cancelled.wait()
    #expect(await !timer.returned.value)
  }

  /// 제한 시간을 넘긴 조회는 취소되지 않고 끝까지 진행되어 다음 조회에 쓰일 값을 활성화합니다.
  @Test func aLateFetchStillFinishes() async {
    let started = Flag()
    let finished = Flag()
    let (stream, hold) = AsyncStream<Void>.makeStream()
    defer { hold.finish() }
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in await started.wait() })

    await deadline.wait {
      await started.set()
      for await _ in stream { break }
      if !Task.isCancelled { await finished.set() }
    }
    #expect(await !finished.value)

    hold.yield()
    await finished.wait()
  }

  /// 호출한 작업이 취소되면 조회나 타이머를 기다리지 않고 돌아오며, 타이머를 멈춥니다.
  @Test func returnsWhenTheCallerIsCancelledAndStopsTheTimer() async {
    let started = Flag()
    let timer = EndlessSleep()
    let (stream, hold) = AsyncStream<Void>.makeStream()
    defer { hold.finish() }
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in try await timer.sleep() })

    let waiting = Task {
      await deadline.wait {
        await started.set()
        for await _ in stream { break }
      }
    }
    await started.wait()
    waiting.cancel()
    await waiting.value

    await timer.cancelled.wait()
    #expect(await !timer.returned.value)
  }

  /// 이미 취소된 호출은 조회를 시작하지 않습니다.
  @Test func doesNotStartTheFetchWhenAlreadyCancelled() async {
    let started = Flag()
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in })

    let waiting = Task {
      await withTaskCancellationHandler {
        // 취소가 전달될 때까지 기다린 뒤 호출합니다.
        while !Task.isCancelled { await Task.yield() }
        await deadline.wait { await started.set() }
      } onCancel: {}
    }
    waiting.cancel()
    await waiting.value

    // 잘못 만들어진 조회 작업이 있다면 실행될 틈을 줍니다. 정상 구현은 작업을 만들지 않습니다.
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(await !started.value)
  }

  @Test func usesTheGivenTimeout() async {
    let requested = Recorder()
    let deadline = FetchDeadline(timeout: 3, sleep: { seconds in await requested.record(seconds) })
    let (stream, hold) = AsyncStream<Void>.makeStream()
    defer { hold.finish() }

    await deadline.wait { for await _ in stream { break } }

    #expect(await requested.values == [3])
  }

  /// `UInt64(_:)` 는 NaN, 무한대, 범위를 넘는 값에서 트랩을 일으킵니다. `fetchTimeout` 은 공개 API 입니다.
  @Test(arguments: [
    (TimeInterval.infinity, UInt64(FetchDeadline.longestSleep) * 1_000_000_000),
    (.greatestFiniteMagnitude, UInt64(FetchDeadline.longestSleep) * 1_000_000_000),
    (.nan, 0),
    (-.infinity, 0),
    (-1, 0),
    (0, 0),
    (7, 7_000_000_000),
    (0.5, 500_000_000)
  ])
  func convertsAnyTimeoutToNanosecondsWithoutTrapping(seconds: TimeInterval, expected: UInt64) {
    #expect(FetchDeadline.nanoseconds(for: seconds) == expected)
  }

  /// `Task.sleep(nanoseconds:)` 가 받는 가장 긴 값도 부호 있는 64비트 나노초 안에 있어야 합니다.
  @Test func theLongestSleepFitsInSignedNanoseconds() {
    #expect(FetchDeadline.nanoseconds(for: .infinity) < UInt64(Int64.max))
  }
}

/// 한 번 켜지는 신호입니다. `wait()` 는 켜질 때까지 기다립니다.
private actor Flag {
  private(set) var value = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func set() {
    value = true
    waiters.forEach { $0.resume() }
    waiters = []
  }

  func wait() async {
    if value { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}

/// 취소될 때까지 끝나지 않는 `sleep` 입니다. 취소됐는지와 정상 반환했는지를 기록합니다.
private struct EndlessSleep: Sendable {
  let cancelled = Flag()
  let returned = Flag()

  func sleep() async throws {
    let cancelled = self.cancelled
    let (stream, hold) = AsyncStream<Void>.makeStream()
    await withTaskCancellationHandler {
      for await _ in stream { break }
    } onCancel: {
      hold.finish()
      Task { await cancelled.set() }
    }
    try Task.checkCancellation()
    await returned.set()
  }
}

private actor Recorder {
  private(set) var values: [TimeInterval] = []
  func record(_ value: TimeInterval) { values.append(value) }
}

/// `fetchAndActivate()` 가 `release()` 전까지 끝나지 않는 클라이언트입니다.
private final class StalledRemoteConfigClient: RemoteConfigClient, @unchecked Sendable {
  let strings: [String: String]
  let started = Flag()
  private let stream: AsyncStream<Void>
  private let hold: AsyncStream<Void>.Continuation

  init(strings: [String: String]) {
    self.strings = strings
    (stream, hold) = AsyncStream<Void>.makeStream()
  }

  func release() { hold.finish() }

  func fetchAndActivate() async throws {
    await started.set()
    for await _ in stream { break }
  }

  func stringValue(forKey key: String) -> String { strings[key] ?? "" }
  func boolValue(forKey key: String) -> Bool { false }
}

private struct FixedReleaseVersion: AppReleaseVersionProviding {
  let version: String
  func releaseVersion() throws -> String { version }
}
