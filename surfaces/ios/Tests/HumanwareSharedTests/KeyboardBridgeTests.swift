import Foundation
import Testing
@testable import HumanwareShared

private func withBridge(_ check: (KeyboardBridge) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try check(KeyboardBridge(folder: root))
}

@Test func keyboardRejectsStaleCancelledAndReplayedRequests() throws {
    try withBridge { bridge in
        let request = KeyboardBridge.Request(.dictate)
        try bridge.begin(request)
        #expect(try bridge.available()?.id == request.id)
        #expect(try bridge.available(at: request.date.addingTimeInterval(45)) == nil)
        #expect(try bridge.available(at: request.date.addingTimeInterval(-1)) == nil)
        try bridge.signal(request.id, cancel: false)
        #expect(try bridge.cancelled(request.id) == false)
        try bridge.report(.text("a private draft"), for: request.id)
        #expect(try bridge.available() == nil)
        try bridge.clear(request.id)
        #expect(try bridge.result(request.id) == nil)
        #expect(try bridge.available() == nil)
        let next = KeyboardBridge.Request(.photo)
        try bridge.begin(next)
        try bridge.report(.text("late"), for: request.id)
        #expect(try bridge.result(next.id) == nil)
        #expect(try bridge.available()?.action == .photo)
        try bridge.signal(next.id, cancel: true)
        #expect(try bridge.available() == nil)
    }
}

@Test func keyboardNotesAreSeparateFromDictation() throws {
    try withBridge { bridge in
        let request = KeyboardBridge.Request(.dictate)
        try bridge.begin(request)
        try bridge.report(.text("not a note"), for: request.id)
        #expect(try bridge.pendingNotes().isEmpty)
        try bridge.saveNote(" inbox only ")
        try bridge.cleanExpired(now: Date().addingTimeInterval(180))
        #expect(try bridge.result(request.id) == nil)
        #expect(try bridge.pendingNotes().map { $0.1.text } == ["inbox only"])
    }
}
