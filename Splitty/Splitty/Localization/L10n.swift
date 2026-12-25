//
//  L10n.swift
//  Splitty
//

import Foundation

/// Tokenized user-facing copy. Keys live in `Localizable.xcstrings`; English is
/// also the `defaultValue` so tests and missing catalog entries still resolve.
enum L10n {
    nonisolated private static var locale: Locale { AppLanguage.currentLocale }

    /// Resolves a catalog entry. Interpolating values into `defaultValue` lets the
    /// localization system pick plural variations and substitutions from the catalog.
    ///
    /// Looked up in the language's own `.lproj` rather than through a
    /// `LocalizedStringResource` naming a locale: that route reads the string table from
    /// disk on every call, and the timeline resolves several strings per row on every
    /// frame it scrolls. A bundle's own table is read once and kept.
    nonisolated static func text(_ key: StaticString, default defaultValue: String.LocalizationValue) -> String {
        let language = AppLanguage.current
        guard let bundle = tables[language] else {
            var resource = LocalizedStringResource(key, defaultValue: defaultValue)
            resource.locale = language.locale
            return String(localized: resource)
        }
        return String(localized: key, defaultValue: defaultValue, bundle: bundle, locale: language.locale)
    }

    /// Each shipped language's compiled catalog, as a bundle whose only localization it is.
    nonisolated private static let tables: [AppLanguage: Bundle] = Dictionary(
        uniqueKeysWithValues: AppLanguage.allCases.compactMap { language in
            Bundle.main.path(forResource: language.rawValue, ofType: "lproj")
                .flatMap(Bundle.init(path:))
                .map { (language, $0) }
        }
    )

    /// printf-style substitution for copy that takes arguments but needs no plural
    /// agreement. Anything with two or more arguments must use positional specifiers
    /// (`%1$@`, `%2$lld`) so translators can reorder them; use `text` for counts.
    nonisolated static func format(
        _ key: StaticString,
        default defaultValue: String.LocalizationValue,
        _ args: CVarArg...
    ) -> String {
        String(format: text(key, default: defaultValue), locale: locale, arguments: args)
    }

    enum Common {
        static var back: String { text("common.back", default: "Back") }
        static var cancel: String { text("common.cancel", default: "Cancel") }
        static var ok: String { text("common.ok", default: "OK") }
        static var save: String { text("common.save", default: "Save") }
        static func tooLong(_ limit: Int) -> String {
            format("common.too_long", default: "Use %lld characters or fewer.", limit)
        }
        static var create: String { text("common.create", default: "Create") }
        static var edit: String { text("common.edit", default: "Edit") }
        static var delete: String { text("common.delete", default: "Delete") }
        static var done: String { text("common.done", default: "Done") }
        static var next: String { text("common.next", default: "Next") }
        static var retry: String { text("common.retry", default: "Retry") }
        static var tryAgain: String { text("common.try_again", default: "Try again") }
        static var you: String { text("common.you", default: "You") }
        static var youLowercase: String { text("common.you_lowercase", default: "you") }
        static var someone: String { text("common.someone", default: "someone") }
        static var member: String { text("common.member", default: "member") }
        static var unknown: String { text("common.unknown", default: "Unknown") }
        static var loading: String { text("common.loading", default: "Loading...") }
        static var updating: String { text("common.updating", default: "Updating") }
        static var today: String { text("common.today", default: "Today") }
        static var yesterday: String { text("common.yesterday", default: "Yesterday") }
        static var date: String { text("common.date", default: "Date") }
    }

    enum Settings {
        static var title: String { text("settings.title", default: "Settings") }
        static var preferences: String { text("settings.preferences", default: "Preferences") }
        static var account: String { text("settings.account", default: "Account") }
        static var appearance: String { text("settings.appearance", default: "Appearance") }
        static var language: String { text("settings.language", default: "Language") }
        static var about: String { text("settings.about", default: "About") }
        static var support: String { text("settings.support", default: "Support") }
        static var privacyPolicy: String { text("settings.privacy_policy", default: "Privacy Policy") }
        static var termsOfUse: String { text("settings.terms_of_use", default: "Terms of Use") }
        static var logOut: String { text("settings.log_out", default: "Log Out") }
        static var logOutConfirm: String {
            text("settings.log_out_confirm", default: "Are you sure you want to log out?")
        }
        static var closeAccount: String { text("settings.close_account", default: "Close account") }
        static var deactivateAccount: String {
            text("settings.deactivate_account", default: "Deactivate account")
        }
        static var deactivateTitle: String {
            text("settings.deactivate_title", default: "Deactivate your account?")
        }
        static var deactivateMessage: String {
            text(
                "settings.deactivate_message",
                default: "You'll be signed out. Sign in again anytime to reactivate. Your groups and balances stay as they are."
            )
        }
        static var deactivate: String { text("settings.deactivate", default: "Deactivate") }
        static var deleteAccount: String { text("settings.delete_account", default: "Delete account") }
        static var deleteTitle: String {
            text("settings.delete_title", default: "Delete your account?")
        }
        static var deleteMessage: String {
            text(
                "settings.delete_message",
                default: "Your profile is deleted permanently. Expenses you shared stay visible to your groups as Removed member. This can't be undone."
            )
        }
        static var accountDeleted: String {
            text("settings.account_deleted", default: "Your account was deleted")
        }
        static var closeAccountFailed: String {
            text("settings.close_account_failed", default: "Couldn't close your account")
        }
    }

    enum Profile {
        static var title: String { text("profile.title", default: "Profile") }
        static var choosePhoto: String { text("profile.choose_photo", default: "Choose photo") }
        static var removePhoto: String { text("profile.remove_photo", default: "Remove photo") }
        static var retryUpload: String { text("profile.retry_upload", default: "Retry upload") }
        static var name: String { text("profile.name", default: "Name") }
        static var emptyName: String { text("profile.empty_name", default: "Name can't be empty.") }
        static var email: String { text("profile.email", default: "Email") }
        static var cropTitle: String { text("profile.crop_title", default: "Crop photo") }
        static var startOver: String { text("profile.start_over", default: "Start over") }
        static var choose: String { text("profile.choose", default: "Choose") }
        static var remove: String { text("profile.remove", default: "Remove") }
        static var removeConfirmation: String {
            text("profile.remove_confirmation", default: "Remove photo?")
        }
        static var removeFallback: String {
            text(
                "profile.remove_fallback",
                default: "Your provider photo or a generated image will be used instead."
            )
        }
        static var keepEditing: String { text("profile.keep_editing", default: "Keep editing") }
        static var discard: String { text("profile.discard", default: "Discard") }
        static var discardConfirmation: String {
            text("profile.discard_confirmation", default: "Discard changes?")
        }
        static var discardWarning: String {
            text("profile.discard_warning", default: "Your name change has not been saved.")
        }
        static var errorTitle: String { text("profile.error_title", default: "Profile error") }
        static var preparing: String { text("profile.preparing", default: "Preparing photo...") }
        static var uploading: String { text("profile.uploading", default: "Uploading photo...") }
        static var updated: String { text("profile.updated", default: "Photo updated") }
        static var invalidImage: String {
            text(
                "profile.invalid_image",
                default: "That photo could not be opened. Choose another one."
            )
        }
        static var preparationFailed: String {
            text(
                "profile.preparation_failed",
                default: "That photo could not be prepared. Try another one."
            )
        }
        static var tooLarge: String {
            text("profile.too_large", default: "That photo is too large to upload.")
        }
    }

    enum Language {
        static var title: String { text("language.title", default: "Language") }
    }

    enum Appearance {
        static var title: String { text("appearance.title", default: "Appearance") }
        static var footer: String {
            text(
                "appearance.footer",
                default: "System follows your device's light and dark appearance."
            )
        }
        static var system: String { text("appearance.system", default: "System") }
        static var light: String { text("appearance.light", default: "Light") }
        static var dark: String { text("appearance.dark", default: "Dark") }
    }

    enum Tabs {
        static var groups: String { text("tabs.groups", default: "Groups") }
        static var settings: String { text("tabs.settings", default: "Settings") }
        static var addExpense: String { text("tabs.add_expense", default: "Add expense") }
    }

    enum Login {
        static var tagline: String { text("login.tagline", default: "Split expenses, settle up.") }
        static var signInGoogle: String { text("login.sign_in_google", default: "Sign in with Google") }
        static var signInApple: String { text("login.sign_in_apple", default: "Sign in with Apple") }
        static var comingSoon: String { text("login.coming_soon", default: "Coming soon") }
        static var devSignIn: String { text("login.dev_sign_in", default: "Dev sign in") }
        /// Markdown: the two bracketed phrases become links to the terms and the policy.
        static func legalNotice(terms: String, privacy: String) -> String {
            format(
                "login.legal_notice",
                default: "By continuing, you agree to the [Terms of Use](%1$@) and acknowledge the [Privacy Policy](%2$@).",
                terms,
                privacy
            )
        }
        static var setupError: String {
            text("login.setup_error", default: "Sign-in isn't set up correctly on this build.")
        }
        static var failed: String { text("login.failed", default: "Sign-in failed. Try again.") }
        static var googleUnverified: String {
            text("login.google_unverified", default: "Google couldn't verify that account. Try again.")
        }
        static var genericError: String {
            text(
                "login.generic_error",
                default: "Something went wrong signing you in. Try again in a moment."
            )
        }
    }

    enum Onboarding {
        static var skip: String { text("onboarding.skip", default: "Skip") }
        static var title: String { text("onboarding.title", default: "Share the cost. Keep it clear.") }
        static var detail: String {
            text("onboarding.detail", default: "Add what someone paid. Splitty shows each person's share and who owes whom.")
        }
        static var continueButton: String { text("onboarding.continue", default: "Continue") }
        static var setupTitle: String { text("onboarding.setup_title", default: "Start with your people") }
        static var setupDetail: String {
            text("onboarding.setup_detail", default: "Create a group for shared expenses, or join one with an invite.")
        }
        static var createGroup: String { text("onboarding.create_group", default: "Create a group") }
        static var joinGroup: String { text("onboarding.join_group", default: "Join a group") }
        static var exampleExpense: String { text("onboarding.example_expense", default: "Coffee for two") }
        static var examplePayer: String { text("onboarding.example_payer", default: "You paid") }
        static var exampleResult: String {
            text("onboarding.example_result", default: "The other person owes you $15.00")
        }
        static var illustration: String {
            text("onboarding.illustration", default: "A $30 coffee expense paid by you is split equally. The other person owes you $15.")
        }
        static var emptyGroupsTitle: String { text("onboarding.empty_groups_title", default: "Start sharing expenses") }
        static var emptyGroupsDetail: String {
            text("onboarding.empty_groups_detail", default: "Create a group or join one to keep track together.")
        }
        static var invitePeople: String { text("onboarding.invite_people", default: "Invite people") }
        static var firstExpenseHint: String {
            text("onboarding.first_expense_hint", default: "Add the first expense, then choose who paid and how to split it.")
        }
        static var balanceHint: String {
            text("onboarding.balance_hint", default: "Balances show who owes whom. Record a payment when you settle up.")
        }
    }

    enum Groups {
        static var title: String { text("groups.title", default: "Groups") }
        static var loadFailed: String { text("groups.load_failed", default: "Couldn't load your groups") }
        static var newGroup: String { text("groups.new", default: "New group") }
        static var joinWithCode: String { text("groups.join_with_code", default: "Join with code") }
        static var youAreOwed: String { text("groups.you_are_owed", default: "You are owed") }
        static var youOwe: String { text("groups.you_owe", default: "You owe") }
        /// The header's fold for the currencies that are not the primary one.
        static func moreCurrencies(_ count: Int) -> String {
            text("groups.more_currencies", default: "+\(count) currencies")
        }
        static var moreCurrenciesHint: String {
            text("groups.more_currencies_hint", default: "Shows your balance in each other currency")
        }
        static var couldNotStartExpense: String {
            text("groups.could_not_start_expense", default: "Could not start an expense")
        }
    }

    enum Group {
        static var settings: String { text("group.settings", default: "Group settings") }
        static var loadFailed: String { text("group.load_failed", default: "Couldn't load this group") }
        static var deleteQuestion: String { text("group.delete_question", default: "Delete?") }
        static var deleteUndone: String { text("group.delete_undone", default: "This cannot be undone.") }
        static var noExpenses: String {
            text("group.no_expenses", default: "No expenses yet")
        }
        static var searchPrompt: String { text("group.search_prompt", default: "Search expenses") }
        static var clearSearch: String { text("group.clear_search", default: "Clear search") }
        static var noResults: String { text("group.no_results", default: "No results") }
        static func noResultsDetail(_ query: String) -> String {
            format("group.no_results_detail", default: "Nothing in this group matches “%@”.", query)
        }
        static var loadingBalance: String { text("group.loading_balance", default: "Loading balance...") }
        static var settleUp: String { text("group.settle_up", default: "Settle up") }
        static var charts: String { text("group.charts", default: "Charts") }
        static var balances: String { text("group.balances", default: "Balances") }
        static func youPaidPeer(_ name: String) -> String {
            format("group.you_paid_peer", default: "You paid %@", name)
        }
        static func payerPaidPayee(_ payer: String, _ payee: String) -> String {
            format("group.payer_paid_payee", default: "%1$@ paid %2$@", payer, payee)
        }
        static func youPaidAmount(_ amount: String) -> String {
            format("group.you_paid_amount", default: "You paid %@", amount)
        }
        static func payerPaidAmount(_ payer: String, _ amount: String) -> String {
            format("group.payer_paid_amount", default: "%1$@ paid %2$@", payer, amount)
        }
        static var payment: String { text("group.payment", default: "payment") }
        static var notInvolved: String { text("group.not_involved", default: "not involved") }
        static var youLent: String { text("group.you_lent", default: "you lent") }
        static var youBorrowed: String { text("group.you_borrowed", default: "you borrowed") }
        static var youPaidForYourself: String { text("group.you_paid_for_yourself", default: "you paid for yourself") }
        static func deletePayment(_ amount: String) -> String {
            format("group.delete_payment", default: "Delete the %@ payment?", amount)
        }
        static func deleteExpense(_ description: String) -> String {
            format("group.delete_expense", default: "Delete \"%@\"?", description)
        }
    }

    enum GroupSettings {
        static var title: String { text("group_settings.title", default: "Group settings") }
        static var members: String { text("group_settings.members", default: "Members") }
        static var invitePeople: String { text("group_settings.invite_people", default: "Invite people") }
        static var leaveGroup: String { text("group_settings.leave_group", default: "Leave group") }
        static var exportExpenses: String {
            text("group_settings.export_expenses", default: "Export expenses (CSV)")
        }
        static var noDescription: String { text("group_settings.no_description", default: "No description") }
        static var removeMember: String {
            text("group_settings.remove_member", default: "Remove from group")
        }
        static var editGroup: String { text("group_settings.edit_group", default: "Edit group") }
        static var name: String { text("group_settings.name", default: "Name") }
        static var descriptionOptional: String {
            text("group_settings.description_optional", default: "Description (optional)")
        }
        static var checkName: String {
            text("group_settings.check_name", default: "Check the name and try again.")
        }
        static var notMember: String {
            text("group_settings.not_member", default: "You are not a member of this group.")
        }
        static var gone: String { text("group_settings.gone", default: "This group no longer exists.") }
        static var currency: String { text("group_settings.currency", default: "Currency") }
        /// "Brazilian Real (R$)".
        static func currencyOption(_ name: String, _ symbol: String) -> String {
            format("group_settings.currency_option", default: "%1$@ (%2$@)", name, symbol)
        }
        static var currencyFooter: String {
            text("group_settings.currency_footer", default: "Every amount in the group is in this currency.")
        }
        static func changeCurrencyTitle(_ code: String) -> String {
            format("group_settings.change_currency_title", default: "Change currency to %@?", code)
        }
        static var changeCurrencyMessage: String {
            text(
                "group_settings.change_currency_message",
                default: "Amounts stay the same and only the symbol changes. Nothing is converted."
            )
        }
        static var changeCurrencyConfirm: String {
            text("group_settings.change_currency_confirm", default: "Change currency")
        }
    }

    enum Leave {
        static var thisGroup: String { text("leave.this_group", default: "this group") }
        static func deleteTitle(_ group: String) -> String {
            format("leave.delete_title", default: "Leave and delete %@?", group)
        }
        static var deleteMessage: String {
            text(
                "leave.delete_message",
                default: "The group and all of its expenses are deleted permanently."
            )
        }
        static var deleteConfirm: String { text("leave.delete_confirm", default: "Leave and delete") }
        static var unsentMessage: String {
            text(
                "leave.unsent_message",
                default: "This group was never saved on Splitty. It and everything you added to it are deleted from this iPhone."
            )
        }
        static func title(_ group: String) -> String {
            format("leave.title", default: "Leave %@?", group)
        }
        static var message: String {
            text(
                "leave.message",
                default: "You will lose access to this group's expenses. You can re-join with a new invite code."
            )
        }
        static var confirm: String { text("leave.confirm", default: "Leave") }
    }

    enum Expense {
        static var title: String { text("expense.title", default: "Expense") }
        static var newExpense: String { text("expense.new", default: "New expense") }
        static var editExpense: String { text("expense.edit", default: "Edit expense") }
        static var whatFor: String { text("expense.what_for", default: "What was it for?") }
        static var descriptionRequired: String {
            text("expense.description_required", default: "Enter what this expense was for")
        }
        static var selectSplit: String {
            text("expense.select_split", default: "Select who this is split between")
        }
        static func leftToAssign(_ amount: String) -> String {
            format("expense.left_to_assign", default: "%@ left to assign", amount)
        }
        static func overTotal(_ amount: String) -> String {
            format("expense.over_total", default: "%@ over the total", amount)
        }
        static func percentLeft(_ percent: String) -> String {
            format("expense.percent_left", default: "%@%% left to assign", percent)
        }
        static func percentOver(_ percent: String) -> String {
            format("expense.percent_over", default: "%@%% over 100%%", percent)
        }
        static func roundsToZero(_ name: String) -> String {
            format("expense.rounds_to_zero", default: "%@'s share rounds down to nothing", name)
        }
        static var deleteA11y: String { text("expense.delete_a11y", default: "Delete expense") }
        static func deleteTitle(_ description: String) -> String {
            format("expense.delete_title", default: "Delete \"%@\"?", description)
        }
        static var deleteMessage: String {
            text("expense.delete_message", default: "This removes the expense and everyone's share of it.")
        }
        static var splitEqually: String { text("expense.split_equally", default: "Split equally") }
        static var splitByAmounts: String { text("expense.split_by_amounts", default: "Split by amounts") }
        static var splitByPercentages: String {
            text("expense.split_by_percentages", default: "Split by percentages")
        }
        static var split: String { text("expense.split", default: "Split") }
        static var unknownDate: String { text("expense.unknown_date", default: "Unknown date") }
        static func payerPaidDate(_ payer: String, _ date: String) -> String {
            format("expense.payer_paid_date", default: "%1$@ paid · %2$@", payer, date)
        }
        static var unknownDay: String { text("expense.unknown_day", default: "Unknown") }
    }

    enum Repeat {
        static var title: String { text("repeat.title", default: "Repeats") }
        static var never: String { text("repeat.never", default: "Doesn't repeat") }
        static var weekly: String { text("repeat.weekly", default: "Weekly") }
        static var fortnightly: String { text("repeat.fortnightly", default: "Fortnightly") }
        static var monthly: String { text("repeat.monthly", default: "Monthly") }
        static var yearly: String { text("repeat.yearly", default: "Yearly") }
        static var repeatsWeekly: String { text("repeat.repeats_weekly", default: "Repeats weekly") }
        static var repeatsFortnightly: String {
            text("repeat.repeats_fortnightly", default: "Repeats fortnightly")
        }
        static var repeatsMonthly: String { text("repeat.repeats_monthly", default: "Repeats monthly") }
        static var repeatsYearly: String { text("repeat.repeats_yearly", default: "Repeats yearly") }
        static var cannotStartInPast: String {
            text("repeat.cannot_start_in_past", default: "A repeating expense can't start before today")
        }
        static var saveTitle: String { text("repeat.save_title", default: "This expense repeats") }
        static var saveMessage: String {
            text(
                "repeat.save_message",
                default: "Save your changes to only this one, or to this and the following expenses?"
            )
        }
        static var onlyThis: String { text("repeat.only_this", default: "Only this one") }
        static var thisAndFollowing: String { text("repeat.this_and_following", default: "This and following") }
        static var deleteOnlyThis: String { text("repeat.delete_only_this", default: "Delete only this one") }
        static var deleteThisAndFollowing: String {
            text("repeat.delete_this_and_following", default: "Delete this and following")
        }
        static var deleteMessage: String {
            text("repeat.delete_message", default: "This expense repeats. Deleting this and following also stops it.")
        }
        static var ends: String { text("repeat.ends", default: "Ends") }
        static var endsNever: String { text("repeat.ends_never", default: "Never") }
        static var endsAfter: String { text("repeat.ends_after", default: "After") }
        static var untilStopped: String { text("repeat.until_stopped", default: "Until you stop it") }
        static var endsOnDate: String { text("repeat.ends_on_date", default: "On a date") }
        static var endDate: String { text("repeat.end_date", default: "Last day") }
        static func times(_ count: Int) -> String {
            text("repeat.times", default: "\(count) times")
        }
        static func lastOn(_ date: String) -> String {
            format("repeat.last_on", default: "Last one on %@", date)
        }
        static func until(_ date: String) -> String {
            format("repeat.until", default: "Until %@", date)
        }
        static var countAtLeastOne: String {
            text("repeat.count_at_least_one", default: "It has to repeat at least once")
        }
        static var endsBeforeStart: String {
            text("repeat.ends_before_start", default: "A repeating expense can't end before it starts")
        }
    }

    enum Plans {
        static var title: String { text("plans.title", default: "Plans") }
        static var installments: String { text("plans.installments", default: "Installments") }
        static var loadFailed: String { text("plans.load_failed", default: "Couldn't load the installments") }
        static func progress(_ added: Int, _ total: Int) -> String {
            format("plans.progress", default: "%1$lld of %2$lld", added, total)
        }
        static var noEnd: String { text("plans.no_end", default: "No end") }
        static var noInstallments: String { text("plans.no_installments", default: "No installments") }
        static var noInstallmentsDetail: String {
            text(
                "plans.no_installments_detail",
                default: "Expenses this group repeats show up here, with how far along they are."
            )
        }
    }

    enum CategoryHeading {
        static var uncategorized: String { text("category_heading.uncategorized", default: "Uncategorized") }
        static var entertainment: String { text("category_heading.entertainment", default: "Entertainment") }
        static var foodAndDrink: String { text("category_heading.food_and_drink", default: "Food and drink") }
        static var home: String { text("category_heading.home", default: "Home") }
        static var life: String { text("category_heading.life", default: "Life") }
        static var transportation: String { text("category_heading.transportation", default: "Transportation") }
        static var utilities: String { text("category_heading.utilities", default: "Utilities") }
    }

    enum Category {
        static var title: String { text("category.title", default: "Categories") }
        static func noResultsDetail(_ query: String) -> String {
            format("category.no_results_detail", default: "No category matches “%@”.", query)
        }
        static var general: String { text("category.general", default: "General") }
        static var games: String { text("category.games", default: "Games") }
        static var movies: String { text("category.movies", default: "Movies") }
        static var music: String { text("category.music", default: "Music") }
        static var sports: String { text("category.sports", default: "Sports") }
        static var entertainmentOther: String { text("category.entertainment_other", default: "Other entertainment") }
        static var diningOut: String { text("category.dining_out", default: "Dining out") }
        static var groceries: String { text("category.groceries", default: "Groceries") }
        static var liquor: String { text("category.liquor", default: "Liquor") }
        static var foodOther: String { text("category.food_other", default: "Other food and drink") }
        static var electronics: String { text("category.electronics", default: "Electronics") }
        static var furniture: String { text("category.furniture", default: "Furniture") }
        static var householdSupplies: String { text("category.household_supplies", default: "Household supplies") }
        static var maintenance: String { text("category.maintenance", default: "Maintenance") }
        static var mortgage: String { text("category.mortgage", default: "Mortgage") }
        static var pets: String { text("category.pets", default: "Pets") }
        static var rent: String { text("category.rent", default: "Rent") }
        static var services: String { text("category.services", default: "Services") }
        static var homeOther: String { text("category.home_other", default: "Other home") }
        static var childcare: String { text("category.childcare", default: "Childcare") }
        static var clothing: String { text("category.clothing", default: "Clothing") }
        static var education: String { text("category.education", default: "Education") }
        static var gifts: String { text("category.gifts", default: "Gifts") }
        static var insurance: String { text("category.insurance", default: "Insurance") }
        static var medical: String { text("category.medical", default: "Medical") }
        static var taxes: String { text("category.taxes", default: "Taxes") }
        static var lifeOther: String { text("category.life_other", default: "Other life") }
        static var bicycle: String { text("category.bicycle", default: "Bicycle") }
        static var busTrain: String { text("category.bus_train", default: "Bus and train") }
        static var car: String { text("category.car", default: "Car") }
        static var gasFuel: String { text("category.gas_fuel", default: "Gas and fuel") }
        static var hotel: String { text("category.hotel", default: "Hotel") }
        static var parking: String { text("category.parking", default: "Parking") }
        static var plane: String { text("category.plane", default: "Plane") }
        static var taxi: String { text("category.taxi", default: "Taxi") }
        static var transportationOther: String { text("category.transportation_other", default: "Other transportation") }
        static var cleaning: String { text("category.cleaning", default: "Cleaning") }
        static var electricity: String { text("category.electricity", default: "Electricity") }
        static var heatGas: String { text("category.heat_gas", default: "Heat and gas") }
        static var trash: String { text("category.trash", default: "Trash") }
        static var tvPhoneInternet: String { text("category.tv_phone_internet", default: "TV, phone and internet") }
        static var water: String { text("category.water", default: "Water") }
        static var utilitiesOther: String { text("category.utilities_other", default: "Other utilities") }
    }

    enum Split {
        static var title: String { text("split.title", default: "Split") }
        static var paidBy: String { text("split.paid_by", default: "Paid by") }
        static var equally: String { text("split.equally", default: "Equally") }
        static var amounts: String { text("split.amounts", default: "Amounts") }
        static var percentages: String { text("split.percentages", default: "Percentages") }
        static var between: String { text("split.between", default: "Split between") }
        static var selectAll: String { text("split.select_all", default: "All") }
        static var selectNone: String { text("split.select_none", default: "None") }
        static var allAssigned: String { text("split.all_assigned", default: "All assigned") }
        static func each(_ amount: String) -> String {
            format("split.each", default: "%@ each", amount)
        }
        static func people(_ count: Int) -> String {
            text("split.people", default: "\(count) people")
        }
        static func assignedOf(_ assigned: String, _ total: String) -> String {
            format("split.assigned_of", default: "%1$@ of %2$@", assigned, total)
        }
        static var you: String { text("split.you", default: "you") }
        static var someoneElse: String { text("split.someone_else", default: "someone else") }
        static var youOwe: String { text("split.you_owe", default: "you owe") }
        static func theyOwe(_ name: String) -> String {
            format("split.they_owe", default: "%@ owes", name)
        }
        static var they: String { text("split.they", default: "they") }
        static func summaryAmounts(_ payer: String) -> String {
            format("split.summary_amounts", default: "Paid by %@ and split by amounts", payer)
        }
        static func summaryPercentLeft(_ payer: String, _ percent: String) -> String {
            format("split.summary_percent_left", default: "Paid by %1$@, %2$@%% left to assign", payer, percent)
        }
        static func summaryPercentOver(_ payer: String, _ percent: String) -> String {
            format("split.summary_percent_over", default: "Paid by %1$@, %2$@%% over 100%%", payer, percent)
        }
        static func summaryPercentages(_ payer: String) -> String {
            format("split.summary_percentages", default: "Paid by %@ and split by percentages", payer)
        }
        static func summaryFullAmount(_ payer: String, _ debtor: String) -> String {
            format("split.summary_full_amount", default: "Paid by %1$@, %2$@ the full amount", payer, debtor)
        }
        static func summaryEqually(_ payer: String) -> String {
            format("split.summary_equally", default: "Paid by %@ and split equally", payer)
        }
        static func summaryEquallyBetween(_ payer: String, _ count: Int) -> String {
            text(
                "split.summary_equally_between",
                default: "Paid by \(payer) and split equally between \(count) people"
            )
        }
    }

    enum Settlement {
        static var title: String { text("settlement.title", default: "Payment") }
        static var edit: String { text("settlement.edit", default: "Edit payment") }
        static var record: String { text("settlement.record", default: "Record payment") }
        static var settleUp: String { text("settlement.settle_up", default: "Settle up") }
        static var deleteA11y: String { text("settlement.delete_a11y", default: "Delete payment") }
        static var anyMemberDelete: String {
            text(
                "settlement.any_member_delete",
                default: "Any member can delete a payment, including one someone else recorded."
            )
        }
        static func deleteTitle(_ amount: String, _ payer: String, _ payee: String) -> String {
            format(
                "settlement.delete_title",
                default: "Delete the %1$@ payment from %2$@ to %3$@?",
                amount,
                payer,
                payee
            )
        }
        static var deleteMessage: String {
            text(
                "settlement.delete_message",
                default: "The balance between them goes back to what it was before this payment."
            )
        }
        static var paidConnector: String { text("settlement.paid_connector", default: " paid ") }
        static func payAll(_ amount: String) -> String {
            format("settlement.pay_all", default: "Pay all %@", amount)
        }
        static func onlyOwe(_ name: String, _ amount: String) -> String {
            format("settlement.only_owe", default: "You only owe %1$@ %2$@.", name, amount)
        }
        /// Fills in what the peer owes the current user, the received side's Pay all.
        static func fullAmount(_ amount: String) -> String {
            format("settlement.full_amount", default: "Full amount %@", amount)
        }
        static func onlyOwesYou(_ name: String, _ amount: String) -> String {
            format("settlement.only_owes_you", default: "%1$@ only owes you %2$@.", name, amount)
        }
        /// A payment between two other members over what the payer owes and the payee is owed.
        static func onlyOwesPeer(_ payer: String, _ payee: String, _ amount: String) -> String {
            format("settlement.only_owes_peer", default: "%1$@ only owes %2$@ %3$@.", payer, payee, amount)
        }
        /// The settle-up sheet's two questions before the amount.
        static var whoPaid: String { text("settlement.who_paid", default: "Who paid?") }
        static var paidToWhom: String { text("settlement.paid_to_whom", default: "To whom?") }
        static var recordFailed: String {
            text(
                "settlement.record_failed",
                default: "Couldn't record that payment. Pull down to refresh and try again."
            )
        }
        static func paymentTo(_ name: String) -> String {
            format("settlement.payment_to", default: "Payment to %@", name)
        }
    }

    enum Balances {
        static var title: String { text("balances.title", default: "Balances") }
        static var loadFailed: String { text("balances.load_failed", default: "Couldn't load the balances") }
        static var owedOverall: String { text("balances.owed_overall", default: "You are owed overall") }
        static var oweOverall: String { text("balances.owe_overall", default: "You owe overall") }
        static var yourBalance: String { text("balances.your_balance", default: "Your balance") }
        static var loading: String { text("balances.loading", default: "Loading balances…") }
        static var everyoneSettled: String {
            text("balances.everyone_settled", default: "Everyone is settled up")
        }
        static var recordsPayment: String { text("balances.records_payment", default: "Records a payment") }
        static var youOwe: String { text("balances.you_owe", default: "You owe") }
        static var owesYou: String { text("balances.owes_you", default: "Owes you") }
        static var settle: String { text("balances.settle", default: "Settle") }
        static func owedOverallAmount(_ amount: String) -> String {
            format("balances.owed_overall_amount", default: "You are owed %@ overall", amount)
        }
        static func oweOverallAmount(_ amount: String) -> String {
            format("balances.owe_overall_amount", default: "You owe %@ overall", amount)
        }
        static var allSettled: String { text("balances.all_settled", default: "You are all settled up") }
        static func youOwePeer(_ name: String, _ amount: String) -> String {
            format("balances.you_owe_peer", default: "You owe %1$@ %2$@", name, amount)
        }
        static func peerOwesYou(_ name: String, _ amount: String) -> String {
            format("balances.peer_owes_you", default: "%1$@ owes you %2$@", name, amount)
        }
        static func peerOwesPeer(_ fromName: String, _ toName: String, _ amount: String) -> String {
            format(
                "balances.peer_owes_peer",
                default: "%1$@ owes %2$@ %3$@",
                fromName,
                toName,
                amount
            )
        }
    }

    enum Charts {
        static var lensLabel: String { text("charts.lens_label", default: "Show") }
        static var lensGroup: String { text("charts.lens_group", default: "Group") }
        static var lensMine: String { text("charts.lens_mine", default: "Mine") }
        static var rangeLabel: String { text("charts.range_label", default: "Period") }
        static var rangeMonth: String { text("charts.range_month", default: "Month") }
        static var rangeThreeMonths: String { text("charts.range_three_months", default: "3 months") }
        static var rangeYear: String { text("charts.range_year", default: "Year") }
        static var rangeAllTime: String { text("charts.range_all_time", default: "All time") }
        static var byCategory: String { text("charts.by_category", default: "By category") }
        static var biggestExpenses: String { text("charts.biggest_expenses", default: "Biggest expenses") }
        static var nothingInRange: String { text("charts.nothing_in_range", default: "Nothing in this range") }
        static var nothingInRangeDetail: String {
            text("charts.nothing_in_range_detail", default: "Spending from this period shows up here.")
        }
        static var loading: String { text("charts.loading", default: "Loading charts…") }
        static var loadFailed: String { text("charts.load_failed", default: "Couldn't load the charts") }
        static var showAllCategories: String {
            text("charts.show_all_categories", default: "Show all categories")
        }
        static var filterHint: String {
            text("charts.filter_hint", default: "Filters biggest expenses to this category")
        }
        static func expenseCount(_ count: Int) -> String {
            text("charts.expense_count", default: "\(count) expenses")
        }
        static var amount: String { text("charts.amount", default: "Amount") }
        static var noExpensesTitle: String { text("charts.no_expenses_title", default: "No charts yet") }
        static var noExpensesDetail: String {
            text(
                "charts.no_expenses_detail",
                default: "Add an expense to see what the group spends its money on."
            )
        }
        static func amountAndPercent(_ amount: String, _ percent: String) -> String {
            format("charts.amount_and_percent", default: "%1$@, %2$@", amount, percent)
        }
    }

    enum Invite {
        static var creating: String { text("invite.creating", default: "Creating invite…") }
        static var createFailed: String { text("invite.create_failed", default: "Couldn't create the invite") }
        static var title: String { text("invite.title", default: "Invite people") }
        static var code: String { text("invite.code", default: "Invite code") }
        static func codeA11y(_ code: String) -> String {
            format("invite.code_a11y", default: "Invite code %@", code)
        }
        static func shareHint(_ groupName: String) -> String {
            format(
                "invite.share_hint",
                default: "Share this code with someone you want to add to \"%@\".",
                groupName
            )
        }
        static var copy: String { text("invite.copy", default: "Copy") }
        static var share: String { text("invite.share", default: "Share") }
        static func joinSubject(_ groupName: String) -> String {
            format("invite.join_subject", default: "Join %@ on Splitty", groupName)
        }
        static func shareText(_ groupName: String, _ code: String) -> String {
            format(
                "invite.share_text",
                default: "Join \"%1$@\" on Splitty with invite code %2$@",
                groupName,
                code
            )
        }
        static var interrupted: String {
            text("invite.interrupted", default: "Invite creation was interrupted. Try again.")
        }
        static var joinTitle: String { text("invite.join_title", default: "Join with code") }
        static var enterCode: String {
            text(
                "invite.enter_code",
                default: "Enter the six-character invite code shared by a group member."
            )
        }
        static var join: String { text("invite.join", default: "Join") }
        static var groupInvite: String { text("invite.group_invite", default: "Group invite") }
        static func invitedBy(_ name: String) -> String {
            format("invite.invited_by", default: "Invited by %@", name)
        }
        static var alreadyMember: String {
            text("invite.already_member", default: "You're already a member of this group.")
        }
        static var openGroup: String { text("invite.open_group", default: "Open group") }
        static var invalidCode: String {
            text("invite.invalid_code", default: "That invite code isn't valid.")
        }
        static var expired: String {
            text("invite.expired", default: "That invite has expired. Ask for a new one.")
        }
        static var exhausted: String {
            text("invite.exhausted", default: "That invite has no uses left. Ask for a new one.")
        }
        static var tooMany: String {
            text("invite.too_many", default: "Too many attempts. Wait a minute and try again.")
        }
        /// Plural category is chosen by the catalog, not by Swift, so locales with
        /// more than two forms stay correct without touching this call site.
        static func members(_ count: Int) -> String {
            text("invite.members", default: "\(count) members")
        }
        static var codeHint: String {
            text("invite.code_hint", default: "Submits automatically after six characters")
        }
        static var groupNotSent: String {
            text("invite.group_not_sent", default: "This group has not been sent to Splitty yet. You can invite people once it has.")
        }
        static var a11yEmpty: String { text("invite.a11y_empty", default: "Empty") }
        static func a11yValue(_ characters: String, _ entered: Int, _ length: Int) -> String {
            format(
                "invite.a11y_value",
                default: "%1$@, %2$lld of %3$lld characters entered",
                characters,
                entered,
                length
            )
        }
    }

    /// Working without a network: what is saved on this iPhone and what has not been sent.
    enum Sync {
        static var offline: String { text("sync.offline", default: "Offline. Changes are sent when you reconnect.") }
        static var couldNotRefresh: String { text("sync.could_not_refresh", default: "Could not refresh") }
        static func lastUpdated(_ when: String) -> String {
            format("sync.last_updated", default: "Last updated %@", when)
        }
        static func waiting(_ count: Int) -> String {
            text("sync.waiting", default: "\(count) changes waiting to send")
        }
        static func needsAttention(_ count: Int) -> String {
            text("sync.needs_attention", default: "\(count) changes need your attention")
        }
        static var estimate: String {
            text("sync.estimate", default: "Estimate, includes changes not sent yet")
        }
        static var stillSending: String {
            text("sync.still_sending", default: "This is still being sent. Try again in a moment.")
        }
        static var unsentTitle: String { text("sync.unsent_title", default: "Unsent changes") }
        static var allSent: String { text("sync.all_sent", default: "Everything has been sent") }
        static var allSentDetail: String {
            text("sync.all_sent_detail", default: "Nothing on this iPhone is waiting to be sent.")
        }
        static var rowWaiting: String { text("sync.row_waiting", default: "Waiting to send") }
        static var rowNeedsAttention: String { text("sync.row_needs_attention", default: "Needs your attention") }
        static var sending: String { text("sync.sending", default: "Sending…") }
        static var payment: String { text("sync.payment", default: "Payment") }
        static var kindNewExpense: String { text("sync.kind_new_expense", default: "New expense") }
        static var kindEdit: String { text("sync.kind_edit", default: "Edit") }
        static var kindDelete: String { text("sync.kind_delete", default: "Deletion") }
        static var kindEditFollowing: String {
            text("sync.kind_edit_following", default: "Edit, this and following")
        }
        static var kindDeleteFollowing: String {
            text("sync.kind_delete_following", default: "Deletion, this and following")
        }
        static var kindNewPayment: String { text("sync.kind_new_payment", default: "New payment") }
        static var problemConflict: String {
            text("sync.problem_conflict", default: "Someone else changed the same details.")
        }
        static var problemDeleted: String {
            text("sync.problem_deleted", default: "Someone deleted this before your edit arrived.")
        }
        /// For a new expense or payment: the server had it already.
        static var problemDeletedSaved: String {
            text("sync.problem_deleted_saved", default: "This was saved, but someone deleted it afterwards.")
        }
        static func problemOverCap(_ amount: String) -> String {
            format("sync.problem_over_cap", default: "More than is owed now. The most you can record is %@.", amount)
        }
        static var problemNothingOwed: String {
            text("sync.problem_nothing_owed", default: "Nothing is owed to this person now.")
        }
        static var problemCurrency: String {
            text("sync.problem_currency", default: "The group's currency changed. Amounts are not converted.")
        }
        static var problemRepeatStart: String {
            text("sync.problem_repeat_start", default: "This expense started repeating too long ago. Choose a new start date.")
        }
        static var startToday: String { text("sync.start_today", default: "Start today") }
        static func theirVersion(_ description: String, _ amount: String) -> String {
            format("sync.their_version", default: "Now on the server: %1$@, %2$@", description, amount)
        }
        static var keepMine: String { text("sync.keep_mine", default: "Keep mine") }
        static var keepTheirs: String { text("sync.keep_theirs", default: "Keep theirs") }
        static var saveAsNew: String { text("sync.save_as_new", default: "Save as new") }
        static func recordAmount(_ amount: String) -> String {
            format("sync.record_amount", default: "Record %@", amount)
        }
        static var saveAnyway: String { text("sync.save_anyway", default: "Save anyway") }
        static var discard: String { text("sync.discard", default: "Discard") }
        static var signOutUnsentTitle: String {
            text("sync.sign_out_unsent_title", default: "Sign out with unsent changes?")
        }
        static func signOutUnsentMessage(_ count: Int) -> String {
            text("sync.sign_out_unsent_message", default: "\(count) changes made on this iPhone have not been sent. Signing out deletes them.")
        }
        static var signOutAnyway: String { text("sync.sign_out_anyway", default: "Sign out and delete") }
        static var kindGroup: String {
            text("sync.kind_group", default: "Group details")
        }
        static var newPhoto: String {
            text("sync.new_photo", default: "New photo")
        }
        static var photoRemoved: String {
            text("sync.photo_removed", default: "Photo removed")
        }
        static var waitsForAbove: String {
            text("sync.waits_for_above", default: "Waiting for the changes above")
        }
        static var stayInGroup: String {
            text("sync.stay_in_group", default: "Stay in the group")
        }
        static var keepMember: String {
            text("sync.keep_member", default: "Keep in the group")
        }
        static func leaveRefused(_ group: String) -> String {
            format("sync.leave_refused", default: "You are still in %@. Settle your balance there before you leave.", group)
        }
        static func leaveFailed(_ group: String, _ reason: String) -> String {
            format("sync.leave_failed", default: "You are still in %1$@. %2$@", group, reason)
        }
        static func removalRefused(_ member: String) -> String {
            format("sync.removal_refused", default: "%@ is still in the group. Their balance has to be settled first.", member)
        }
        static func removalFailed(_ member: String, _ reason: String) -> String {
            format("sync.removal_failed", default: "%1$@ is still in the group. %2$@", member, reason)
        }
        static var problemYourBalance: String {
            text("sync.problem_your_balance", default: "You have a balance in this group. Settle it, then try again.")
        }
        static var problemTheirBalance: String {
            text("sync.problem_their_balance", default: "This member has a balance in this group. Settle it, then try again.")
        }
        static func closeAccountUnsent(_ count: Int) -> String {
            text("sync.close_account_unsent", default: "\(count) changes made on this iPhone have not been sent. Closing your account deletes them.")
        }
    }

    /// What each action that is never queued says without a connection (ADR 0008).
    enum NeedsConnection {
        static var signIn: String {
            text("offline.sign_in", default: "Signing in needs an internet connection. Connect and try again.")
        }
        static var createInvite: String {
            text("offline.create_invite", default: "Creating an invite needs an internet connection. Connect and try again.")
        }
        static var join: String {
            text("offline.join", default: "Joining a group needs an internet connection. Connect and try again.")
        }
        static var deactivate: String {
            text("offline.deactivate", default: "Deactivating your account needs an internet connection. Connect and try again.")
        }
        static var delete: String {
            text("offline.delete", default: "Deleting your account needs an internet connection. Connect and try again.")
        }
    }

    enum Errors {
        static var changedElsewhere: String {
            text("errors.changed_elsewhere", default: "Someone else changed this while you were editing.")
        }
        static var rejected: String {
            text("errors.rejected", default: "The server rejected this. Check the amounts and try again.")
        }
        static var notMember: String {
            text("errors.not_member", default: "You are not a member of this group.")
        }
        static var gone: String { text("errors.gone", default: "This no longer exists.") }
        static var outstandingBalance: String {
            text("errors.outstanding_balance", default: "This member has an outstanding balance.")
        }
        static var balancesUpdating: String {
            text("errors.balances_updating", default: "Balances are still updating. Try again in a moment.")
        }
        static func status(_ code: Int) -> String {
            format("errors.status", default: "Something went wrong (%lld). Try again.", code)
        }
        static var network: String {
            text(
                "errors.network",
                default: "Couldn't reach Splitty. Check your connection and try again."
            )
        }
        /// `network` in two parts, for a screen that has room for a title.
        static var unreachableTitle: String {
            text("errors.unreachable_title", default: "Couldn't reach Splitty")
        }
        static var unreachableDetail: String {
            text("errors.unreachable_detail", default: "Check your connection and try again.")
        }
        static var generic: String {
            text("errors.generic", default: "Something went wrong. Try again.")
        }
        static var groupUnavailable: String {
            text("errors.group_unavailable", default: "This group is no longer available")
        }
        static var removedMember: String { text("errors.removed_member", default: "Removed member") }
    }

    enum Keypad {
        static var delete: String { text("keypad.delete", default: "delete") }
        static var clearAmount: String { text("keypad.clear_amount", default: "Clear amount") }
    }
}
