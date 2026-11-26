import Foundation
import RealityKit
import Metal
import Synchronization

// Purpose: get RealityKit IK (inverse kinematics) results
// Current result: got joint transforms affected by the IK
//
// How it works:
// hook -[MTLDebugDevice newBufferWithLength:options:]
// or newBufferWithIOSurface:,
// used by re::ecs2::DeformedDirectMeshSystem::update
// or DRContextCreateMesh

private func isDirectMeshBufferUpdate() -> Bool {
    Thread.callStackSymbols.contains {
#if os(macOS) || targetEnvironment(simulator)
        $0.contains("DeformedDirectMeshSystem6update")
#else
        $0.contains("DRContextCreateMesh")
        // obscured in device
        // $0.contains("CoreRE") && $0.contains("+ 12973052")
#endif
    }
}

// macOS
private let watchedSelector1 = NSSelectorFromString("newBufferWithLength:options:")
private typealias NewBufferIMP1 = @convention(c) (
    AnyObject,
    Selector,
    Int,
    MTLResourceOptions
) -> Unmanaged<AnyObject>?
// AVP device
private let watchedSelector2 = NSSelectorFromString("newBufferWithIOSurface:")
private typealias NewBufferIMP2 = @convention(c) (
    AnyObject,
    Selector,
    IOSurfaceRef,
) -> Unmanaged<AnyObject>?

// MARK: - Hook state

private struct HookState: @unchecked Sendable {
    var originalIMPs1: [ObjectIdentifier: NewBufferIMP1] = [:]
    var originalIMPs2: [ObjectIdentifier: NewBufferIMP2] = [:]
    var captures: [ObjectIdentifier: IKDirectMeshBufferCapture] = [:]
}

private let hookState = Mutex(HookState())

// MARK: - Hook function

private let hookedNewBuffer1: NewBufferIMP1 = { device, selector, length, options in
    let deviceID = ObjectIdentifier(device)
    let (original, capture) = hookState.withLock {
        ($0.originalIMPs1[deviceIDForClass(device)],
         $0.captures[deviceID])
    }
    guard let original else { return nil }

    let result = original(device, selector, length, options)
    // hook
    if let capture, length == capture.length, isDirectMeshBufferUpdate() {
        if let buffer = result?.takeUnretainedValue() as? MTLBuffer {
            capture.capture(buffer)
        }
    }
    return result
}

private let hookedNewBuffer2: NewBufferIMP2 = { device, selector, iosurface in
    let deviceID = ObjectIdentifier(device)
    let (original, capture) = hookState.withLock {
        ($0.originalIMPs2[deviceIDForClass(device)],
         $0.captures[deviceID])
    }
    guard let original else { return nil }

    let result = original(device, selector, iosurface)
    let buffer = result?.takeUnretainedValue() as? MTLBuffer
    // hook
    if let capture, let buffer, buffer.length == capture.length, isDirectMeshBufferUpdate() {
        capture.capture(buffer)
    }
    return result
}

private func deviceIDForClass(_ device: AnyObject) -> ObjectIdentifier {
    ObjectIdentifier(object_getClass(device)!)
}

private class WeakBox<V: Sendable & AnyObject>: Sendable {
    weak var value: V?
    init(value: V? = nil) {
        self.value = value
    }
}

public final class IKDirectMeshBufferCapture: Sendable {
    private let state = Mutex<State>(.awaitingInstall)
    private enum State: Sendable {
        case awaitingInstall
        case awaitingNewBuffer
        case bufferCaptured(WeakBox<any MTLBuffer>)
    }

    let length: Int
    public init(length: Int) {
        self.length = length
    }

    public convenience init(modelEntity: ModelEntity, assumingIKVertexAttributes: [LowLevelMesh.VertexSemantic] = [.position, .normal, .tangent, .bitangent]) {
        let positionsCount = modelEntity.model!.mesh.contents.models.reduce(into: 0) {
            $0 += $1.parts.reduce(into: 0) {
                $0 += $1.positions.count
            }
        }
        let attributesCount = assumingIKVertexAttributes.count
        self.init(length: positionsCount * MemoryLayout<(Float, Float, Float)>.stride * attributesCount)
    }

    public func install(on device: any MTLDevice = MTLCreateSystemDefaultDevice()!) {
        let object = device as AnyObject
        let cls: AnyClass = object_getClass(object)!
        let classID = ObjectIdentifier(cls)
        let deviceID = ObjectIdentifier(object)

        hookState.withLock { state in
            if state.originalIMPs1[classID] == nil {
                guard let method = class_getInstanceMethod(cls, watchedSelector1) else {
                    fatalError("method not found: \(watchedSelector1)")
                }

                let original = method_getImplementation(method)
                let replacement = unsafeBitCast(hookedNewBuffer1, to: IMP.self)

                // check override case
                let added = class_addMethod(
                    cls,
                    watchedSelector1,
                    replacement,
                    method_getTypeEncoding(method)
                )
                // not overriden, ordinal method
                if !added {
                    method_setImplementation(method, replacement)
                }

                state.originalIMPs1[classID] = unsafeBitCast(original, to: NewBufferIMP1.self)
            }

            if state.originalIMPs2[classID] == nil {
                guard let method = class_getInstanceMethod(cls, watchedSelector2) else {
                    fatalError("method not found: \(watchedSelector2)")
                }

                let original = method_getImplementation(method)
                let replacement = unsafeBitCast(hookedNewBuffer2, to: IMP.self)

                // check override case
                let added = class_addMethod(
                    cls,
                    watchedSelector2,
                    replacement,
                    method_getTypeEncoding(method)
                )
                // not overriden, ordinal method
                if !added {
                    method_setImplementation(method, replacement)
                }

                state.originalIMPs2[classID] = unsafeBitCast(original, to: NewBufferIMP2.self)
            }

            state.captures[deviceID] = self
            self.state.withLock {$0 = .awaitingNewBuffer}
        }
    }

    fileprivate func capture(_ source: any MTLBuffer) {
        state.withLock {$0 = .bufferCaptured(.init(value: source))}
    }

    public func read() -> (any MTLBuffer)? {
        state.withLock {
            switch $0 {
            case .awaitingInstall, .awaitingNewBuffer: nil
            case .bufferCaptured(let v): v.value
            }
        }
    }

    public var statusString: String {
        state.withLock {
            switch $0 {
            case .awaitingInstall: "Awaiting Install"
            case .awaitingNewBuffer: "Awaiting New Buffer"
            case .bufferCaptured(let v):
                v.value == nil ? "Buffer Deleted" : "Buffer Captured"
            }
        }
    }
}
