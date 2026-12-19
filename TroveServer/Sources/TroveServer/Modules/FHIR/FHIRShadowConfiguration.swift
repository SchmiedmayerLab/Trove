// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Vapor


private actor FHIRShadowReporting: LifecycleHandler {
    private let observer: FHIRValidationShadow
    private var task: Task<Void, Never>?

    init(observer: FHIRValidationShadow) {
        self.observer = observer
    }

    func didBootAsync(_ app: Application) async throws {
        guard task == nil else {
            return
        }
        let logger = app.logger
        task = Task { [observer] in
            while !Task.isCancelled {
                logger.info("FHIR native shadow totals \(observer.totals())")
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
            }
        }
    }

    func shutdownAsync(_ app: Application) async {
        task?.cancel()
        await task?.value
        task = nil
    }
}


enum FHIRShadowConfiguration {
    case disabled
    case enabled

    init(value: String?) throws {
        switch value {
        case nil, "false": self = .disabled
        case "true": self = .enabled
        default: throw ServerError.conflict("Invalid native validation shadow configuration")
        }
    }

    func configure(for app: Application, synthetic: FHIRValidationShadow?) -> FHIRValidationShadow? {
        if app.environment == .testing {
            return synthetic
        }
        guard self == .enabled else {
            return nil
        }
        let observer = FHIRValidationShadow()
        app.lifecycle.use(FHIRShadowReporting(observer: observer))
        return observer
    }
}
