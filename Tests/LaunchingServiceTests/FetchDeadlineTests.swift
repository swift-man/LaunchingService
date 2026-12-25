//
//  FetchDeadlineTests.swift
//

import Foundation
import Testing
@testable import LaunchingService

@Suite("FetchDeadline")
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
    let service = LaunchingService(
      remoteConfigClient: client,
      appVersionProvider: FixedReleaseVersion(version: "1.0.0"),
      deadline: FetchDeadline(timeout: 7, sleep: { _ in })
    )

    let status = try await service.fetchAppUpdateStatus()

    guard case .forcedUpdateRequired = status else {
      Issue.record("expected the active force update, got \(status)")
      return
    }
    #expect(await client.started.value)
    client.release()
  }

  /// 조회가 제때 끝나면 타이머를 기다리지 않습니다.
  @Test func returnsAsSoonAsTheFetchFinishes() async {
    let finished = Flag()
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) })

    await deadline.wait { await finished.set() }

    #expect(await finished.value)
  }

  /// 제한 시간을 넘긴 조회는 취소되지 않고 끝까지 진행되어 다음 조회에 쓰일 값을 활성화합니다.
  @Test func aLateFetchStillFinishes() async {
    let finished = Flag()
    let (stream, hold) = AsyncStream<Void>.makeStream()
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in })

    await deadline.wait {
      for await _ in stream { break }
      if !Task.isCancelled { await finished.set() }
    }
    #expect(await !finished.value)

    hold.yield()
    for _ in 0..<200 where await !finished.value {
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    #expect(await finished.value)
  }

  /// 호출한 작업이 취소되면 조회나 타이머를 기다리지 않고 돌아옵니다.
  @Test func returnsWhenTheCallerIsCancelled() async {
    let (stream, hold) = AsyncStream<Void>.makeStream()
    let deadline = FetchDeadline(timeout: 7, sleep: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) })

    let waiting = Task {
      await deadline.wait { for await _ in stream { break } }
    }
    waiting.cancel()
    await waiting.value

    hold.finish()
  }

  @Test func usesTheGivenTimeout() async {
    let requested = Recorder()
    let deadline = FetchDeadline(timeout: 3, sleep: { seconds in await requested.record(seconds) })
    let (stream, hold) = AsyncStream<Void>.makeStream()

    await deadline.wait { for await _ in stream { break } }

    #expect(await requested.values == [3])
    hold.finish()
  }
}

private actor Flag {
  private(set) var value = false
  func set() { value = true }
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
