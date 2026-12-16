import Contacts
import SwiftUI

/// The picker lives in a panel excluded from screen capture. Only a selection
/// goes to the session; a search never supplies the model with an address book.
@MainActor
final class LiveContacts: ObservableObject {
    struct Match: Hashable, Sendable {
        let name: String
        let address: String
    }
    @Published private(set) var matches: [Match] = []
    @Published private(set) var label = ""
    @Published private(set) var needsAccess = false
    private var search: Task<Void, Never>?
    private var name = ""

    func reset() {
        search?.cancel()
        name = ""
        matches = []
        label = ""
        needsAccess = false
    }

    func find(_ query: String?, request: Bool = false) {
        guard let query, !query.isEmpty else { reset(); return }
        guard request || name != query else { return }
        reset()
        name = query
        label = "查找「\(query)」"
        search = Task {
            do {
                let permission = CNContactStore.authorizationStatus(for: .contacts)
                if permission == .notDetermined {
                    guard request else {
                        label = "允许查找通讯录"
                        needsAccess = true
                        return
                    }
                    _ = try await CNContactStore().requestAccess(for: .contacts)
                }
                try Task.checkCancellation()
                let results = try await Self.lookup(query)
                try Task.checkCancellation()
                matches = results
                label = results.isEmpty ? "没有匹配 · 请说姓名或地址" : "选择收件人"
            } catch {
                if !Task.isCancelled { label = "通讯录不可用 · 请说姓名或地址" }
            }
        }
    }

    func authorize() { find(name, request: true) }

    nonisolated private static func lookup(_ query: String) async throws -> [Match] {
        let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                    CNContactEmailAddressesKey as CNKeyDescriptor]
        let contacts = try CNContactStore().unifiedContacts(
            matching: CNContact.predicateForContacts(matchingName: query), keysToFetch: keys)
        return contacts.flatMap { contact in
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? query
            return contact.emailAddresses.compactMap { email -> Match? in
                let address = email.value as String
                guard address.contains("@"), address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
                    return nil
                }
                return Match(name: name, address: address)
            }
        }
    }
}

struct RecipientPicker: View {
    @ObservedObject var contacts: LiveContacts
    let choose: (LiveContacts.Match) -> Void

    var body: some View {
        HStack {
            Image(systemName: "person.crop.circle")
            if contacts.needsAccess {
                Button(contacts.label) { contacts.authorize() }
                    .buttonStyle(.plain).help("查找本机通讯录")
            } else if contacts.matches.isEmpty {
                Text(contacts.label).help(contacts.label)
            } else {
                Menu(contacts.label) {
                    ForEach(contacts.matches, id: \.self) { match in
                        Button("\(match.name)  \(match.address)") { choose(match) }
                    }
                }.fixedSize()
            }
        }.foregroundStyle(Color(red: 0.015, green: 0.28, blue: 0.51))
    }
}
