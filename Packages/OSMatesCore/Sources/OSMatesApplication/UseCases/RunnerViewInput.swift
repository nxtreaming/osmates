import Foundation
import OSMatesDomain

// A view's input in the runner: in order within ViewInputQueue's bounds, one item at a time, as the person's, each
// with its deadline and the view's gate down to where it reaches the machine (ADR-0074, ADR-0108, ADR-0174 point 12).
extension VirtualMachineRunner {
    func receiveViewInput(_ view: UUID, _ received: RemoteViewSession.Received) async {
        guard var entry = views[view] else { return }
        switch entry.queue.receive(received.item, bytes: received.bytes, newestMark: received.newestMark) {
        case .accepted:
            views[view] = entry
            guard entry.session.gate.deadline(after: received.item.after).isLive else {
                return await endView(view, .inputStalled)
            }
            deliverNextViewInput(view)
        case .overflow:
            await endView(view, .inputOverflow)
        case .malformed:
            await endView(view, .malformed)
        }
    }

    private func deliverNextViewInput(_ view: UUID) {
        guard var entry = views[view], entry.delivering == nil, let item = entry.queue.next() else { return }
        entry.delivering = Task { [weak self] in await self?.deliver(item, of: view) }
        views[view] = entry
    }

    private enum Delivery {
        case done
        case end(RemoteViewEnd)
    }

    private func deliver(_ item: ViewInputItem, of view: UUID) async {
        let outcome = await delivery(of: item, to: view)
        guard var entry = views[view] else { return }
        switch outcome {
        case .done:
            entry.queue.finished()
            entry.delivering = nil
            views[view] = entry
            entry.session.send(.inputDone(through: entry.queue.doneThrough))
            deliverNextViewInput(view)
        case .end(let end):
            entry.delivering = nil
            views[view] = entry
            await endView(view, end)
        }
    }

    // The epoch and the size are checked before the turn, the deadline before and inside it; the hand-off itself is
    // the machine's, inside the gate.
    private func delivery(of item: ViewInputItem, to view: UUID) async -> Delivery {
        guard let entry = views[view] else { return .done }
        let caller = entry.caller
        let deadline = entry.session.gate.deadline(after: item.after)
        guard deadline.isLive else { return expired(entry) }
        var frame: FrameID?
        if let point = item.input.point {
            guard let shown = try? await withRunningMachine({ try await $0.displayState() }) else { return .done }
            guard point.epoch == shown.frame.epoch, !shown.isResizing else {
                await releaseOutdated(item.input, of: view)
                return .done
            }
            guard point.x < shown.width, point.y < shown.height else { return .end(.malformed) }
            frame = FrameID(epoch: point.epoch, number: shown.frame.number)
        }
        // An up of what the view doesn't hold would lift another caller's.
        switch item.input {
        case .keyUp(let key) where !heldByCallers.keys(heldBy: caller).contains(key): return .done
        case .buttonUp(let button, _) where !heldByCallers.holds(button, by: caller): return .done
        default: break
        }
        if item.input.isPress {
            await personUsedWindow()
        }
        var actions = [item.input.action]
        do {
            if case .text = item.input {
                let layout = await guestLayout(for: actions, by: caller)
                guard deadline.isLive else { return expired(entry) }
                actions = try mapped(actions, on: layout, by: caller)
            }
            let handOff = { [actions] () async throws in
                guard deadline.isLive else { throw InputError.inputExpired }
                for action in actions where !action.isRelease {
                    self.heldByCallers.note(action, by: caller)
                }
                // Not through withRunningMachine, which words an expiry as a failed control.
                guard let machine = self.machine, await machine.isRunning else {
                    throw ServiceError.workerNotReady(self.machineName)
                }
                try await machine.performViewInput(actions, shown: frame, deadline: deadline)
                for action in actions where action.isRelease {
                    self.heldByCallers.note(action, by: caller)
                }
                if let point = actions.last(where: { !$0.points.isEmpty })?.points.last {
                    self.pointer = point
                    self.views[view]?.lastPoint = point
                }
            }
            // A release goes while the machine is paused too, so nothing stays pressed once it runs (ADR-0046).
            if item.input.isPress || item.input.isMove {
                try await withInputTurnWhileRunning(handOff)
            } else {
                try await withInputTurn(handOff)
            }
        } catch InputError.inputExpired {
            return expired(entry)
        } catch {
            // A point the display left, a paused machine or a key the machine lacks: the item is done, not sent.
            log("A view's input was not sent: \(error)")
        }
        return .done
    }

    // A deadline that passed while the view is open ends it; a closed gate's view has ended already.
    private func expired(_ entry: RunnerView) -> Delivery {
        entry.session.gate.isOpen ? .end(.inputStalled) : .done
    }

    // An up of another epoch, or one made during a resize, lifts the button where the view last put the pointer, and
    // only when no other caller holds it; the rest of such input goes nowhere (ADR-0174 point 12).
    private func releaseOutdated(_ input: RemoteInput, of view: UUID) async {
        guard case .buttonUp(let button, _) = input, let entry = views[view],
            heldByCallers.holds(button, by: entry.caller)
        else { return }
        await withInputTurn {
            guard heldByCallers.end(button, by: entry.caller) else { return }
            let place = views[view]?.lastPoint ?? pointer ?? DisplayPoint(x: 0, y: 0)
            try? await send([await fitted(.buttonUp(button, at: place))])
        }
    }
}

extension InputAction {
    var isRelease: Bool {
        switch self {
        case .keyUp, .buttonUp: true
        default: false
        }
    }
}
