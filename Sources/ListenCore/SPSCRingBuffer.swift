import Synchronization

/// Exactly one producer may call write and exactly one consumer may call read.
/// Slots remain producer-owned until publication and consumer-owned until release.
public final class SPSCRingBuffer<Sample: BitwiseCopyable & Sendable>: @unchecked Sendable {
    public let capacity: Int
    private let indexLimit: Int
    private let samples: UnsafeMutablePointer<Sample>
    private let readIndex = Atomic<Int>(0)
    private let writeIndex = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    public init(capacity: Int, repeating initialValue: Sample) {
        precondition(capacity > 0 && capacity <= Int.max / 3)
        self.capacity = capacity
        indexLimit = capacity * 2
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: initialValue, count: capacity)
    }

    deinit {
        samples.deinitialize(count: capacity)
        samples.deallocate()
    }

    public var droppedSampleCount: Int { dropped.load(ordering: .relaxed) }

    var availableReadCount: Int {
        distance(from: readIndex.load(ordering: .relaxed), to: writeIndex.load(ordering: .acquiring))
    }

    @discardableResult
    public func write(from source: UnsafePointer<Sample>, count: Int) -> Int {
        let tail = writeIndex.load(ordering: .relaxed)
        let head = readIndex.load(ordering: .acquiring)
        let written = min(count, capacity - distance(from: head, to: tail))
        let slot = tail % capacity
        let leading = min(written, capacity - slot)
        samples.advanced(by: slot).update(from: source, count: leading)
        samples.update(from: source.advanced(by: leading), count: written - leading)
        writeIndex.store((tail + written) % indexLimit, ordering: .releasing)
        if written < count { dropped.wrappingAdd(count - written, ordering: .relaxed) }
        return written
    }

    @discardableResult
    public func read(into destination: UnsafeMutablePointer<Sample>, count: Int) -> Int {
        let head = readIndex.load(ordering: .relaxed)
        let tail = writeIndex.load(ordering: .acquiring)
        let read = min(count, distance(from: head, to: tail))
        let slot = head % capacity
        let leading = min(read, capacity - slot)
        destination.update(from: samples.advanced(by: slot), count: leading)
        destination.advanced(by: leading).update(from: samples, count: read - leading)
        readIndex.store((head + read) % indexLimit, ordering: .releasing)
        return read
    }

    private func distance(from head: Int, to tail: Int) -> Int {
        tail >= head ? tail - head : indexLimit - head + tail
    }
}

public extension SPSCRingBuffer where Sample == Float {
    convenience init(capacity: Int) { self.init(capacity: capacity, repeating: 0) }
}

public extension SPSCRingBuffer where Sample == Int16 {
    convenience init(capacity: Int) { self.init(capacity: capacity, repeating: 0) }
}
