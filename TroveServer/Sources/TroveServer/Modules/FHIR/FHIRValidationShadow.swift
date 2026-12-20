// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Dispatch
import Foundation
import GroveFHIRContract
import ModelsR4
import Synchronization


/// Application-owned counters for supplemental comparisons after successful official validation.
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
    private let evaluationNanoseconds = Path.allCases.map { _ in Counter() }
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
        guard !Self.containsRecording(graph) else {
            return
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let outcome = syntheticOutcome?() ?? evaluate().outcome
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        guard !_Concurrency.Task.isCancelled else {
            increment(.cancelled, path: path)
            return
        }
        evaluationNanoseconds[path.rawValue].value.wrappingAdd(elapsed, ordering: .relaxed)
        switch outcome {
        case .valid: increment(.nativeValid, path: path)
        case .invalid: increment(.nativeInvalid, path: path)
        case .indeterminate: increment(.nativeIndeterminate, path: path)
        }
    }

    func count(_ category: Category, path: Path) -> UInt64 {
        counter(category, path: path).value.load(ordering: .relaxed)
    }

    /// Cumulative process totals. Independent atomic reads agree once admissions drain.
    func totals() -> String {
        let fields = Path.allCases.flatMap { path in
            Category.allCases.map { category in
                "\(path).\(category)=\(count(category, path: path))"
            } + ["\(path).evaluationNs=\(evaluationNanoseconds[path.rawValue].value.load(ordering: .relaxed))"]
        }
        return fields.joined(separator: " ")
    }

    private func increment(_ category: Category, path: Path) {
        counter(category, path: path).value.wrappingAdd(1, ordering: .relaxed)
    }

    private func counter(_ category: Category, path: Path) -> Counter {
        counters[path.rawValue][category.rawValue]
    }
}


extension FHIRValidationShadow {
    static func containsRecording(_ graph: ExchangeGraph) -> Bool {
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
