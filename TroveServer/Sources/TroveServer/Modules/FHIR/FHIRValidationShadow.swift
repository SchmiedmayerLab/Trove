// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import ModelsR4
import Synchronization


/// Application-owned counters for synthetic comparisons after successful official validation.
final class FHIRValidationShadow: Sendable {
    enum Path: Int, CaseIterable, Sendable { case participant, providerStage, providerDrain }
    enum Category: Int, CaseIterable, Sendable { case nativeValid, nativeInvalid, nativeIndeterminate, oversized, saturated, cancelled }

    struct Admission {
        let path: Path
        let observer: FHIRValidationShadow?
    }

    private final class Counter: Sendable {
        let value = Atomic<UInt64>(0)
    }

    static let maximumBytes = 64 * 1024
    private let occupied = Atomic(false)
    private let counters = Path.allCases.map { _ in Category.allCases.map { _ in Counter() } }
    private let syntheticOutcome: (@Sendable () -> ProfileValidationResult.Outcome)?

    init(syntheticOutcome: (@Sendable () -> ProfileValidationResult.Outcome)? = nil) {
        self.syntheticOutcome = syntheticOutcome
    }

    func activeGraph(validating bytes: Data, path: Path) throws(ExchangeGraphError) -> ExchangeGraph {
        guard reserve(byteCount: bytes.count, path: path) else {
            return try ExchangeGraph(validating: bytes, kind: .active)
        }
        defer { occupied.store(false, ordering: .releasing) }
        return try ExchangeGraph(validating: bytes, kind: .active) { graph, evaluate in
            observe(graph, path: path, evaluate: evaluate)
        }
    }

    private func reserve(byteCount: Int, path: Path) -> Bool {
        guard !_Concurrency.Task.isCancelled else {
            increment(.cancelled, path: path)
            return false
        }
        guard byteCount <= Self.maximumBytes else {
            increment(.oversized, path: path)
            return false
        }
        guard occupied.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            increment(.saturated, path: path)
            return false
        }
        return true
    }

    private func observe(_ graph: ExchangeGraph, path: Path, evaluate: () -> ProfileValidationResult) {
        guard !_Concurrency.Task.isCancelled else {
            increment(.cancelled, path: path)
            return
        }
        guard !containsRecording(graph) else {
            return
        }
        let outcome = syntheticOutcome?() ?? evaluate().outcome
        guard !_Concurrency.Task.isCancelled else {
            increment(.cancelled, path: path)
            return
        }
        switch outcome {
        case .valid: increment(.nativeValid, path: path)
        case .invalid: increment(.nativeInvalid, path: path)
        case .indeterminate: increment(.nativeIndeterminate, path: path)
        }
    }

    func count(_ category: Category, path: Path) -> UInt64 {
        counter(category, path: path).value.load(ordering: .relaxed)
    }

    private func increment(_ category: Category, path: Path) {
        counter(category, path: path).value.wrappingAdd(1, ordering: .relaxed)
    }

    private func counter(_ category: Category, path: Path) -> Counter {
        counters[path.rawValue][category.rawValue]
    }

    private func containsRecording(_ graph: ExchangeGraph) -> Bool {
        graph.bundle.entry?.contains { entry in
            switch entry.resource {
            case .documentReference, .binary: return true
            case .observation(let observation):
                if case .sampledData = observation.value {
                    return true
                }
                return observation.component?.contains { component in
                    if case .sampledData = component.value {
                        return true
                    }
                    return false
                } == true
            default: return false
            }
        } == true
    }
}
