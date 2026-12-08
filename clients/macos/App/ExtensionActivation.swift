import Foundation
import SystemExtensions

final class ExtensionActivation: NSObject, OSSystemExtensionRequestDelegate {
    private var completion: ((Result<Void, Error>) -> Void)?
    private var needsApproval: (() -> Void)?

    func activate(id: String, needsApproval: @escaping () -> Void,
                  completion: @escaping (Result<Void, Error>) -> Void) {
        self.completion = completion
        self.needsApproval = needsApproval
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: id, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    private func finish(_ result: Result<Void, Error>) {
        let callback = completion
        completion = nil
        needsApproval = nil
        callback?(result)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { needsApproval?() }

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        finish(.failure(error))
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        if result == .completed { finish(.success(())) }
        else { finish(.failure(NSError(domain: "SSHTunnel", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Restart your Mac to finish installing the system extension."
        ]))) }
    }
}
