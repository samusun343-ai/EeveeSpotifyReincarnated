import Foundation
import UIKit
import ObjectiveC

// Read-only probe for the service-resolution route to the create
// menu's state manager and to the shared link dispatcher, following
// the procedure in work-createmenu-analysis/orchestrator-probe-spec.md
// (Spotify 9.2.4, instruction-level). Stage 1: walk the chain
// AppDelegate → ApplicationManager → SPTServiceOrchestrator →
// ServiceScopeManager → (only when a manager's own registration
// records affirmatively show the API) the service instance, reading
// values and logging every hop. It never calls the state setter and
// never provides a service whose registration is not confirmed,
// because provideServiceForAPI: asserts on unregistered APIs and
// serviceProviderForScope: fatals on scopes not taken from the live
// scopes list — both failure modes are avoided by construction here.
enum ServiceResolutionProbe {
    private static var didSchedule = false
    private static var runCount = 0

    static func schedule() {
        guard !didSchedule else { return }
        didSchedule = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { run() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { run() }
    }

    // MARK: - msgSend helpers (signatures per probe spec §3)

    private typealias Send0 = @convention(c) (AnyObject, Selector) -> AnyObject?
    private typealias Send1 = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
    private typealias BoolSend0 = @convention(c) (AnyObject, Selector) -> Bool
    private typealias BoolSend1 = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
    private typealias ClassSend0 = @convention(c) (AnyClass, Selector) -> AnyObject?

    // IMPs are fetched through class_getMethodImplementation and
    // called through their exact signatures (objc_msgSend itself is
    // a variadic C function and not directly referenceable in Swift).
    private static func send0(_ object: AnyObject, _ selector: String) -> AnyObject? {
        let sel = NSSelectorFromString(selector)
        guard object.responds(to: sel) else { return nil }
        let imp = class_getMethodImplementation(type(of: object), sel)
        return unsafeBitCast(imp, to: Send0.self)(object, sel)
    }

    private static func send1(_ object: AnyObject, _ selector: String, _ argument: AnyObject) -> AnyObject? {
        let sel = NSSelectorFromString(selector)
        guard object.responds(to: sel) else { return nil }
        let imp = class_getMethodImplementation(type(of: object), sel)
        return unsafeBitCast(imp, to: Send1.self)(object, sel, argument)
    }

    private static func boolSend0(_ object: AnyObject, _ selector: String) -> Bool? {
        let sel = NSSelectorFromString(selector)
        guard object.responds(to: sel) else { return nil }
        let imp = class_getMethodImplementation(type(of: object), sel)
        return unsafeBitCast(imp, to: BoolSend0.self)(object, sel)
    }

    private static func boolSend1(_ object: AnyObject, _ selector: String, _ argument: AnyObject) -> Bool? {
        let sel = NSSelectorFromString(selector)
        guard object.responds(to: sel) else { return nil }
        let imp = class_getMethodImplementation(type(of: object), sel)
        return unsafeBitCast(imp, to: BoolSend1.self)(object, sel, argument)
    }

    private static func classSend0(_ cls: AnyClass, _ selector: String) -> AnyObject? {
        let sel = NSSelectorFromString(selector)
        guard cls.responds(to: sel), let metaclass = object_getClass(cls) else { return nil }
        let imp = class_getMethodImplementation(metaclass, sel)
        return unsafeBitCast(imp, to: ClassSend0.self)(cls, sel)
    }

    // MARK: - Stored-value reading (Mirror: no ObjC assumptions)

    private static func storedValue(_ label: String, of object: Any) -> Any? {
        var mirror: Mirror? = Mirror(reflecting: object)
        while let current = mirror {
            if let child = current.children.first(where: { $0.label == label }) {
                return child.value
            }
            mirror = current.superclassMirror
        }
        return nil
    }

    private static func className(of object: Any?) -> String {
        guard let object else { return "nil" }
        return NSStringFromClass(type(of: object as AnyObject))
    }

    private static func truncated(_ value: Any?, limit: Int = 280) -> String {
        guard let value else { return "nil" }
        let text = String(describing: value)
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    // All leaf descriptions in a value's Mirror tree — used to pull
    // identifiers (type names, ObjectIdentifier strings) out of the
    // opaque _apiType token so registration records can be matched
    // against it exactly instead of by substring luck.
    private static func mirrorIdentifiers(of value: Any, depth: Int = 3) -> [String] {
        var out: [String] = []
        func walk(_ current: Any, _ depth: Int) {
            let text = String(describing: current)
            if text.count <= 160 { out.append(text) }
            guard depth > 0 else { return }
            let mirror = Mirror(reflecting: current)
            for child in mirror.children {
                walk(child.value, depth - 1)
            }
            if let superclass = mirror.superclassMirror {
                for child in superclass.children { walk(child.value, depth - 1) }
            }
        }
        walk(value, depth)
        return out
    }

    private static func mirrorDump(of value: Any, depth: Int = 3) -> String {
        var lines: [String] = []
        func walk(_ current: Any, _ label: String, _ depth: Int) {
            let typeName = String(describing: type(of: current))
            let text = String(describing: current)
            lines.append("\(label): \(typeName) = \(text.count > 120 ? String(text.prefix(120)) + "…" : text)")
            guard depth > 0 else { return }
            for child in Mirror(reflecting: current).children {
                walk(child.value, label + "." + (child.label ?? "?"), depth - 1)
            }
        }
        walk(value, "token", depth)
        return lines.joined(separator: " | ")
    }

    // The (apiType, id) pairs keying a scope manager's records.
    // servicesInfo wraps its map in a `serviceTypesMap` child;
    // serviceInstances is the dictionary itself.
    private static func apiKeys(in records: Any?, mapLabel: String?) -> [(api: String, id: String)] {
        guard let records else { return [] }
        let container = mapLabel.flatMap { storedValue($0, of: records) } ?? records
        var out: [(String, String)] = []
        for child in Mirror(reflecting: container).children {
            let pair = Mirror(reflecting: child.value)
            guard let keyChild = pair.children.first else { continue }
            let key = keyChild.value
            let api = storedValue("apiType", of: key).map { String(describing: $0) } ?? String(describing: key)
            let id = storedValue("id", of: key).map { String(describing: $0) } ?? ""
            out.append((api, id))
        }
        return out
    }

    private static func log(_ message: String) {
        eeveeLog("[EeveeSpotify][ServiceProbe] %@", message)
    }

    // MARK: - The walk

    static func run() {
        runCount += 1
        let run = runCount
        guard let delegate = UIApplication.shared.delegate as? AnyObject else {
            log("run \(run): no app delegate")
            return
        }
        let delegateClass = NSStringFromClass(type(of: delegate))
        guard let manager = storedValue("manager", of: delegate) as? AnyObject else {
            log("run \(run): delegate \(delegateClass) has no readable manager")
            return
        }
        guard let orchestrator = storedValue("serviceOrchestrator", of: manager) as? AnyObject else {
            log("run \(run): manager \(className(of: manager)) has no readable serviceOrchestrator")
            return
        }
        guard let scopes = send0(orchestrator, "scopes") as? [AnyObject], !scopes.isEmpty else {
            log("run \(run): orchestrator \(className(of: orchestrator)) returned no scopes")
            return
        }
        // Name each live scope by comparing against the factory-made
        // values (the complete known set, per the spec).
        let scopeClass = NSClassFromString("_TtC28SPTService_ClientServicesKit25__ObjCSpotifyServiceScope")
        var namedScopes: [(scope: AnyObject, name: String, active: Bool)] = []
        for scope in scopes {
            var name = "unknown"
            if let scopeClass {
                for factory in ["legacyZero", "application", "session", "carPlayUnauth", "carPlayAuth"] {
                    if let made = classSend0(scopeClass, factory),
                       (scope as? NSObject)?.isEqual(made) == true {
                        name = factory
                        break
                    }
                }
            }
            let active = boolSend1(orchestrator, "isScopeActive:", scope) ?? false
            namedScopes.append((scope, name, active))
        }
        log("run \(run): scopes: \(namedScopes.map { "\($0.name)(active=\($0.active ? 1 : 0))" }.joined(separator: ", "))")

        guard let platformClass = NSClassFromString("_TtC23CreateMenu_PlatformImpl19PlatformServiceImpl"),
              let dispatchClass = NSClassFromString("_TtC26Navigation_URIDispatchImpl35SPTURIDispatchServiceImplementation") else {
            log("run \(run): service implementation classes not found")
            return
        }
        let platformToken = classSend0(platformClass, "_apiType")
        let dispatchToken = classSend0(dispatchClass, "_apiType")
        log("run \(run): tokens: platform=\(className(of: platformToken)) dispatch=\(className(of: dispatchToken))")
        guard let platformToken else { return }
        let platformIDs = mirrorIdentifiers(of: platformToken)
        let dispatchIDs = dispatchToken.map { mirrorIdentifiers(of: $0) } ?? []
        log("run \(run): platform token structure: \(truncated(mirrorDump(of: platformToken), limit: 900))")

        for entry in namedScopes where entry.active {
            guard let scopeManager = send1(orchestrator, "serviceProviderForScope:", entry.scope) else {
                log("run \(run): scope \(entry.name): no scope manager")
                continue
            }
            // Safe pre-check (spec step 5): enumerate the manager's
            // own registration/instance keys in full and match them
            // against the token's identifiers. (The first probe run
            // searched only a 280-character prefix of the records'
            // descriptions and found nothing — the dictionaries are
            // far longer than that.) Only an affirmative match may
            // proceed to provide; never brute-force scopes.
            let info = storedValue("servicesInfo", of: scopeManager)
            let instances = storedValue("serviceInstances", of: scopeManager)
            let keys = apiKeys(in: info, mapLabel: "serviceTypesMap") + apiKeys(in: instances, mapLabel: nil)
            log("run \(run): scope \(entry.name) manager \(className(of: scopeManager)) keys=\(keys.count): \(truncated(keys.map { $0.api }.joined(separator: "; "), limit: 1500))")
            func matched(_ needle: String, _ identifiers: [String]) -> Bool {
                keys.contains { $0.api.contains(needle) || identifiers.contains($0.id) || identifiers.contains($0.api) }
            }
            if matched("PlatformService", platformIDs) {
                probePlatformService(scopeManager: scopeManager, token: platformToken, scopeName: entry.name, run: run)
            } else {
                log("run \(run): scope \(entry.name): PlatformService not affirmatively registered here; provide skipped (stage 1)")
            }
            if let dispatchToken, matched("URIDispatch", dispatchIDs) {
                probeDispatchService(scopeManager: scopeManager, token: dispatchToken, scopeName: entry.name, run: run)
            }
        }
    }

    private static func probePlatformService(scopeManager: AnyObject, token: AnyObject, scopeName: String, run: Int) {
        guard let service = send1(scopeManager, "provideServiceForAPI:", token) else {
            log("run \(run): scope \(scopeName): provideServiceForAPI:(platform) returned nil")
            return
        }
        log("run \(run): scope \(scopeName): PlatformServiceImpl resolved: \(className(of: service))")
        guard let stateManager = storedValue("stateManager", of: service) as? AnyObject else {
            log("run \(run): PlatformServiceImpl has no readable stateManager")
            return
        }
        let open = boolSend0(stateManager, "isCreateMenuOpen")
        log("run \(run): stateManager \(className(of: stateManager)) isCreateMenuOpen=\(open.map { $0 ? 1 : 0 } ?? -1)")
        if let dispatchService = storedValue("_dispatchService", of: service) as? AnyObject {
            log("run \(run): PlatformServiceImpl._dispatchService: \(className(of: dispatchService))")
        }
    }

    private static func probeDispatchService(scopeManager: AnyObject, token: AnyObject, scopeName: String, run: Int) {
        guard let provider = send1(scopeManager, "provideServiceForAPI:", token) else {
            log("run \(run): scope \(scopeName): provideServiceForAPI:(dispatch) returned nil")
            return
        }
        log("run \(run): scope \(scopeName): URIDispatch provider resolved: \(className(of: provider))")
        // The provider's getter force-unwraps its stored dispatcher, so
        // in stage 1 it is only called when a captured dispatcher
        // already proves the stored one exists; the identity check
        // then confirms the getter returns the same shared instance.
        guard let captured = CustomTabs.dispatcher else {
            log("run \(run): no captured dispatcher yet; getter not called (stage 1)")
            return
        }
        guard let fetched = send0(provider, "provideDefaultLinkDispatcher") else {
            log("run \(run): provideDefaultLinkDispatcher returned nil")
            return
        }
        log("run \(run): fetched dispatcher \(className(of: fetched)) identical to captured: \(fetched === captured ? 1 : 0)")
    }
}
