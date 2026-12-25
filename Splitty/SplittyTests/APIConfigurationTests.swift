//
//  APIConfigurationTests.swift
//  SplittyTests
//
//  Created by Snowye on 20/08/26.
//

import Foundation
import Testing
@testable import Splitty

struct APIConfigurationTests {

    @Test func stripsTheTrailingSlashSoEndpointsConcatenateCleanly() throws {
        #expect(try APIConfiguration.baseURL(fromInfoValue: "https://api.splitty.app/") == "https://api.splitty.app")
    }

    // An unset build setting substitutes to an empty string rather than dropping the key.
    @Test func rejectsAnUnsubstitutedBuildSetting() {
        #expect(throws: APIError.self) {
            try APIConfiguration.baseURL(fromInfoValue: "")
        }
    }

    // A Debug build must resolve a base URL from its own bundle, or every request fails.
    // Release deliberately ships an empty setting, so this only holds for Debug.
    #if DEBUG
    @Test func theDebugAppBundleCarriesABaseURL() throws {
        // The test target is hosted by the app, so `.main` is the app bundle.
        let resolved = try APIConfiguration.baseURL()
        #expect(!resolved.isEmpty)
    }
    #endif
}
