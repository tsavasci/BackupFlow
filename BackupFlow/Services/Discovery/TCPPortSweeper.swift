import Foundation
import Network

enum TCPConnectOutcome: Sendable, Equatable {
    case open
    case closedOrTimeout
    case localNetworkDenied
}

typealias TCPPortConnector = @Sendable (_ host: String, _ port: Int, _ timeout: TimeInterval) async -> TCPConnectOutcome

struct TCPPortSweeper: Sendable {
    static let defaultPorts = [21, 22, 80, 443, 8080, 5005, 5006]

    let ports: [Int]
    let maxConcurrency: Int
    let timeout: TimeInterval
    let connector: TCPPortConnector

    init(
        ports: [Int] = Self.defaultPorts,
        maxConcurrency: Int = 80,
        timeout: TimeInterval = 0.4,
        connector: @escaping TCPPortConnector = Self.liveConnector
    ) {
        self.ports = ports
        self.maxConcurrency = max(1, min(maxConcurrency, 128))
        self.timeout = timeout
        self.connector = connector
    }

    func sweep(
        hosts: [String],
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) async -> Void,
        onOpenPort: @escaping @Sendable (_ ip: String, _ port: Int) async -> Void,
        onPermissionDenied: @escaping @Sendable () async -> Void
    ) async {
        var targets: [(host: String, port: Int)] = []
        targets.reserveCapacity(hosts.count * ports.count)
        for host in hosts {
            for port in ports {
                targets.append((host, port))
            }
        }

        let total = targets.count
        guard total > 0 else {
            await onProgress(0, 0)
            return
        }

        let probeConnector = self.connector
        let probeTimeout = self.timeout
        let windowSize = min(maxConcurrency, total)

        await withTaskGroup(of: (String, Int, TCPConnectOutcome).self) { group in
            var nextIndex = 0
            var completed = 0
            var permissionDenied = false

            for _ in 0..<windowSize {
                let target = targets[nextIndex]
                nextIndex += 1
                group.addTask {
                    let outcome = await probeConnector(target.host, target.port, probeTimeout)
                    return (target.host, target.port, outcome)
                }
            }

            while let (host, port, outcome) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }

                if outcome == .localNetworkDenied {
                    if !permissionDenied {
                        permissionDenied = true
                        await onPermissionDenied()
                    }
                    group.cancelAll()
                    break
                }

                completed += 1
                if outcome == .open {
                    await onOpenPort(host, port)
                }
                await onProgress(completed, total)

                if nextIndex < total && !Task.isCancelled && !permissionDenied {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let outcome = await probeConnector(target.host, target.port, probeTimeout)
                        return (target.host, target.port, outcome)
                    }
                }
            }
        }
    }

    private static let serialQueues: [DispatchQueue] = (0..<8).map { index in
        DispatchQueue(label: "com.backupflow.discovery.tcp.\(index)")
    }

    static let liveConnector: TCPPortConnector = { host, port, timeout in
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return .closedOrTimeout
        }

        final class SingleResumeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false

            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return false }
                resumed = true
                return true
            }
        }

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queueIndex = abs(host.hashValue ^ port) % serialQueues.count
        let queue = serialQueues[queueIndex]

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = SingleResumeGate()

                @Sendable func finish(_ outcome: TCPConnectOutcome) {
                    guard gate.claim() else { return }
                    connection.stateUpdateHandler = nil
                    connection.pathUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: outcome)
                }

                // Observe pathUpdateHandler instead of querying connection.currentPath on an
                // unconnected NWConnection (which spams nw_connection_copy_* warnings to console).
                connection.pathUpdateHandler = { path in
                    if path.unsatisfiedReason == .localNetworkDenied {
                        finish(.localNetworkDenied)
                    }
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        finish(.open)
                    case .waiting(let error):
                        if Self.isLocalNetworkPolicyDenied(error) {
                            finish(.localNetworkDenied)
                        }
                    case .failed(let error):
                        if Self.isLocalNetworkPolicyDenied(error) {
                            finish(.localNetworkDenied)
                        } else {
                            finish(.closedOrTimeout)
                        }
                    case .cancelled:
                        finish(.closedOrTimeout)
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    finish(.closedOrTimeout)
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    static func isLocalNetworkPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error, code == -65570 {
            return true
        }
        return false
    }
}
