//
//  Networkabilty.swift
//  StarPlayr
//
//  Created by Todd on 5/2/19.
//  Copyright © 2019 Todd Bruss. All rights reserved.
//

import Network
import Foundation

public class Network {
    static var ability = Network()

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "Monitor")
    private let lock = NSLock()
    private var hasStarted = false
    private var _networkIsConnected = false
    private var _networkIsCellular = false

    public var networkIsConnected: Bool {
        lock.withLock { _networkIsConnected }
    }

    public var networkIsCellular: Bool {
        lock.withLock { _networkIsCellular }
    }

    func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !hasStarted else { return false }
            hasStarted = true
            return true
        }
        guard shouldStart else { return }

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.withLock {
                self._networkIsConnected = path.status == .satisfied
                self._networkIsCellular = path.usesInterfaceType(.cellular)
            }
        }

        monitor.start(queue: monitorQueue)
    }
}
