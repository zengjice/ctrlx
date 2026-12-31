import Foundation

package enum FileBrowserOfficeDocument {
    package static let maximumPreviewBytes = 32 * 1_024 * 1_024

    package static func supports(path: String) -> Bool {
        switch (path as NSString).pathExtension.lowercased() {
        case "doc", "docx", "xls", "xlsx", "ppt", "pptx": true
        default: false
        }
    }
}
