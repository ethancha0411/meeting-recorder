#if TESTING
import SwiftUI
import AppKit

// Only this target shadows the app/window boundaries. AppMain.swift itself is compiled
// unchanged; the normal app build still checks it against the real AppKit and SwiftUI APIs.
@MainActor protocol NSApplicationDelegate: NSObjectProtocol {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply
}

@MainActor final class NSApplication {
    typealias TerminateReply = AppKit.NSApplication.TerminateReply
    static let shared = NSApplication()
    var delegate: NSApplicationDelegate?
    var replies: [Bool] = []
    var terminationResults: [TerminateReply] = []
    var onReply: (() -> Void)?
    func reply(toApplicationShouldTerminate allow: Bool) {
        replies.append(allow)
        onReply?()
    }
    func terminate(_ sender: Any?) {
        if let delegate { terminationResults.append(delegate.applicationShouldTerminate(self)) }
    }
    func reset() {
        delegate = nil; replies = []; terminationResults = []; onReply = nil
    }
}

@propertyWrapper @MainActor struct NSApplicationDelegateAdaptor<Delegate: NSObject & NSApplicationDelegate> {
    let wrappedValue: Delegate
    init(_ type: Delegate.Type) {
        wrappedValue = type.init()
        NSApplication.shared.delegate = wrappedValue
    }
}

@MainActor extension MenuModel {
    static var appMainModel: MenuModel!
    static func production() -> MenuModel { appMainModel }
}

@MainActor struct RecorderMenu: View {
    static var quit: (() -> Void)?
    init(model: MenuModel, quit: @escaping () -> Void) { Self.quit = quit }
    var body: some View { EmptyView() }
}

@MainActor struct MenuBarExtra<Content: View, Label: View>: Scene {
    init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        _ = content(); _ = label()
    }
    func menuBarExtraStyle(_ style: WindowMenuBarExtraStyle) -> Self { self }
    var body: some Scene { SwiftUI.MenuBarExtra { EmptyView() } label: { EmptyView() } }
}
#endif
