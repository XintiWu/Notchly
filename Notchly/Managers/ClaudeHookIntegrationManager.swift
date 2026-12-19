//
//  ClaudeHookIntegrationManager.swift
//  Notchly
//
//  Created by n0xbyte on 25.03.2026.
//

import Foundation
import Combine

@MainActor
final class ClaudeHookIntegrationManager: ObservableObject {
    @Published private(set) var installState: AgentHookInstallState = .unknown

    private let fileManager = FileManager.default

    var isInstalled: Bool {
        if case .installed = installState {
            return true
        }
        return false
    }

    var configPreview: String {
        """
        {
          "hooks": {
            "PermissionRequest": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(permissionHookCommand))", "timeout": \(Self.permissionHookTimeout) }]
            }],
            "Notification": [{
              "matcher": "permission_prompt",
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(approvalHookCommand))" }]
            }, {
              "matcher": "idle_prompt",
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(waitingHookCommand))" }]
            }],
            "Stop": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(completedHookCommand))" }]
            }],
            "StopFailure": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(failedHookCommand))" }]
            }],
            "PreToolUse": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(approvedHookCommand))" }]
            }],
            "PostToolUse": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(approvedHookCommand))" }]
            }],
            "UserPromptSubmit": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(approvedHookCommand))" }]
            }],
            "SessionEnd": [{
              "hooks": [{ "type": "command", "command": "\(jsonPreviewCommand(approvedHookCommand))" }]
            }]
          }
        }
        """
    }

    func refreshStatus() {
        installState = isHookInstalled() ? .installed : .notInstalled
    }

    func install() {
        installState = .installing

        do {
            try installHookScript()
            try updateClaudeConfig()
            refreshStatus()
        } catch {
            installState = .failed(error.localizedDescription)
        }
    }

    /// Rewrites an earlier install so it picks up the current hook script and handlers.
    func upgradeIfInstalledEarlier() {
        guard fileManager.fileExists(atPath: hookScriptURL.path), !isHookInstalled() else {
            refreshStatus()
            return
        }
        install()
    }

    private func installHookScript() throws {
        try fileManager.createDirectory(
            at: hookDirectoryURL,
            withIntermediateDirectories: true
        )

        try hookScript.write(to: hookScriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: hookScriptURL.path
        )
    }

    private func updateClaudeConfig() throws {
        try fileManager.createDirectory(
            at: claudeConfigDirectoryURL,
            withIntermediateDirectories: true
        )

        var config = try loadConfig()
        var hooks = try hooksObject(from: config)
        hooks = try removingManagedHandlers(from: hooks)

        try appendHandler(
            eventName: "PermissionRequest",
            command: permissionHookCommand,
            timeout: Self.permissionHookTimeout,
            to: &hooks
        )
        try appendHandler(
            eventName: "Notification",
            matcher: "permission_prompt",
            command: approvalHookCommand,
            to: &hooks
        )
        try appendHandler(
            eventName: "Notification",
            matcher: "idle_prompt",
            command: waitingHookCommand,
            to: &hooks
        )
        try appendHandler(eventName: "Stop", command: completedHookCommand, to: &hooks)
        try appendHandler(eventName: "StopFailure", command: failedHookCommand, to: &hooks)
        try appendHandler(eventName: "PreToolUse", command: approvedHookCommand, to: &hooks)
        try appendHandler(eventName: "PostToolUse", command: approvedHookCommand, to: &hooks)
        try appendHandler(eventName: "PermissionDenied", command: approvedHookCommand, to: &hooks)
        try appendHandler(eventName: "UserPromptSubmit", command: approvedHookCommand, to: &hooks)
        try appendHandler(eventName: "SessionEnd", command: approvedHookCommand, to: &hooks)

        config["hooks"] = hooks
        let data = try JSONSerialization.data(
            withJSONObject: config,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: claudeConfigURL, options: .atomic)
    }

    private func loadConfig() throws -> [String: Any] {
        guard fileManager.fileExists(atPath: claudeConfigURL.path) else {
            return [:]
        }

        let data = try Data(contentsOf: claudeConfigURL)
        guard !data.isEmpty else { return [:] }

        let object = try JSONSerialization.jsonObject(with: data)
        guard let config = object as? [String: Any] else {
            throw ClaudeHookIntegrationError.invalidRootObject
        }
        return config
    }

    private func hooksObject(from config: [String: Any]) throws -> [String: Any] {
        guard let existingHooks = config["hooks"] else { return [:] }
        guard let hooks = existingHooks as? [String: Any] else {
            throw ClaudeHookIntegrationError.invalidHooksObject
        }
        return hooks
    }

    private func removingManagedHandlers(from hooks: [String: Any]) throws -> [String: Any] {
        var updatedHooks = hooks

        for (eventName, value) in hooks {
            guard let groups = value as? [[String: Any]] else {
                throw ClaudeHookIntegrationError.invalidEvent(eventName)
            }

            let keptGroups = groups.compactMap { group -> [String: Any]? in
                guard let handlers = group["hooks"] as? [[String: Any]] else {
                    return group
                }

                let keptHandlers = handlers.filter { handler in
                    guard let command = handler["command"] as? String else { return true }
                    return !command.contains(hookScriptURL.path)
                }

                guard !keptHandlers.isEmpty else { return nil }
                var updatedGroup = group
                updatedGroup["hooks"] = keptHandlers
                return updatedGroup
            }

            updatedHooks[eventName] = keptGroups
        }

        return updatedHooks
    }

    private func appendHandler(
        eventName: String,
        matcher: String? = nil,
        command: String,
        timeout: Int? = nil,
        to hooks: inout [String: Any]
    ) throws {
        var groups: [[String: Any]] = []
        if let existingGroups = hooks[eventName] {
            guard let parsedGroups = existingGroups as? [[String: Any]] else {
                throw ClaudeHookIntegrationError.invalidEvent(eventName)
            }
            groups = parsedGroups
        }

        var handler: [String: Any] = [
            "type": "command",
            "command": command
        ]
        if let timeout {
            handler["timeout"] = timeout
        }
        var group: [String: Any] = [
            "hooks": [handler]
        ]
        if let matcher {
            group["matcher"] = matcher
        }

        groups.append(group)
        hooks[eventName] = groups
    }

    private func isHookInstalled() -> Bool {
        guard fileManager.isExecutableFile(atPath: hookScriptURL.path),
              let data = try? Data(contentsOf: claudeConfigURL),
              let object = try? JSONSerialization.jsonObject(with: data),
              let config = object as? [String: Any],
              let hooks = config["hooks"] as? [String: Any] else {
            return false
        }

        return containsHandler(in: hooks, eventName: "PermissionRequest", command: permissionHookCommand) &&
            containsHandler(in: hooks, eventName: "Notification", matcher: "permission_prompt", command: approvalHookCommand) &&
            containsHandler(in: hooks, eventName: "Notification", matcher: "idle_prompt", command: waitingHookCommand) &&
            containsHandler(in: hooks, eventName: "Stop", command: completedHookCommand) &&
            containsHandler(in: hooks, eventName: "StopFailure", command: failedHookCommand) &&
            containsHandler(in: hooks, eventName: "PreToolUse", command: approvedHookCommand) &&
            containsHandler(in: hooks, eventName: "PostToolUse", command: approvedHookCommand) &&
            containsHandler(in: hooks, eventName: "PermissionDenied", command: approvedHookCommand) &&
            containsHandler(in: hooks, eventName: "UserPromptSubmit", command: approvedHookCommand) &&
            containsHandler(in: hooks, eventName: "SessionEnd", command: approvedHookCommand)
    }

    private func containsHandler(
        in hooks: [String: Any],
        eventName: String,
        matcher: String? = nil,
        command: String
    ) -> Bool {
        guard let groups = hooks[eventName] as? [[String: Any]] else { return false }

        return groups.contains { group in
            if let matcher, group["matcher"] as? String != matcher {
                return false
            }

            guard let handlers = group["hooks"] as? [[String: Any]] else { return false }
            return handlers.contains { handler in
                handler["type"] as? String == "command" && handler["command"] as? String == command
            }
        }
    }

    private var completedHookCommand: String {
        "\"\(hookScriptURL.path)\" completed"
    }

    private var failedHookCommand: String {
        "\"\(hookScriptURL.path)\" failed"
    }

    /// How long the hook waits for an answer from the island before the terminal prompt takes over.
    static let permissionWaitSeconds = 120
    /// Claude Code's own limit for the hook, a little longer than the wait.
    static let permissionHookTimeout = permissionWaitSeconds + 30

    private var permissionHookCommand: String {
        "\"\(hookScriptURL.path)\" permission"
    }

    private var approvalHookCommand: String {
        "\"\(hookScriptURL.path)\" approval"
    }

    private var waitingHookCommand: String {
        "\"\(hookScriptURL.path)\" waiting"
    }

    private var approvedHookCommand: String {
        "\"\(hookScriptURL.path)\" approved"
    }

    private func jsonPreviewCommand(_ command: String) -> String {
        command.replacingOccurrences(of: "\"", with: "\\\"")
    }

    private var hookScript: String {
        """
#!/bin/sh
set -eu

event_type="${1:-completed}"
events_dir="$HOME/Library/Application Support/Notchly"
events_file="$events_dir/agent-events.jsonl"

mkdir -p "$events_dir"

if [ "$event_type" = "permission" ]; then
  approvals_dir="$events_dir/approvals"
  ready_pid="$(cat "$approvals_dir/ready" 2>/dev/null || true)"
  if [ -z "$ready_pid" ] || ! kill -0 "$ready_pid" 2>/dev/null; then
    exit 0
  fi

  request_id="$$-$(date +%s)"
  request="$approvals_dir/requests/$request_id.json"
  response="$approvals_dir/responses/$request_id.json"
  mkdir -p "$approvals_dir/requests" "$approvals_dir/responses"
  trap 'rm -f "$request" "$request.tmp"' EXIT
  trap 'exit 0' HUP INT TERM

  cat > "$request.tmp"
  mv "$request.tmp" "$request"

  ticks=0
  max_ticks=$((\(Self.permissionWaitSeconds) * 4))
  while [ "$ticks" -lt "$max_ticks" ]; do
    if [ -f "$response" ]; then
      cat "$response"
      rm -f "$response"
      exit 0
    fi
    [ -f "$request" ] || exit 0
    kill -0 "$ready_pid" 2>/dev/null || exit 0
    sleep 0.25
    ticks=$((ticks + 1))
  done
  exit 0
fi

case "$event_type" in
  completed|stop)
    type="completed"
    title="Task completed"
    message="Claude Code finished"
    ;;
  failed|stop_failure)
    type="failed"
    title="Task failed"
    message="Claude Code failed"
    ;;
  approval|notification|permission_prompt)
    type="access_request"
    title="Need approval"
    message="Claude Code terminal session needs approval"
    ;;
  waiting|idle_prompt)
    type="waiting"
    title="Waiting for input"
    message="Claude Code terminal session is waiting"
    ;;
  approved|clear|pre_tool_use|post_tool_use|permission_denied|user_prompt_submit|session_end)
    type="clear"
    title=""
    message=""
    ;;
  *)
    type="completed"
    title="Task completed"
    message="Claude Code finished"
    ;;
esac

printf '{"source":"claude","type":"%s","title":"%s","message":"%s","ttl":3}\\n' "$type" "$title" "$message" >> "$events_file"
"""
    }

    private var claudeConfigDirectoryURL: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
    }

    private var claudeConfigURL: URL {
        claudeConfigDirectoryURL.appendingPathComponent("settings.json")
    }

    private var hookDirectoryURL: URL {
        fileManager
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notchly", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
    }

    private var hookScriptURL: URL {
        hookDirectoryURL.appendingPathComponent("notchly-claude-hook")
    }
}

private enum ClaudeHookIntegrationError: LocalizedError {
    case invalidRootObject
    case invalidHooksObject
    case invalidEvent(String)

    var errorDescription: String? {
        switch self {
        case .invalidRootObject:
            return "Claude settings must contain a JSON object."
        case .invalidHooksObject:
            return "The hooks value in Claude settings must be a JSON object."
        case .invalidEvent(let eventName):
            return "The Claude hook event \(eventName) must contain an array."
        }
    }
}
