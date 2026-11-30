//
//  ProxyHealthCheckManager.swift
//  ClashX
//

import Cocoa
import RxCocoa
import RxSwift
import Yams

@MainActor
final class ProxyHealthCheckManager {
    static let shared = ProxyHealthCheckManager()

    private var isSpeedTesting = false
    private var ipAddressChangeTask: Task<Void, Never>?

    private init() {}

    func healthCheck(proxy name: ClashProxyName) async {
        await ApiRequest.healthCheck(proxy: name)
    }

    private func configuredGroups() async -> [(name: String, url: String?, proxies: [String])] {
        guard let path = await ApiRequest.findConfigPath(configName: ConfigManager.selectConfigName),
              let contents = try? String(contentsOfFile: path, encoding: .utf8),
              let yaml = try? Yams.load(yaml: contents) as? [String: Any],
              let groups = yaml["proxy-groups"] as? [[String: Any]] else { return [] }
        return groups.compactMap { group in
            guard let name = group["name"] as? String else { return nil }
            let candidate = group["url"] as? String
            let url = candidate.flatMap { value -> String? in
                guard let parsed = URL(string: value),
                      ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""),
                      parsed.host != nil else { return nil }
                return value
            }
            return (name, url, group["proxies"] as? [String] ?? [])
        }
    }

    func getProxyDelay(proxyName: String, groupName: String) async -> Int {
        let groups = await configuredGroups()
        let mode = ConfigManager.shared.currentConfig?.mode ?? .rule
        let url: String
        switch mode {
        case .global:
            url = Settings.benchMarkUrl
        case .direct:
            url = groups.first { $0.proxies.contains("DIRECT") && $0.url != nil }?.url ?? Settings.benchMarkUrl
        case .rule:
            url = groups.first { $0.name == proxyName }?.url
                ?? groups.first { $0.name == groupName }?.url
                ?? Settings.benchMarkUrl
        }
        return await ApiRequest.getProxyDelay(proxyName: proxyName, url: url)
    }

    func getGroupDelay(groupName: ClashProxyName) async -> [String: Int] {
        let mode = ConfigManager.shared.currentConfig?.mode ?? .rule
        let groups = await configuredGroups()
        let directURL = groups.first { $0.proxies.contains("DIRECT") && $0.url != nil }?.url
        if mode == .global {
            return await ApiRequest.getGroupDelay(groupName: groupName, url: Settings.benchMarkUrl)
        }
        if mode == .direct {
            return await ApiRequest.getGroupDelay(groupName: groupName, url: directURL ?? Settings.benchMarkUrl)
        }
        let response = await ApiRequest.getMergedProxyData()
        guard let members = response.proxiesMap[groupName]?.all else { return [:] }
        let parentURL = groups.first { $0.name == groupName }?.url ?? Settings.benchMarkUrl
        let urls = Dictionary(groups.compactMap { group in group.url.map { (group.name, $0) } }, uniquingKeysWith: { first, _ in first })
        return await withTaskGroup(of: (String, Int).self, returning: [String: Int].self) { tasks in
            for member in members {
                let url = urls[member] ?? parentURL
                tasks.addTask { (member, await ApiRequest.getProxyDelay(proxyName: member, url: url)) }
            }
            var results: [String: Int] = [:]
            for await (name, delay) in tasks { results[name] = delay }
            return results
        }
    }

    func healthCheckOnNetworkChange() async {
        let proxyResp = await ApiRequest.getMergedProxyData()
        let groups = proxyResp.proxyGroups.filter(\.type.isAutoGroup)
        var providers = Set<ClashProxyName>()

        groups.forEach { group in
            group.all?.compactMap {
                proxyResp.proxiesMap[$0]?.enclosingProvider?.name
            }.forEach {
                providers.insert($0)
            }
        }

        for group in groups {
            Logger.log("Start auto health check for group \(group.name)")
            await healthCheck(proxy: group.name)
        }

        for provider in providers {
            Logger.log("Start auto health check for provider \(provider)")
            await healthCheck(proxy: provider)
        }
    }

    func setupHealthCheckOnIPAddressChange(disposeBag _: DisposeBag) {
        guard ipAddressChangeTask == nil else { return }

        ipAddressChangeTask = Task { @MainActor in
            var previousIPAddress = NetworkChangeNotifier.getPrimaryIPAddress(allowIPV6: false)
            var debounceTask: Task<Void, Never>?

            defer {
                debounceTask?.cancel()
            }

            for await currentIPAddress in NetworkChangeNotifier.ipAddressStream(allowIPV6: false) {
                guard !Task.isCancelled else { return }
                guard let currentIPAddress, currentIPAddress != previousIPAddress else { continue }

                previousIPAddress = currentIPAddress
                debounceTask?.cancel()
                debounceTask = Task { @MainActor in
                    try? await Task.sleep(seconds: 5)
                    guard !Task.isCancelled else { return }
                    await ProxyHealthCheckManager.shared.healthCheckOnNetworkChange()
                }
            }
        }
    }

    func runSpeedTest() async {
        if isSpeedTesting {
            UserNotificationCenter.shared.postSpeedTestingNotice()
            return
        }

        UserNotificationCenter.shared.postSpeedTestBeginNotice()
        isSpeedTesting = true
        defer {
            UserNotificationCenter.shared.postSpeedTestFinishNotice()
            isSpeedTesting = false
        }

        let resp = await ApiRequest.getMergedProxyData()

        let mode = ConfigManager.shared.currentConfig?.mode ?? .rule
        if mode == .rule {
            for proxyGroup in resp.proxyGroups {
                _ = await getGroupDelay(groupName: proxyGroup.name)
            }
        } else if mode == .direct {
            _ = await getProxyDelay(proxyName: "DIRECT", groupName: "")
        } else {
            await withTaskGroup(of: Void.self) { tasks in
                resp.proxiesMap["GLOBAL"]?.all?.forEach { proxy in
                    tasks.addTask {
                        _ = await ApiRequest.getProxyDelay(proxyName: proxy, url: Settings.benchMarkUrl)
                    }
                }
            }
        }
    }
}
