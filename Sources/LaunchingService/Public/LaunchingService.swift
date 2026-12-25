//
//  LaunchingService.swift
//
//
//  Created by SwiftMan on 2023/01/31.
//

import Foundation

/// 앱을 구성하기 전 외부로 부터 설정을 가져와 앱 상태를 반환하는 서비스 입니다.
@available(iOS 15.0, macOS 12, tvOS 15, watchOS 8.0, *)
public final class LaunchingService: LaunchingInteractable, Sendable {
  /// ``init(fetchTimeout:)`` 의 기본 제한 시간(초)입니다.
  public static let defaultFetchTimeout: TimeInterval = 7

  private let remoteConfigClient: any RemoteConfigClient
  private let appVersionProvider: any AppReleaseVersionProviding
  private let deadline: FetchDeadline

  /// Firebase Remote Config 를 읽는 서비스를 만듭니다.
  ///
  /// - Parameter fetchTimeout: ``fetchAppUpdateStatus()`` 가 Remote Config 조회를 기다리는 최대
  ///   시간(초)입니다. 이 시간이 지나면 조회가 끝나지 않았어도 현재 활성값 또는 기본값으로 상태를
  ///   판단합니다. 조회는 취소되지 않고 계속 진행되어, 늦게 받은 값은 다음 조회에 쓰입니다.
  ///   Firebase 설치 등록처럼 `RemoteConfigSettings.fetchTimeout` 이 적용되지 않는 요청도 포함합니다.
  ///   0 이하와 NaN 은 기다리지 않는다는 뜻이고, `.infinity` 는 조회가 끝날 때까지 기다립니다.
  public init(fetchTimeout: TimeInterval = LaunchingService.defaultFetchTimeout) {
    self.remoteConfigClient = FirebaseRemoteConfigClient()
    self.appVersionProvider = MainBundleReleaseVersionProvider()
    self.deadline = FetchDeadline(timeout: fetchTimeout)
  }

  init(remoteConfigClient: any RemoteConfigClient,
       appVersionProvider: any AppReleaseVersionProviding,
       deadline: FetchDeadline = FetchDeadline(timeout: LaunchingService.defaultFetchTimeout)) {
    self.remoteConfigClient = remoteConfigClient
    self.appVersionProvider = appVersionProvider
    self.deadline = deadline
  }

  /// Firebase - RemoteConfig 의 값을 가져오고 계산 된 앱의 상태를 반환 합니다.
  ///
  /// 조회가 제한 시간을 넘기거나 호출한 작업이 취소되면 조회를 기다리지 않고, 현재 활성값 또는
  /// 기본값으로 판단한 상태를 반환합니다. 취소되어도 `CancellationError` 를 던지지 않으므로,
  /// 취소된 호출의 결과를 구분해야 하면 호출한 쪽에서 `Task.isCancelled` 를 확인합니다.
  ///
  /// - Returns: ``AppUpdateStatus`` - `valid`, `forceUpdate`, `optionalUpdate`
  /// - Throws: ``LaunchingServiceError``
  public func fetchAppUpdateStatus() async throws -> AppUpdateStatus {
    let remoteConfigClient = self.remoteConfigClient
    // 조회가 실패하거나 제한 시간을 넘기면 현재 활성값 또는 기본값으로 계속합니다.
    await deadline.wait {
      try? await remoteConfigClient.fetchAndActivate()
    }

    let releaseVersion = try appVersionProvider.releaseVersion()
    let launching = RemoteConfigParser(valueProvider: remoteConfigClient).parse()
    return LaunchingStatusComparator().compare(releaseVersion: releaseVersion,
                                               launching: launching)
  }
}
