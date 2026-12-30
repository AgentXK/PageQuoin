import Foundation

/// A window's jump history holds locations, never documents or their contents.
struct SourceNavigation {
    struct Location: Equatable {
        let file: URL
        let position: ProjectHistory.EditorPosition?
        var selectionLength = 0

        func matches(_ other: Location) -> Bool {
            file == other.file && position?.caretOffset == other.position?.caretOffset
                && selectionLength == other.selectionLength
        }
    }

    enum Direction { case back, forward, reopen }
    private var back: [Location] = []
    private var forward: [Location] = []
    private var closed: [Location] = []
    private(set) var restoring = false

    func canGo(_ direction: Direction) -> Bool {
        guard !restoring else { return false }
        switch direction {
        case .back: return !back.isEmpty
        case .forward: return !forward.isEmpty
        case .reopen: return !closed.isEmpty
        }
    }

    private static func push(_ location: Location, onto stack: inout [Location]) {
        if stack.last?.matches(location) == true { stack.removeLast() }
        stack.append(location)
        if stack.count > 64 { stack.removeFirst() }
    }

    mutating func rememberJump(from origin: Location?, to destination: Location?) {
        guard !restoring, let origin, let destination, !origin.matches(destination) else { return }
        Self.push(origin, onto: &back)
        forward.removeAll()
    }

    mutating func rememberClosed(_ location: Location) {
        didOpen(location.file)
        Self.push(location, onto: &closed)
    }

    mutating func didOpen(_ file: URL) {
        closed.removeAll { $0.file == file }
    }

    mutating func begin(_ direction: Direction, from current: Location?, in root: URL) -> Location? {
        while canGo(direction) {
            let next: Location
            switch direction {
            case .back: next = back.removeLast()
            case .forward: next = forward.removeLast()
            case .reopen: next = closed.removeLast()
            }
            guard current?.matches(next) != true,
                  ProjectHistory.projectFile(next.file, in: root) != nil else { continue }
            restoring = true
            return next
        }
        return nil
    }

    mutating func finish(_ direction: Direction, from origin: Location?, succeeded: Bool) {
        restoring = false
        guard succeeded, let origin else { return }
        switch direction {
        case .back: Self.push(origin, onto: &forward)
        case .forward: Self.push(origin, onto: &back)
        case .reopen:
            Self.push(origin, onto: &back)
            forward.removeAll()
        }
    }
}
