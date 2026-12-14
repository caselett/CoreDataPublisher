//
//  RelationshipKeyPath.swift
//  CoreDataPublisher
//
//  Created by caselet on 2/26/25.
//

import CoreData
import Foundation

/// Describes a relationship key path for a Core Data entity.
struct RelationshipKeyPath: Hashable {

    // MARK: - Init

    init?(
        keyPath: String,
        relationships: [String: NSRelationshipDescription]
    ) {
        let splittedKeyPath = keyPath.split(separator: ".")

        guard (1...2).contains(splittedKeyPath.count) else {
            assertionFailure("Only `relationship` or `relationship.property` key paths are supported: \(keyPath)")
            return nil
        }

        sourcePropertyName = String(splittedKeyPath[0])
        destinationPropertyName = splittedKeyPath.count == 2 ? String(splittedKeyPath[1]) : nil

        guard let relationship = relationships[sourcePropertyName],
              let destination = relationship.destinationEntity?.name,
              let inverse = relationship.inverseRelationship?.name else {
            return nil
        }

        destinationEntityName = destination
        inverseRelationshipKeyPath = inverse
    }

    // MARK: - Properties

    /// The source property name of the relationship entity we're observing.
    let sourcePropertyName: String

    let destinationEntityName: String

    /// The destination property name we're observing, or `nil` to observe any property
    let destinationPropertyName: String?

    /// The inverse property name of this relationship. Can be used to get the affected object IDs.
    let inverseRelationshipKeyPath: String
}

// MARK: - Set + NSManagedObject

extension Set where Element: NSManagedObject {
    /// Iterates over the objects and returns the object IDs that matched our observing keyPaths.
    /// - Parameter keyPaths: The keyPaths to observe changes for.
    func updatedObjectIDs(for keyPaths: Set<RelationshipKeyPath>) -> Set<NSManagedObjectID> {
        var objectIDs: Set<NSManagedObjectID> = []

        for object in self {
            guard let keyPath = object.changedKeyPath(from: keyPaths) else {
                continue
            }

            switch object.value(forKey: keyPath.inverseRelationshipKeyPath) {
            case let toManyObjects as Set<NSManagedObject>:
                objectIDs.formUnion(toManyObjects.map(\.objectID))
            case let toOneObject as NSManagedObject:
                objectIDs.insert(toOneObject.objectID)
            case nil:
                continue
            default:
                assertionFailure("Invalid relationship observed for keyPath: \(keyPath)")
            }
        }

        return objectIDs
    }
}

// MARK: - NSManagedObject + Extension

private extension NSManagedObject {

    /// Matches the given key paths to the current changes of this `NSManagedObject`.
    /// - Parameter keyPaths: The key paths to match the changes for.
    /// - Returns: The matching relationship key path if found. Otherwise, `nil`.
    func changedKeyPath(from keyPaths: Set<RelationshipKeyPath>) -> RelationshipKeyPath? {
        keyPaths.first { keyPath -> Bool in
            guard keyPath.destinationEntityName == entity.name ||
                  keyPath.destinationEntityName == entity.superentity?.name else {
                return false
            }

            let changedKeys = changedValues().keys

            guard let property = keyPath.destinationPropertyName else {
                return !changedKeys.isEmpty
            }

            return changedKeys.contains(property)
        }
    }
}
