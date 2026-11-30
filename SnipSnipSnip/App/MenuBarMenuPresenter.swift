import AppKit

@MainActor
final class MenuBarMenuPresenter: NSObject {
    struct ApplicationEnvironment {
        var activationPolicy: () -> NSApplication.ActivationPolicy
        var isActive: () -> Bool
        var setActivationPolicy: (NSApplication.ActivationPolicy) -> Bool

        static var live: Self {
            Self(
                activationPolicy: { NSApp.activationPolicy() },
                isActive: { NSApp.isActive },
                setActivationPolicy: { NSApp.setActivationPolicy($0) }
            )
        }
    }

    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private let prepareMenu: () -> Void
    private let presentMenu: (NSMenu, NSStatusBarButton) -> Void
    private let application: ApplicationEnvironment
    private var isPresenting = false

    init(
        statusItem: NSStatusItem,
        menu: NSMenu,
        prepareMenu: @escaping () -> Void,
        presentMenu: ((NSMenu, NSStatusBarButton) -> Void)? = nil,
        application: ApplicationEnvironment = .live
    ) {
        self.statusItem = statusItem
        self.menu = menu
        self.prepareMenu = prepareMenu
        self.application = application
        self.presentMenu = presentMenu ?? { menu, button in
            statusItem.menu = menu
            button.performClick(nil)
        }
        super.init()

        statusItem.menu = nil
        statusItem.button?.target = self
        statusItem.button?.action = #selector(showMenu)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func showMenu() {
        guard !isPresenting else { return }
        isPresenting = true
        // A regular background app's menu cannot join another app's full-screen
        // Space. Enter utility mode before AppKit creates its tracking windows.
        let restoreRegularPolicy = application.activationPolicy() == .regular
            && !application.isActive()
            && application.setActivationPolicy(.accessory)
        // Return the original status-button event to the system before tracking.
        DispatchQueue.main.async {
            self.trackMenu(restoreRegularPolicy: restoreRegularPolicy)
        }
    }

    private func trackMenu(restoreRegularPolicy: Bool) {
        defer {
            statusItem.menu = nil
            statusItem.button?.highlight(false)
            isPresenting = false
            if restoreRegularPolicy, application.activationPolicy() == .accessory {
                _ = application.setActivationPolicy(.regular)
            }
        }
        guard let button = statusItem.button else { return }

        // Finish all structural updates before handing the menu to AppKit.
        prepareMenu()
        button.highlight(true)
        presentMenu(menu, button)
    }
}
