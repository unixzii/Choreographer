//
//  Created by Cyandev on 2025/3/5.
//  Copyright (c) 2025 Cyandev. All rights reserved.
//

import Dispatch

/// The object that manages driver instances and helps connect observers
/// to the corresponding driver.
@MainActor
class VSyncDriverManager {
    
    @MainActor
    class DriverInstanceBase {
        
        var observers: Set<VSyncObserver> = .init()
        var isAttached: Bool = false
        
        func updateState() throws { }
    }
    
    private class DriverInstance<Driver>: DriverInstanceBase where Driver: VSyncDriver {
        
        let driver: Driver
        
        init(driver: Driver) {
            self.driver = driver
        }
        
        override func updateState() throws {
            let shouldDetach = observers.isEmpty
            let isAttached = self.isAttached
            if shouldDetach && isAttached {
                try driver.detach()
                self.isAttached = false
            } else if !shouldDetach && !isAttached {
                // Note: `unowned` is okay here because the instance
                // will never be destroyed once created.
                try driver.attach { [unowned self] context in
                    self.notifyObservers(context: context)
                }
                self.isAttached = true
            }
        }
        
        private func notifyObservers(context: VSyncEventContext) {
            // A handler may invalidate other observers, which must not receive
            // this frame once they have been removed.
            for observer in observers where observers.contains(observer) {
                observer.notifyFrameUpdate(context: context)
            }
        }
    }
    
    #if os(macOS)
    typealias PlatformDriver = MacDriver
    #elseif os(iOS) || os(tvOS) || os(visionOS)
    typealias PlatformDriver = IOSDriver
    #else
    #error("This platform is not supported.")
    #endif
    private typealias PlatformDriverInstance = DriverInstance<PlatformDriver>
    
    static let shared = VSyncDriverManager()
    
    private var driverInstances: [PlatformDriverInstance] = []
    
    #if DEBUG
    var isAllDriversIdle: Bool {
        driverInstances.lazy.filter { $0.isAttached }.isEmpty
    }
    #endif
    
    func addObserver(_ observer: VSyncObserver, with request: PlatformDriver.Request) throws {
        let instance = try compatibleOrNewDriverInstance(for: request)
        instance.observers.insert(observer)
        observer.owner = instance
        do {
            try instance.updateState()
        } catch {
            instance.observers.remove(observer)
            observer.owner = nil
            throw error
        }
    }
    
    func removeObserver(_ observer: VSyncObserver) throws {
        guard let ownerDriverInstance = observer.owner else {
            return
        }
        ownerDriverInstance.observers.remove(observer)
        observer.owner = nil
        try ownerDriverInstance.updateState()
    }
    
    private func compatibleOrNewDriverInstance(
        for request: PlatformDriver.Request
    ) throws -> PlatformDriverInstance {
        let existingInstance = driverInstances
            .filter({ $0.driver.isCompatible(with: request) })
            .first
        if let existingInstance {
            return existingInstance
        }
        
        let newDriver = try PlatformDriver(request: request)
        let newInstance = DriverInstance(driver: newDriver)
        driverInstances.append(newInstance)
        return newInstance
    }
}
