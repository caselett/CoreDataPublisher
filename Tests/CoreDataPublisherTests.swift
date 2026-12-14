//
//  CoreDataPublisherTests.swift
//  CoreDataPublisher
//
//  Created by caselet on 2/26/25.
//

import Combine
import CoreData
import Foundation
import Testing

@testable import CoreDataPublisher

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct CoreDataPublisherTests {
    @Test
    func coreDataPublisher() async throws {
        let name = UUID().uuidString
        let another = UUID().uuidString

        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            context: viewContext
        ).map { $0.map(ItemModel.init) }

        let testPublisher = TestPublisher(publisher.receive(on: DispatchQueue.main).assertNoFailure())
        let testPublisher2 = TestPublisher(publisher.receive(on: DispatchQueue.global()).receive(on: DispatchQueue.main).assertNoFailure())

        var values = try await testPublisher.publisher.wait {
            !$0.contains { $0.name?.contains(name) ?? false || $0.name?.contains(another) ?? false }
        }
        var values2 = try await testPublisher2.publisher.wait {
            !$0.contains { $0.name?.contains(name) ?? false || $0.name?.contains(another) ?? false }
        }

        #expect(!values.contains { $0.name?.contains(name) ?? false || $0.name?.contains(another) ?? false })

        addItems(named: name)
        addItems(named: another)
        try saveContext()

        values = try await testPublisher.publisher.wait {
            $0.contains { $0.name?.contains(name) ?? false || $0.name?.contains(another) ?? false }
        }
        values2 = try await testPublisher2.publisher.wait {
            $0.contains { $0.name?.contains(name) ?? false || $0.name?.contains(another) ?? false }
        }

        #expect(values == values2)
        #expect(values.filter { $0.name?.contains(name) ?? false }.count == 5)
        #expect(values.filter { $0.name?.contains(another) ?? false }.count == 5)
    }

    @Test
    func filterAndSort() async throws {
        let name = UUID().uuidString
        let another = UUID().uuidString

        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            predicate: NSPredicate(format: "%K CONTAINS %@", #keyPath(Item.name), name),
            sortDescriptors: [NSSortDescriptor(key: #keyPath(Item.name), ascending: false)],
            context: viewContext
        ).map { $0.map(ItemModel.init) }

        let testPublisher = TestPublisher(publisher.assertNoFailure())

        var values = try await testPublisher.publisher.wait { $0.isEmpty }

        #expect(values.isEmpty)

        addItems(named: name)
        addItems(named: another)
        try saveContext()

        values = try await testPublisher.publisher.wait { $0.count > 4 }

        #expect(values.map(\.name) == (1...5).map { "\(name) \($0)" }.reversed())
    }

    @Test
    func filterAndLimit() async throws {
        let name = UUID().uuidString
        let another = UUID().uuidString

        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            predicate: NSPredicate(format: "%K CONTAINS %@", #keyPath(Item.name), another),
            sortDescriptors: [NSSortDescriptor(key: #keyPath(Item.name), ascending: true)],
            fetchLimit: 2,
            context: viewContext
        ).map { $0.map(ItemModel.init) }

        let testPublisher = TestPublisher(publisher.assertNoFailure())

        var values = try await testPublisher.publisher.wait { $0.isEmpty }

        #expect(values.isEmpty)

        addItems(named: name)
        addItems(named: another)
        try saveContext()

        values = try await testPublisher.publisher.wait { $0.count > 1 }

        #expect(values.map(\.name) == (1...2).map { "\(another) \($0)" })
    }

    @Test
    func fetchLimitRefillsWhenItemsLeave() async throws {
        let name = UUID().uuidString
        addItems(named: name)
        try saveContext()

        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            predicate: NSPredicate(format: "%K BEGINSWITH %@", #keyPath(Item.name), name),
            sortDescriptors: [NSSortDescriptor(key: #keyPath(Item.name), ascending: true)],
            fetchLimit: 2,
            context: viewContext
        ).map { $0.map(ItemModel.init) }

        let testPublisher = TestPublisher(publisher.assertNoFailure())

        var values = try await testPublisher.publisher.wait { $0.first?.name == "\(name) 1" }
        #expect(values.map(\.name) == ["\(name) 1", "\(name) 2"])

        try viewContext.delete(#require(try item(named: "\(name) 1")))
        try saveContext()

        values = try await testPublisher.publisher.wait { $0.first?.name == "\(name) 2" }
        #expect(values.map(\.name) == ["\(name) 2", "\(name) 3"])

        try #require(try item(named: "\(name) 2")).name = "moved \(name)"
        try saveContext()

        values = try await testPublisher.publisher.wait { $0.first?.name == "\(name) 3" }
        #expect(values.map(\.name) == ["\(name) 3", "\(name) 4"])
    }

    @Test(arguments: [true, false])
    func wholeRelationshipKeyPath(observeDates: Bool) async throws {
        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            relationshipKeyPathsForRefreshing: observeDates ? [#keyPath(Item.dates)] : [],
            context: viewContext
        ).map { $0.map(ItemModel.init) }

        let testPublisher = TestPublisher(publisher.assertNoFailure())

        let name = UUID().uuidString
        let item = Item(context: viewContext)
        item.name = name
        let itemDates = ItemDates(context: viewContext)
        itemDates.date = Date()
        item.addToDates(itemDates)

        try saveContext()

        _ = try await testPublisher.publisher.wait { $0.contains { $0.name == name } }

        let date = Date(timeIntervalSinceNow: 60)
        itemDates.date = date

        try saveContext()

        if observeDates {
            let values = try await testPublisher.publisher.wait { $0.contains { $0.dates.contains(date) } }
            #expect(values.contains { $0.name == name && $0.dates.contains(date) })
        } else {
            await #expect(throws: TaskTimeoutError.timedOut) {
                try await testPublisher.publisher.wait(timeout: 1) { $0.contains { $0.dates.contains(date) } }
            }
        }
    }

    @Test(arguments: [true, false])
    func relationshipKeyPaths(useRelationshipKeyPaths: Bool) async throws {
        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            relationshipKeyPathsForRefreshing: useRelationshipKeyPaths ? [#keyPath(Item.date.date)] : [],
            context: viewContext
        ).map { $0.map(ItemModel.init) }

        let testPublisher = TestPublisher(publisher.assertNoFailure())

        let name = UUID().uuidString

        var values = try await testPublisher.publisher.wait { !$0.contains { $0.name == name } }

        #expect(!values.contains { $0.name == name })

        let item = Item(context: viewContext)
        item.name = name

        try saveContext()

        values = try await testPublisher.publisher.wait { $0.contains { $0.name == name } }

        #expect(values.contains { $0.name == name })

        let date = Date()

        let itemDate = ItemDate(context: viewContext)
        itemDate.date = date
        itemDate.item = item

        let itemDates = ItemDates(context: viewContext)
        itemDates.date = date

        item.addToDates(itemDates)

        try saveContext()

        values = try await testPublisher.publisher.wait { $0.contains { $0.date == date && $0.dates.contains(date) } }

        #expect(values.contains { $0.date == date })

        let date2 = Date(timeIntervalSinceNow: 30)
        itemDate.date = date2
        itemDates.date = date2

        try saveContext()

        let updated = testPublisher.publisher

        if useRelationshipKeyPaths {
            values = try await updated.wait { $0.contains { $0.dates.contains(date2) } }
            #expect(values.contains { $0.dates.contains(date2) })
        } else {
            await #expect(throws: TaskTimeoutError.timedOut) {
                try await updated.wait(timeout: 1) { $0.contains { $0.dates.contains(date2) } }
            }
        }
    }

    @Test
    func replacingError() async throws {
        let publisher = CoreDataPublisher(
            request: Item.fetchRequest(),
            context: viewContext
        )
        .replacingError()
        .map(\.count)

        _ = try await publisher.wait()
    }

    @Test
    func fetchFailure() async throws {
        NSPersistentStoreCoordinator.registerStoreClass(FailingStore.self, forStoreType: FailingStore.storeType)

        let coordinator = NSPersistentStoreCoordinator(
            managedObjectModel: PersistenceController.controller.container.managedObjectModel
        )
        let store = try #require(
            try coordinator.addPersistentStore(ofType: FailingStore.storeType, configurationName: nil, at: URL(fileURLWithPath: "/dev/null")) as? FailingStore
        )
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator

        let publisher = CoreDataPublisher(request: Item.fetchRequest(), context: context).map(\.count)

        await #expect(throws: CocoaError.self) {
            for try await _ in publisher.values {
                break
            }
        }

        store.shouldFail = false

        var counts: [Int] = []
        for try await count in publisher.values {
            counts.append(count)
            break
        }

        #expect(counts.count == 1)
    }

    // MARK: - values

    @Test
    func valuesInitialAndUpdate() async throws {
        let name = UUID().uuidString
        var updates: [[ItemModel]] = []

        for try await items in itemsPublisher(named: name).values {
            updates.append(items)

            guard updates.count == 1 else {
                break
            }

            addItems(named: name)
            try saveContext()
        }

        #expect(updates.map(\.count) == [0, 5])
    }

    @Test
    func valuesDeliversLatestOnly() async throws {
        let name = UUID().uuidString
        var updates: [[ItemModel]] = []

        for try await items in itemsPublisher(named: name).values {
            updates.append(items)

            guard updates.count == 1 else {
                break
            }

            addItems(named: name)
            try saveContext()
            addItems(named: name)
            try saveContext()
        }

        #expect(updates.map(\.count) == [0, 10])
    }

    @Test
    func valuesReleasesPublisherAfterBreak() async throws {
        weak var weakPublisher: CoreDataPublisher<Item>?

        do {
            let publisher = CoreDataPublisher(request: Item.fetchRequest(), context: viewContext)
            weakPublisher = publisher

            for try await _ in publisher.map(\.count).values {
                break
            }
        }

        try await Task.sleep(nanoseconds: 100_000_000)

        #expect(weakPublisher == nil)
    }

    @Test
    func secondSubscriberGetsSingleInitialValue() async throws {
        let publisher = CoreDataPublisher(request: Item.fetchRequest(), context: viewContext).map(\.count)

        var first: [Int] = []
        var second: [Int] = []
        let cancellables = [
            publisher.assertNoFailure().sink { first.append($0) },
            publisher.assertNoFailure().sink { second.append($0) },
        ]

        try await Task.sleep(nanoseconds: 200_000_000)

        #expect(first.count == 1)
        #expect(second.count == 1)
        _ = cancellables
    }

    @Test
    func valuesResubscribe() async throws {
        let name = UUID().uuidString
        let publisher = itemsPublisher(named: name)

        for try await items in publisher.values {
            #expect(items.isEmpty)
            break
        }

        addItems(named: name)
        try saveContext()

        for try await items in publisher.values {
            #expect(items.count == 5)
            break
        }
    }
}

// MARK: - Private

private extension CoreDataPublisherTests {
    var viewContext: NSManagedObjectContext {
        PersistenceController.controller.container.viewContext
    }

    func itemsPublisher(named name: String) -> AnyPublisher<[ItemModel], Error> {
        CoreDataPublisher(
            request: Item.fetchRequest(),
            predicate: NSPredicate(format: "%K BEGINSWITH %@", #keyPath(Item.name), name),
            context: viewContext
        )
        .map { $0.map(ItemModel.init) }
        .eraseToAnyPublisher()
    }

    func addItems(named name: String) {
        for index in 1...5 {
            let item = Item(context: viewContext)
            item.name = "\(name) \(index)"
        }
    }

    func item(named name: String) throws -> Item? {
        let request: NSFetchRequest<Item> = Item.fetchRequest()
        request.predicate = NSPredicate(format: "%K == %@", #keyPath(Item.name), name)
        return try viewContext.fetch(request).first
    }

    func saveContext() throws {
        if viewContext.hasChanges {
            try viewContext.save()
        }
    }

    final class FailingStore: NSIncrementalStore {
        static let storeType = "FailingStore"

        var shouldFail = true

        override var type: String {
            Self.storeType
        }

        override func loadMetadata() throws {
            metadata = [NSStoreTypeKey: Self.storeType, NSStoreUUIDKey: UUID().uuidString]
        }

        override func execute(_ request: NSPersistentStoreRequest, with context: NSManagedObjectContext?) throws -> Any {
            if shouldFail {
                throw CocoaError(.coreData)
            }
            return [Any]()
        }
    }

    struct ItemModel: Equatable {
        let name: String?
        let date: Date?
        let dates: [Date]

        init(_ item: Item) {
            self.name = item.name
            self.date = item.date?.date
            self.dates = item.dates?.compactMap { ($0 as? ItemDates)?.date } ?? []
        }
    }
}
