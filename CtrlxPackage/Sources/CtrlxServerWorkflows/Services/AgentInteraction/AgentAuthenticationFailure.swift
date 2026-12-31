import CtrlxServerCore
import Foundation

package enum AgentAuthenticationFailure {
    package static func matches(pluginID: String, text: String) -> Bool {
        var value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        if value.hasPrefix("error: ") {
            value.removeFirst(7)
        }
        switch pluginID {
        case "codex",
             "traex":
            if !value.hasSuffix(".") {
                value.append(".")
            }
            return [
                "your access token could not be refreshed because you have since logged out or signed in to another account. please sign in again.",
                "your access token could not be refreshed. please log out and sign in again.",
            ].contains(value)
        case "claude-code":
            if
                [
                    "not logged in · please run /login",
                    "oauth token revoked · please run /login",
                    "login expired · please run /login",
                    "login reached its time limit · please run /login",
                    "session expired. please run /login to sign in again.",
                    "authentication required · sign in again to continue",
                    "api error: 401 oauth token has expired. please obtain a new token or refresh your existing token.",
                    "failed to authenticate. api error: 401 oauth token has expired. please obtain a new token or refresh your existing token.",
                    "please run /login · api error: 401 oauth token has expired. please obtain a new token or refresh your existing token.",
                ].contains(value) {
                return true
            }
            guard
                value.hasPrefix("api error: 401 ") || value.hasPrefix("401 "),
                let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end,
                ["", "· please run /login"].contains(text[text.index(after: end)...].split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()),
                let data = String(text[start...end]).data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let error = object["error"] as? [String: Any], error["type"] as? String == "authentication_error",
                let message = error["message"] as? String else { return false }
            return message == "OAuth token has expired. Please obtain a new token or refresh your existing token."
        case "antigravity":
            let prefix = "unauthenticated (code 401): "
            if value.hasPrefix(prefix) {
                value.removeFirst(prefix.count)
            }
            if !value.hasSuffix(".") {
                value.append(".")
            }
            return value == "authentication expired. please log back in."
        default:
            return false
        }
    }
}
