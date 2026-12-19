//
//  ClaudeApprovalBroker.swift
//  Notchly
//
//  Lets Claude Code permission prompts be answered from the island.
//
//  The Claude Code PermissionRequest hook (see ClaudeHookIntegrationManager) copies the
//  request JSON it gets on stdin into `approvals/requests/<pid>-<n>.json` and waits.
//  This broker shows each request, and answers it by writing the hook's stdout JSON to
//  `approvals/responses/<same name>`. Removing the request file instead tells the hook
//  to exit without a decision, so Claude Code falls back to its own terminal prompt.
//  The hook only waits while `approvals/ready` names a running process, so nothing
//  blocks when the app is not running.
//

import Foundation
import Combine
import Darwin

struct ClaudeApprovalRequest: Identifiable, Equatable {
    let id: String
    let hookPID: pid_t
    let sessionID: String
    let projectName: String
    let toolName: String
    /// The main thing the tool will act on: a command, a file path, a URL.
    let subject: String
    /// Claude Code's own permission suggestions as JSON, re-scoped to this session.
    let sessionPermissionUpdatesJSON: Data?
    let receivedAt: Date

    var canAllowForSession: Bool { sessionPermissionUpdatesJSON != nil }
}

enum ClaudeApprovalDecision {
    case allow
    case allowForSession
    case deny
    /// Answer in the terminal instead: the hook exits without a decision.
    case askInTerminal
}

@MainActor
final class ClaudeApprovalBroker: ObservableObject {
    @Published private(set) var requests: [ClaudeApprovalRequest] = []

    private let fileManager = FileManager.default
    private let baseURL: URL
    private var directorySource: DispatchSourceFileSystemObject?
    private var sweepTask: Task<Void, Never>?

    init(baseURL: URL? = nil) {
        self.baseURL = baseURL ?? Self.defaultBaseURL
    }

    nonisolated static var defaultBaseURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchly", isDirectory: true)
            .appendingPathComponent("approvals", isDirectory: true)
    }

    var requestsURL: URL { baseURL.appendingPathComponent("requests", isDirectory: true) }
    var responsesURL: URL { baseURL.appendingPathComponent("responses", isDirectory: true) }
    var readyURL: URL { baseURL.appendingPathComponent("ready") }

    func start() {
        guard directorySource == nil else { return }

        do {
            try fileManager.createDirectory(at: requestsURL, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: responsesURL, withIntermediateDirectories: true)
            removeContents(of: responsesURL)
            try "\(getpid())\n".write(to: readyURL, atomically: true, encoding: .utf8)
        } catch {
            return
        }

        let descriptor = open(requestsURL.path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .delete, .rename],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.reload() }
            }
            source.setCancelHandler { close(descriptor) }
            directorySource = source
            source.resume()
        }

        // Catches hooks that Claude Code cancelled or that timed out, whose files stay behind.
        sweepTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.reload()
            }
        }

        reload()
    }

    func stop() {
        directorySource?.cancel()
        directorySource = nil
        sweepTask?.cancel()
        sweepTask = nil
        try? fileManager.removeItem(at: readyURL)
        requests = []
    }

    func respond(to request: ClaudeApprovalRequest, with decision: ClaudeApprovalDecision) {
        let requestURL = requestsURL.appendingPathComponent("\(request.id).json")

        if let output = Self.hookOutput(for: decision, request: request),
           let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]) {
            let responseURL = responsesURL.appendingPathComponent("\(request.id).json")
            try? data.write(to: responseURL, options: .atomic)
        } else {
            try? fileManager.removeItem(at: requestURL)
        }

        requests.removeAll { $0.id == request.id }
    }

    /// The JSON the hook prints for Claude Code, or nil to let the terminal prompt decide.
    static func hookOutput(
        for decision: ClaudeApprovalDecision,
        request: ClaudeApprovalRequest
    ) -> [String: Any]? {
        let decisionObject: [String: Any]
        switch decision {
        case .allow:
            decisionObject = ["behavior": "allow"]
        case .allowForSession:
            guard let json = request.sessionPermissionUpdatesJSON,
                  let updates = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]] else {
                decisionObject = ["behavior": "allow"]
                break
            }
            decisionObject = ["behavior": "allow", "updatedPermissions": updates]
        case .deny:
            decisionObject = [
                "behavior": "deny",
                "message": "The user denied this from the Notchly island."
            ]
        case .askInTerminal:
            return nil
        }

        return [
            "hookSpecificOutput": [
                "hookEventName": "PermissionRequest",
                "decision": decisionObject
            ]
        ]
    }

    func reload() {
        let urls = (try? fileManager.contentsOfDirectory(
            at: requestsURL,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var next: [ClaudeApprovalRequest] = []
        for url in urls where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard let pid = Self.hookPID(fromRequestID: id), Self.isProcessRunning(pid) else {
                try? fileManager.removeItem(at: url)
                continue
            }
            // Already answered: the hook removes both files once it reads the response.
            if fileManager.fileExists(atPath: responsesURL.appendingPathComponent(url.lastPathComponent).path) {
                continue
            }
            if let existing = requests.first(where: { $0.id == id }) {
                next.append(existing)
                continue
            }
            guard let data = try? Data(contentsOf: url) else { continue }
            let receivedAt = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            if let request = Self.parse(data, id: id, hookPID: pid, receivedAt: receivedAt) {
                next.append(request)
            }
        }

        next.sort { $0.receivedAt < $1.receivedAt }
        if next != requests {
            requests = next
        }
    }

    static func parse(_ data: Data, id: String, hookPID: pid_t, receivedAt: Date) -> ClaudeApprovalRequest? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let toolName = object["tool_name"] as? String ?? "Tool"
        let toolInput = object["tool_input"] as? [String: Any] ?? [:]
        let cwd = object["cwd"] as? String ?? ""
        let projectName = cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent

        let suggestions = object["permission_suggestions"] as? [[String: Any]] ?? []
        // Never write the user's settings files from the island: keep every update to this session.
        let sessionUpdates: [[String: Any]] = suggestions.map { suggestion in
            var updated = suggestion
            updated["destination"] = "session"
            return updated
        }
        let sessionUpdatesJSON = sessionUpdates.isEmpty
            ? nil
            : try? JSONSerialization.data(withJSONObject: sessionUpdates, options: [.sortedKeys])

        return ClaudeApprovalRequest(
            id: id,
            hookPID: hookPID,
            sessionID: object["session_id"] as? String ?? "",
            projectName: projectName,
            toolName: toolName,
            subject: relativeToProject(subject(toolName: toolName, input: toolInput), cwd: cwd),
            sessionPermissionUpdatesJSON: sessionUpdatesJSON,
            receivedAt: receivedAt
        )
    }

    /// Shortens a path inside the project to one relative to it, so the island shows the part that matters.
    static func relativeToProject(_ subject: String, cwd: String) -> String {
        guard !cwd.isEmpty else { return subject }
        let root = cwd.hasSuffix("/") ? cwd : cwd + "/"
        guard subject.hasPrefix(root), subject.count > root.count else { return subject }
        return String(subject.dropFirst(root.count))
    }

    static func subject(toolName: String, input: [String: Any]) -> String {
        for key in ["command", "file_path", "notebook_path", "url", "pattern", "path", "query", "prompt", "description"] {
            if let value = input[key] as? String, !value.isEmpty {
                return value
            }
        }

        guard !input.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return toolName
        }
        return text
    }

    /// Request files are named `<hook pid>-<anything>.json`.
    static func hookPID(fromRequestID id: String) -> pid_t? {
        guard let prefix = id.split(separator: "-").first else { return nil }
        return pid_t(prefix)
    }

    private static func isProcessRunning(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }


    private func removeContents(of directory: URL) {
        let urls = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in urls {
            try? fileManager.removeItem(at: url)
        }
    }
}
