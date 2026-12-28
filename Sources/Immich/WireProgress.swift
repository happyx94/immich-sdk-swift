#if canImport(Darwin)
    import Foundation

    /// Links progress uploads to the URLSession tasks that send them, so progress can follow the bytes the system has
    /// actually sent instead of the bytes read from the file.
    ///
    /// `URLSessionTransport` creates its task out of reach, so the link is made when the session delegate hears about
    /// a new task: a `POST` to `/assets` whose `x-immich-checksum` header matches exactly one waiting upload. Uploads
    /// without a checksum, or with the same checksum as another waiting upload, can't be told apart from other
    /// uploads on the session and keep progress from reading the file. Only sessions whose delegate is
    /// ``CredentialStrippingRedirectDelegate`` report here, which includes ``ImmichAPI/redirectSafeSession`` and so
    /// the default transport.
    final class WireProgressRegistry: @unchecked Sendable {
        static let shared = WireProgressRegistry()

        private struct Link {
            weak var task: URLSessionTask?
            let gate: ProgressGate
        }

        private let lock = NSLock()
        /// Uploads waiting for their task.
        private var waiting: [ObjectIdentifier: ProgressGate] = [:]
        /// Linked uploads, keyed by task. Removed when the upload unregisters.
        private var links: [ObjectIdentifier: Link] = [:]
        /// The task each linked upload is keyed under, keyed by gate.
        private var taskOfGate: [ObjectIdentifier: ObjectIdentifier] = [:]
        private var linkTotal = 0

        /// Uploads linked to a task so far. For tests.
        var linkCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return linkTotal
        }

        /// Starts looking for `gate`'s task. Gates without a checksum are never linked.
        func register(_ gate: ProgressGate) {
            guard gate.checksum != nil else { return }
            lock.lock()
            waiting[ObjectIdentifier(gate)] = gate
            lock.unlock()
        }

        /// Forgets `gate`, linked or not. Called when its upload call ends.
        func unregister(_ gate: ProgressGate) {
            let id = ObjectIdentifier(gate)
            lock.lock()
            waiting[id] = nil
            if let task = taskOfGate.removeValue(forKey: id) { links[task] = nil }
            lock.unlock()
        }

        func taskCreated(_ task: URLSessionTask) {
            lock.lock()
            // `path` drops percent-encoding and a trailing slash; the generated request uses a plain `/assets`.
            guard !waiting.isEmpty, let request = task.originalRequest, request.httpMethod == "POST",
                request.url?.path.hasSuffix("/assets") == true,
                let checksum = request.value(forHTTPHeaderField: "x-immich-checksum")
            else {
                lock.unlock()
                return
            }
            let matches = waiting.values.filter { $0.checksum == checksum }
            guard matches.count == 1, let gate = matches.first else {
                lock.unlock()
                return
            }
            let gateID = ObjectIdentifier(gate)
            let taskID = ObjectIdentifier(task)
            waiting[gateID] = nil
            links[taskID] = Link(task: task, gate: gate)
            taskOfGate[gateID] = taskID
            linkTotal += 1
            lock.unlock()
            gate.link()
        }

        func bytesSent(_ task: URLSessionTask, total: Int64) {
            lock.lock()
            let link = links[ObjectIdentifier(task)]
            lock.unlock()
            // The identity check guards against a stale entry for a task at a reused address.
            guard let link, link.task === task else { return }
            link.gate.reportWire(total)
        }
    }
#endif
