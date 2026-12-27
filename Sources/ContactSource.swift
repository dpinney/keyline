import Contacts
import Foundation

struct ContactField: Identifiable, Sendable {
    let id: String
    let label: String
    let value: String
}

struct ContactDetail: Identifiable, Sendable {
    let id: String
    let identifier: String
    let name: String
    let organization: String?
    let phones: [ContactField]
    let emails: [ContactField]
    let addresses: [ContactField]
}

struct ContactSnapshot: Sendable {
    let items: [SearchItem]
    let details: [String: ContactDetail]
    let recipients: [DestinationPerson]
}

@MainActor
final class ContactSource {
    private let reader = ContactReader()
    private var details: [String: ContactDetail] = [:]
    private var recipients: [DestinationPerson] = []
    var emailDestinations: [DestinationPerson] { canRead ? recipients : [] }

    var status: CNAuthorizationStatus {
        CNContactStore.authorizationStatus(for: .contacts)
    }

    var canRead: Bool {
        if status == .authorized { return true }
        #if os(iOS)
        if #available(iOS 18.0, *) { return status == .limited }
        #endif
        return false
    }

    func requestAccess() async throws -> Bool {
        if canRead { return true }
        guard status == .notDetermined else { return false }
        try await reader.requestAccess()
        return canRead
    }

    func items() async throws -> [SearchItem] {
        guard canRead else {
            details.removeAll()
            recipients.removeAll()
            return []
        }

        let snapshot: ContactSnapshot
        do {
            snapshot = try await reader.snapshot()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            details.removeAll()
            recipients.removeAll()
            throw error
        }
        try Task.checkCancellation()
        guard canRead else {
            details.removeAll()
            recipients.removeAll()
            return []
        }

        details = snapshot.details
        recipients = snapshot.recipients
        return snapshot.items
    }

    func detail(for id: String) -> ContactDetail? {
        guard canRead else { return nil }
        return details[id]
    }
}

private actor ContactReader {
    private lazy var store = CNContactStore()

    func requestAccess() async throws {
        let _: Bool = try await withCheckedThrowingContinuation { continuation in
            store.requestAccess(for: .contacts) { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func snapshot() throws -> ContactSnapshot {
        let request = CNContactFetchRequest(keysToFetch: [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactIdentifierKey as NSString,
            CNContactNicknameKey as NSString,
            CNContactOrganizationNameKey as NSString,
            CNContactPhoneNumbersKey as NSString,
            CNContactEmailAddressesKey as NSString,
            CNContactPostalAddressesKey as NSString,
        ])
        request.unifyResults = true

        let formatter = ContactFormatter()
        var items: [SearchItem] = []
        var details: [String: ContactDetail] = [:]

        try store.enumerateContacts(with: request) { contact, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }

            let (item, detail) = formatter.entry(for: contact)
            details[item.id] = detail
            items.append(item)
        }

        try Task.checkCancellation()
        let recipients = items.compactMap { item -> DestinationPerson? in
            guard let detail = details[item.id] else { return nil }
            return DestinationPerson(detail.id, name: detail.name, addresses: detail.emails.map(\.value))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return ContactSnapshot(items: items, details: details, recipients: recipients)
    }
}

private struct ContactFormatter {
    private let nameFormatter = CNContactFormatter()
    private let addressFormatter = CNPostalAddressFormatter()

    init() {
        nameFormatter.style = .fullName
        addressFormatter.style = .mailingAddress
    }

    func entry(for contact: CNContact) -> (SearchItem, ContactDetail) {
        let organization = nonempty(contact.organizationName)
        let phones = contact.phoneNumbers.compactMap { phone in
            field(id: phone.identifier, label: phone.label, value: phone.value.stringValue, fallback: "Phone")
        }
        let emails = contact.emailAddresses.compactMap { email in
            field(id: email.identifier, label: email.label, value: email.value as String, fallback: "Email")
        }
        let addresses = contact.postalAddresses.compactMap { address in
            field(
                id: address.identifier,
                label: address.label,
                value: addressFormatter.string(from: address.value),
                fallback: "Address"
            )
        }
        let formattedName = nameFormatter.string(from: contact).flatMap(nonempty)
        let nickname = nonempty(contact.nickname)
        let name = formattedName ?? nickname ?? organization ?? emails.first?.value
            ?? phones.first?.value ?? "Unnamed contact"
        let id = "contact:\(contact.identifier)"
        let subtitle = [organization, emails.first?.value, phones.first?.value]
            .compactMap { $0 }
            .first { $0 != name } ?? "Contact"
        let phoneKeywords = phones.flatMap { [$0.value, $0.value.filter(\.isNumber)] }

        let detail = ContactDetail(
            id: id,
            identifier: contact.identifier,
            name: name,
            organization: organization,
            phones: phones,
            emails: emails,
            addresses: addresses
        )
        let item = SearchItem(
            id: id,
            title: name,
            detail: subtitle,
            url: nil,
            source: .contacts,
            icon: "person.crop.circle",
            keywords: [organization, nickname].compactMap { $0 } + emails.map(\.value) + phoneKeywords
        )
        return (item, detail)
    }

    private func field(id: String, label: String?, value: String, fallback: String) -> ContactField? {
        guard let value = nonempty(value) else { return nil }
        let displayLabel = label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) }
        return ContactField(id: id, label: displayLabel ?? fallback, value: value)
    }

    private func nonempty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
