import Foundation

nonisolated struct AppStoreReviewLink {
    let title: String
    let url: URL
}

nonisolated enum AppLinks {
    static func appStoreReview(for capabilities: AppCapabilitySnapshot) -> AppStoreReviewLink? {
#if APP_STORE_BUILD || DEBUG
        guard capabilities.buildTarget == .release, capabilities.isEnabled(.appStoreReviews) else { return nil }
        return AppStoreReviewLink(
            title: String(localized: "Rate SnipSnipSnip on the App Store"),
            url: URL(string: "https://apps.apple.com/app/id6761775175?action=write-review")!
        )
#else
        return nil
#endif
    }

    static let feedback = URL(string: "https://www.oontz.com/contact/")!
    static let website = URL(string: "https://www.oontz.com")!
    static let snipSnipSnipProduct = URL(string: "https://www.oontz.com/apps/snipsnipsnip/")!
    static let privacyPolicy = URL(string: "https://www.oontz.com/apps/snipsnipsnip/privacy")!
    static let support = URL(string: "https://www.oontz.com/apps/snipsnipsnip/support")!
    static let presentationFeedbackDiscord = URL(string: "https://discord.gg/eaadSfaVgP")!
    static let gitHubRepository = URL(string: "https://github.com/mc-hamster/SnipSnipSnip")!
    static let proGitHubReleases = URL(string: "https://github.com/mc-hamster/SnipSnipSnip/releases")!
    static let proLatestGitHubReleaseAPI = URL(string: "https://api.github.com/repos/mc-hamster/SnipSnipSnip/releases/latest")!
}
