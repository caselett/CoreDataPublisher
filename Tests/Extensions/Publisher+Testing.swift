//
//  Publisher+Testing.swift
//  CoreDataPublisher
//
//  Created by caselet on 2/26/25.
//

import Combine
import Foundation

class TestPublisher<T: Publisher> where T.Failure == Never {

    // MARK: - Published

    @Published
    private var output: T.Output?

    // MARK: - Init

    init(_ publisher: T) {
        cancellable = publisher.sink { [weak self] in
            self?.output = $0
        }
    }

    // MARK: - Properties

    var publisher: AnyPublisher<T.Output, Never> {
        $output
            .compactMap { $0 }
            .eraseToAnyPublisher()
    }

    private var cancellable: AnyCancellable?
}

extension Publisher where Output: Sendable {
    @MainActor
    func wait(
        timeout: TimeInterval = 3,
        expectationCheck: (@Sendable (Output) -> Bool)? = nil
    ) async throws -> Output {
        var cancellable: AnyCancellable?
        defer { cancellable?.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            var result: Result<Output, Error>?

            cancellable = first { expectationCheck?($0) ?? true }
                .timeout(.seconds(timeout), scheduler: DispatchQueue.main)
                .sink { completion in
                    if case let .failure(error) = completion {
                        result = .failure(error)
                    }
                    continuation.resume(with: result ?? .failure(TaskTimeoutError.timedOut))
                } receiveValue: { value in
                    result = .success(value)
                }
        }
    }
}

enum TaskTimeoutError: Error {
    case timedOut
}
