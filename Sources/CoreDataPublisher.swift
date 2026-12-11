//
//  CoreDataPublisher.swift
//  CoreDataPublisher
//
//  Created by caselet on 2/26/25.
//

import Combine
import CoreData
import Foundation

public class CoreDataPublisher<Entity>: NSObject,
                                        @unchecked Sendable,
                                        NSFetchedResultsControllerDelegate,
                                        Publisher where Entity: NSManagedObject {
    public typealias Output = [Entity]
    public typealias Failure = Error

    // MARK: - Init

    public init(
        request: NSFetchRequest<Entity>,
        predicate: NSPredicate? = nil,
        sortDescriptors: [NSSortDescriptor]? = nil,
        fetchLimit: Int? = nil,
        relationshipKeyPathsForRefreshing keyPaths: Set<String> = [],
        context: NSManagedObjectContext
    ) {
        // NSFetchedResultsController requires the request to stay unchanged
        let request = request.copy() as! NSFetchRequest<Entity>

        if let predicate {
            request.predicate = predicate
        }
        if let sortDescriptors {
            request.sortDescriptors = sortDescriptors
        }
        if let fetchLimit {
            request.fetchLimit = fetchLimit
        }
        if request.sortDescriptors == nil {
            request.sortDescriptors = []
        }

        let relationships = keyPaths.isEmpty ? [:] : Entity.entity().relationshipsByName

        self.request = request
        self.context = context
        self.coordinator = context.persistentStoreCoordinator
        self.keyPaths = Set(keyPaths.compactMap { RelationshipKeyPath(keyPath: $0, relationships: relationships) })

        super.init()

        observeRelationshipChanges()
    }

    // MARK: - Properties

    private let request: NSFetchRequest<Entity>
    private let context: NSManagedObjectContext
    private let coordinator: NSPersistentStoreCoordinator?
    private let keyPaths: Set<RelationshipKeyPath>
    private var observers: [AnyCancellable] = []

    // Guarded by `lock`
    private let lock = NSLock()
    private var subscriptions: [Inner] = []
    private var value: [Entity]?

    // Context queue only
    private var controller: NSFetchedResultsController<Entity>?
    private var pendingObjectIDs: Set<NSManagedObjectID> = []

    // MARK: - Public

    public func receive<S>(subscriber: S) where S: Subscriber,
                                                CoreDataPublisher.Failure == S.Failure,
                                                CoreDataPublisher.Output == S.Input {
        let inner = Inner(publisher: self, context: context, subscriber: AnySubscriber(subscriber))
        subscriber.receive(subscription: inner)
        add(inner)
    }

    public func controllerDidChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>) {
        guard let result = controller.fetchedObjects as? [Entity] else {
            return
        }

        // NSFetchedResultsController doesn't refetch, so refill after deletions
        if request.fetchLimit > 0, result.count < request.fetchLimit {
            do {
                try controller.performFetch()
            } catch {
                fail(error)
                return
            }
        }

        send(limited(controller.fetchedObjects as? [Entity] ?? []))
    }
}

// MARK: - Subscriptions

private extension CoreDataPublisher {
    var hasSubscriptions: Bool {
        lock.withLock { !subscriptions.isEmpty }
    }

    func add(_ inner: Inner) {
        let isFirst: Bool? = lock.withLock {
            guard !inner.isCancelled else {
                return nil
            }
            subscriptions.append(inner)
            return subscriptions.count == 1
        }

        switch isFirst {
        case true:
            context.perform { self.start() }
        case false:
            context.perform { self.replay(to: inner) }
        case nil:
            break
        }
    }

    func replay(to inner: Inner) {
        if let value = lock.withLock({ value }) {
            inner.receive(value, onlyIfFirst: true)
        }
    }

    func remove(_ inner: Inner) {
        let isLast = lock.withLock {
            guard let index = subscriptions.firstIndex(where: { $0 === inner }) else {
                return false
            }
            subscriptions.remove(at: index)
            if subscriptions.isEmpty {
                value = nil
            }
            return subscriptions.isEmpty
        }

        if isLast {
            context.perform { self.stop() }
        }
    }

    func start() {
        guard hasSubscriptions else {
            return
        }

        if let controller {
            let value = limited(controller.fetchedObjects ?? [])
            let subscriptions = lock.withLock {
                self.value = value
                return self.subscriptions
            }
            subscriptions.forEach { $0.receive(value, onlyIfFirst: true) }
            return
        }

        let controller = NSFetchedResultsController(
            fetchRequest: request,
            managedObjectContext: context,
            sectionNameKeyPath: nil,
            cacheName: nil
        )
        controller.delegate = self
        self.controller = controller

        do {
            try controller.performFetch()
            send(limited(controller.fetchedObjects ?? []))
        } catch {
            fail(error)
        }
    }

    func stop() {
        guard !hasSubscriptions else {
            return
        }

        controller?.delegate = nil
        controller = nil
        pendingObjectIDs.removeAll()
    }

    func send(_ value: [Entity]) {
        let subscriptions = lock.withLock {
            if !self.subscriptions.isEmpty {
                self.value = value
            }
            return self.subscriptions
        }

        subscriptions.forEach { $0.receive(value) }
    }

    func fail(_ error: Error) {
        controller?.delegate = nil
        controller = nil
        pendingObjectIDs.removeAll()

        let subscriptions = lock.withLock {
            defer {
                self.subscriptions = []
                value = nil
            }
            return self.subscriptions
        }

        subscriptions.forEach { $0.receive(completion: .failure(error)) }
    }

    /// NSFetchedResultsController ignores fetchLimit on updates
    func limited(_ result: [Entity]) -> [Entity] {
        request.fetchLimit > 0 ? Array(result.prefix(request.fetchLimit)) : result
    }

    final class Inner: Subscription, @unchecked Sendable {
        init(publisher: CoreDataPublisher, context: NSManagedObjectContext, subscriber: AnySubscriber<Output, Failure>) {
            self.publisher = publisher
            self.context = context
            self.subscriber = subscriber
        }

        private let context: NSManagedObjectContext
        private let lock = NSLock()
        private var publisher: CoreDataPublisher?
        private var subscriber: AnySubscriber<Output, Failure>?
        private var demand: Subscribers.Demand = .none
        private var pending: [Entity]?
        private var hasReceived = false
        private var isSending = false

        var isCancelled: Bool {
            lock.withLock { subscriber == nil }
        }

        func request(_ demand: Subscribers.Demand) {
            lock.withLock { self.demand += demand }
            context.perform { self.deliver() }
        }

        func cancel() {
            let publisher = lock.withLock {
                defer { reset() }
                return self.publisher
            }
            publisher?.remove(self)
        }

        func receive(_ value: [Entity], onlyIfFirst: Bool = false) {
            lock.withLock {
                if subscriber != nil, !(onlyIfFirst && hasReceived) {
                    pending = value
                    hasReceived = true
                }
            }
            deliver()
        }

        func receive(completion: Subscribers.Completion<Failure>) {
            let subscriber = lock.withLock {
                defer { reset() }
                return self.subscriber
            }
            subscriber?.receive(completion: completion)
        }

        private func reset() {
            publisher = nil
            subscriber = nil
            pending = nil
        }

        private func deliver() {
            while let next = next() {
                let demand = next.subscriber.receive(next.value)
                lock.withLock {
                    self.demand += demand
                    isSending = false
                }
            }
        }

        private func next() -> (subscriber: AnySubscriber<Output, Failure>, value: [Entity])? {
            lock.withLock {
                guard !isSending,
                      demand > .zero,
                      let subscriber,
                      let value = pending else {
                    return nil
                }

                pending = nil
                demand -= 1
                isSending = true
                return (subscriber, value)
            }
        }
    }
}

// MARK: - RelationshipKeyPathsForRefreshing

private extension CoreDataPublisher {
    func observeRelationshipChanges() {
        guard !keyPaths.isEmpty else {
            return
        }

        observers = [
            NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange)
                .sink { [weak self] in
                    self?.contextDidChange($0)
                },
            NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)
                .sink { [weak self] in
                    self?.contextDidSave($0)
                },
        ]
    }

    /// Called on the posting context's queue
    func isRelated(_ notification: Notification) -> Bool {
        guard hasSubscriptions,
              let source = notification.object as? NSManagedObjectContext else {
            return false
        }

        return source === context || (coordinator != nil && source.persistentStoreCoordinator === coordinator)
    }

    func contextDidChange(_ notification: Notification) {
        guard isRelated(notification),
              let objects = notification.userInfo?[NSUpdatedObjectsKey] as? Set<NSManagedObject> else {
            return
        }

        let objectIDs = objects.updatedObjectIDs(for: keyPaths)

        guard !objectIDs.isEmpty else {
            return
        }

        context.perform {
            if self.controller != nil {
                self.pendingObjectIDs.formUnion(objectIDs)
            }
        }
    }

    func contextDidSave(_ notification: Notification) {
        guard isRelated(notification) else {
            return
        }

        context.perform { self.refreshPendingObjects() }
    }

    func refreshPendingObjects() {
        defer { pendingObjectIDs.removeAll() }

        guard !pendingObjectIDs.isEmpty, let objects = controller?.fetchedObjects else {
            return
        }

        for object in objects where pendingObjectIDs.contains(object.objectID) {
            context.refresh(object, mergeChanges: true)
        }
    }
}
