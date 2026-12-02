import Foundation
import SwiftUI

struct PrivacyPolicyDocument: Decodable {
    struct Copy: Decodable {
        struct Section: Decodable, Identifiable {
            let title: String
            let paragraphs: [String]
            var id: String {
                title
            }
        }

        let title: String
        let summary: String
        let sections: [Section]
    }

    let updatedAt: String
    let contactEmail: String
    let languages: [String: Copy]

    static func bundled() throws -> Self {
        guard let url = Bundle.module.url(forResource: "PrivacyPolicy", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

@MainActor
public struct PrivacyPolicyView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var document: PrivacyPolicyDocument?
    @State private var failure: String?

    public init() { }

    public var body: some View {
        NavigationStack {
            Group {
                if let document, let copy = document.languages[Locale.current.language.languageCode?.identifier ?? "en"] ?? document.languages["en"] {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Text(copy.summary)
                            Text("Updated: \(document.updatedAt)").font(.caption).foregroundStyle(.secondary)
                            ForEach(copy.sections) { section in
                                Text(section.title).font(.headline).accessibilityAddTraits(.isHeader)
                                ForEach(section.paragraphs, id: \.self) { Text($0) }
                            }
                            if let email = URL(string: "mailto:" + document.contactEmail) {
                                Link(document.contactEmail, destination: email)
                            }
                            Link("Open Policy Online", destination: ProductIdentity.privacyPolicyURL)
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: 720, alignment: .leading)
                        .padding()
                        .frame(maxWidth: .infinity)
                    }
                } else if let failure {
                    ContentUnavailableView("Privacy Policy Unavailable", symbol: .exclamationmarkTriangle, description: failure)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Privacy Policy")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .task {
            do { document = try PrivacyPolicyDocument.bundled() }
            catch { failure = error.localizedDescription }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 500)
        #endif
    }
}
